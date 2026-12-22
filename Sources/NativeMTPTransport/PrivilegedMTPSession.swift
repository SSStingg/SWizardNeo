import Foundation
import DBIProtocol

/// 取消状态：osascript 是本进程子进程可直接 terminate，但
/// root helper 是 osascript 的孙进程，本进程无权发信号。
/// 取消时双管齐下：1) terminate osascript；2) 落一个取消
/// 标志文件，helper 的进度回调查到就中止传输（return 1），
/// 看门狗线程宽限后仍未退出则重置 USB 并 _exit，绝不留
/// 孤儿 helper 继续往 Switch 里装。
private final class MTPCancelState: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var cancelFile: URL?
    private var process: Process?
    private var finishStream: (@Sendable () -> Void)?

    var isCancelled: Bool { lock.withLock { cancelled } }

    func setCancelFile(_ url: URL) {
        let alreadyCancelled = lock.withLock { () -> Bool in
            cancelFile = url
            return cancelled
        }
        if alreadyCancelled { Self.writeCancelFile(url) }
    }

    func attach(process: Process, finishStream: @escaping @Sendable () -> Void) {
        let alreadyCancelled = lock.withLock { () -> Bool in
            self.process = process
            self.finishStream = finishStream
            return cancelled
        }
        if alreadyCancelled, process.isRunning { process.terminate() }
    }

    func requestCancel() {
        let (process, cancelFile, finishStream) = lock.withLock {
            () -> (Process?, URL?, (@Sendable () -> Void)?) in
            cancelled = true
            return (self.process, self.cancelFile, self.finishStream)
        }
        // 先落标志文件再终止 osascript：helper 若成孤儿，
        // 进度回调/看门狗凭标志文件自行中止，不靠信号。
        if let cancelFile { Self.writeCancelFile(cancelFile) }
        if let process, process.isRunning { process.terminate() }
        if let finishStream {
            // helper 正常应在进度回调中止后退出、pipe EOF；
            // 6 秒仍无 EOF（helper 卡死且看门狗也失效）就
            // 强制结束读取，取消不能无限挂着界面。
            DispatchQueue.global(qos: .userInitiated)
                .asyncAfter(deadline: .now() + 6) { finishStream() }
        }
    }

    private static func writeCancelFile(_ url: URL) {
        FileManager.default.createFile(atPath: url.path, contents: Data())
    }
}

/// Runs a full MTP installation session inside a privileged (root) process.
/// The privileged process holds DeviceCapture for the entire MTP conversation,
/// avoiding the composite driver re-claim issue.
///
/// Communication via stdout lines:
///   LOG:message          — informational log
///   PROGRESS:name:sent:total — file transfer progress
///   OK                   — session completed successfully
///   ERROR:message        — session failed
public final class PrivilegedMTPSession: @unchecked Sendable {

    public struct FileToInstall: Sendable {
        public let path: String
        public let name: String
        public let size: UInt64

        public init(path: String, name: String, size: UInt64) {
            self.path = path
            self.name = name
            self.size = size
        }
    }

    public typealias ProgressHandler = @Sendable (String, UInt64, UInt64) -> Void
    public typealias LogHandler = @Sendable (String) -> Void

    private let vendorID: UInt16
    private let productID: UInt16

    public init(vendorID: UInt16 = NintendoSwitchUSB.vendorID,
                productID: UInt16 = NintendoSwitchUSB.mtpProductID) {
        self.vendorID = vendorID
        self.productID = productID
    }

    /// Run the MTP install session with admin privileges.
    /// Prompts the user for their admin password once.
    /// 取消真生效：terminate osascript + 取消标志文件让 root
    /// helper 的进度回调中止传输、看门狗兜底强退（见
    /// MTPCancelState 与 C 侧 cancel_watchdog）。
    public func install(
        files: [FileToInstall],
        targetStorageID: UInt32? = nil,
        onProgress: @escaping ProgressHandler,
        onLog: @escaping LogHandler
    ) async throws {
        let cancelState = MTPCancelState()
        try await withTaskCancellationHandler {
            try await installBody(files: files,
                                  targetStorageID: targetStorageID,
                                  cancelState: cancelState,
                                  onProgress: onProgress,
                                  onLog: onLog)
        } onCancel: {
            cancelState.requestCancel()
        }
    }

    private func installBody(
        files: [FileToInstall],
        targetStorageID: UInt32?,
        cancelState: MTPCancelState,
        onProgress: @escaping ProgressHandler,
        onLog: @escaping LogHandler
    ) async throws {
        // 文件名含控制字符（换行等）一律拒绝：它会拼进 C 源码、
        // 又经 helper 的 LOG/PROGRESS 行回传，换行能伪造
        // OK/ERROR 行让界面误报成功/失败。报错不带原名，
        // 防控制字符经日志再伪造一行。
        for file in files
        where file.name.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) {
            throw IOUSBHostError.claimFailed(
                "文件名含控制字符，已拒绝安装，请改名后重试。")
        }
        // Write C source to temp file, compile with cc, then run.
        // 取消标志文件与源码/二进制同目录：helper 启动即查，
        // 编译期间取消、osascript 被 terminate 后孤儿 shell
        // 仍把 helper 拉起来时，helper 见标志立即退出。
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("swizardneo_mtp_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            // 取消时保留 tempDir：孤儿 helper 可能还没启动，
            // 删掉取消标志它就会当没取消继续装。目录很小，
            // 留给系统临时目录清理。
            if !cancelState.isCancelled {
                try? FileManager.default.removeItem(at: tempDir)
            }
        }
        let cancelFile = tempDir.appendingPathComponent("cancel")
        cancelState.setCancelFile(cancelFile)

        // Copy files to /tmp so the privileged (root) process can access them.
        // macOS TCC blocks root from reading user directories.
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("swizardneo_install_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        var stagedFiles: [FileToInstall] = []
        for file in files {
            try Task.checkCancellation()
            let source = URL(fileURLWithPath: file.path)
            // 暂存名用 UUID，不用原文件名：同名文件不撞车，
            // 原名只作为 MTP 文件名传给 helper（C 字符串已转义）。
            let dest = stagingDir.appendingPathComponent(Self.stagedFileName())
            onLog("正在暂存 \(file.name) 以进行特权传输…")
            try Self.copyFileCancellable(from: source, to: dest,
                                         cancelState: cancelState)
            // size 用暂存文件 stat 实际值，不用调用方声明值：
            // 源文件在列举后被改过时，声明值与实际字节对不上，
            // libmtp 会按错大小发、DBI 按错大小收。
            let stagedSize = (try FileManager.default
                .attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?
                .uint64Value
            guard let stagedSize else {
                throw IOUSBHostError.claimFailed(
                    "暂存文件大小读取失败，已中止安装：\(file.name)")
            }
            stagedFiles.append(FileToInstall(path: dest.path, name: file.name, size: stagedSize))
        }
        try Task.checkCancellation()

        let cSource = Self.buildScript(vendorID: vendorID, productID: productID,
                                       files: stagedFiles,
                                       targetStorageID: targetStorageID,
                                       cancelFilePath: cancelFile.path)

        onLog("正在请求管理员权限…")

        let sourceFile = tempDir.appendingPathComponent("mtp_install.c")
        let binaryFile = tempDir.appendingPathComponent("mtp_install")
        try cSource.write(to: sourceFile, atomically: true, encoding: .utf8)

        // 路径走 shell 单引号 + AppleScript 字符串双层转义：
        // 临时目录含引号/空格/美元符也不破命令、不注入。
        let compileCmd = "cc -o \(Self.shellQuoted(binaryFile.path)) "
            + "\(Self.shellQuoted(sourceFile.path)) "
            + "-I/opt/homebrew/include -L/opt/homebrew/lib -lmtp -lusb-1.0 -lpthread 2>&1 "
            + "&& \(Self.shellQuoted(binaryFile.path)) 2>&1"
        let osascript = "do shell script \(Self.appleScriptStringLiteral(compileCmd)) with administrator privileges"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", osascript]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        // readabilityHandler 异步排空 pipe：旧版 availableData
        // 阻塞读占协作线程，helper 无输出时取消也查不到。
        let handle = pipe.fileHandleForReading
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        cancelState.attach(process: process) { continuation.finish() }
        handle.readabilityHandler = { fileHandle in
            let data = fileHandle.availableData
            if data.isEmpty {
                fileHandle.readabilityHandler = nil
                continuation.finish()
            } else {
                continuation.yield(data)
            }
        }
        do {
            try process.run()
        } catch {
            handle.readabilityHandler = nil
            continuation.finish()
            throw error
        }
        // 取消恰好发生在 attach 与 run 之间时补一刀。
        if cancelState.isCancelled { cancelState.requestCancel() }

        var resultOK = false
        var errorMessage: String?
        var buffer = Data()
        func handleLine(_ line: String) {
            switch PrivilegedMTPOutput.parse(line) {
            case .progress(let name, let sent, let total):
                onProgress(name, sent, total)
            case .success:
                resultOK = true
            case .error(let msg):
                // 先记录、继续排空到 helper 退出再抛：
                // 中途抛会 abandon 进程与 pipe。
                if errorMessage == nil { errorMessage = msg }
            case .log(let msg):
                onLog(msg)
            }
        }
        for await chunk in stream {
            buffer.append(chunk)
            // 按完整行切分：PROGRESS 行被 pipe 分片截断时
            // 半行留缓冲，不当日志吞掉进度。
            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[..<newline]
                buffer.removeSubrange(...newline)
                let line = String(decoding: lineData, as: UTF8.self)
                if !line.isEmpty { handleLine(line) }
            }
        }
        handle.readabilityHandler = nil
        if !buffer.isEmpty {
            handleLine(String(decoding: buffer, as: UTF8.self))
        }

        // 回收退出状态，但取消路径上不无限等：osascript
        // 已 terminate，2 秒还没退就放弃等待（孤儿 helper
        // 由取消标志+看门狗收尾）。
        let waitDeadline = Date().addingTimeInterval(cancelState.isCancelled ? 2 : 30)
        while process.isRunning && Date() < waitDeadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if !process.isRunning { process.waitUntilExit() }

        // helper 已回 OK 即全部装完：之后到达的取消（等待退出
        // 期间点取消、看门狗补打 ERROR:已取消）不许把成功
        // 误报成取消/失败。
        if resultOK { return }
        if cancelState.isCancelled || Task.isCancelled {
            throw CancellationError()
        }
        if let errorMessage {
            throw IOUSBHostError.claimFailed(errorMessage)
        }
        guard resultOK || (process.isRunning == false && process.terminationStatus == 0) else {
            throw IOUSBHostError.claimFailed("特权 MTP 会话已退出，代码 \(process.isRunning ? -1 : process.terminationStatus)")
        }
    }

    /// 分块暂存拷贝，块间查取消：copyItem 拷几个 GB 期间
    /// 取消毫无反应，界面像卡死。
    private static func copyFileCancellable(from source: URL, to dest: URL,
                                            cancelState: MTPCancelState) throws {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let writer = try FileHandle(forWritingTo: dest)
        defer { try? writer.close() }
        while true {
            if cancelState.isCancelled { throw CancellationError() }
            guard let chunk = try reader.read(upToCount: 8 * 1024 * 1024),
                  !chunk.isEmpty else { break }
            try writer.write(contentsOf: chunk)
        }
    }

    /// 暂存文件名：UUID，与原文件名无关，同名不撞车。
    static func stagedFileName() -> String { UUID().uuidString }

    // MARK: - Escaping

    /// C 字符串字面量转义：文件名/路径含引号、反斜杠、
    /// 换行或非 ASCII 时逐字节转义，防拼进 C 源码注入
    /// （如 `"; system("...");//`）。非可打印/非 ASCII
    /// 字节用三位八进制，UTF-8 字节原样保留。
    static func cStringLiteral(_ value: String) -> String {
        var result = "\""
        for byte in value.utf8 {
            switch byte {
            case 0x22: result += "\\\""
            case 0x5C: result += "\\\\"
            case 0x20...0x7E: result.append(Character(UnicodeScalar(byte)))
            default: result += String(format: "\\%03o", byte)
            }
        }
        result += "\""
        return result
    }

    /// shell 单引号引用：内部单引号用 '\'' 断开重连。
    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// AppleScript 字符串字面量：转义反斜杠与双引号。
    static func appleScriptStringLiteral(_ value: String) -> String {
        "\"" + value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    // MARK: - Script Generation

    /// Builds a shell script that runs libmtp as root.
    /// libmtp handles the entire MTP protocol correctly (it's the reference implementation).
    /// As root, libusb_detach_kernel_driver succeeds — no IOUSBHost needed.
    public static func buildScript(
        vendorID: UInt16,
        productID: UInt16,
        files: [FileToInstall],
        targetStorageID: UInt32? = nil,
        cancelFilePath: String? = nil
    ) -> String {
        return buildLibmtpCScript(vendorID: vendorID, productID: productID,
                                  files: files,
                                  targetStorageID: targetStorageID,
                                  cancelFilePath: cancelFilePath)
    }

    private static func buildLibmtpCScript(
        vendorID: UInt16,
        productID: UInt16,
        files: [FileToInstall],
        targetStorageID: UInt32?,
        cancelFilePath: String?
    ) -> String {
        let fileEntries = files.map { file in
            "{\(cStringLiteral(file.path)), \(cStringLiteral(file.name)), \(file.size)}"
        }.joined(separator: ",\n    ")

        let storageOverride = targetStorageID.map { "uint32_t target_storage = \($0);" } ?? "uint32_t target_storage = 0;"
        let hasOverride = targetStorageID != nil ? "1" : "0"
        let vendorHex = String(format: "0x%04X", vendorID)
        let productHex = String(format: "0x%04X", productID)
        let cancelLiteral = cStringLiteral(cancelFilePath ?? "")

        return """
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        #include <time.h>
        #include <unistd.h>
        #include <pthread.h>
        #include <libusb-1.0/libusb.h>
        #include <libmtp.h>

        typedef struct { const char *path; const char *name; uint64_t size; } FileEntry;

        /* 打印前替换控制字符：文件名/存储描述/错误文本来自
         * 设备与 libmtp，不可信，内含换行能伪造 OK/ERROR/
         * PROGRESS 行。UTF-8 字节（>=0x80）原样保留。 */
        static void sanitize_copy(char *dst, size_t cap, const char *src) {
            if (cap == 0) return;
            size_t i = 0;
            for (; src && src[i] && i + 1 < cap; i++) {
                unsigned char c = (unsigned char)src[i];
                dst[i] = (c < 0x20 || c == 0x7F) ? '?' : (char)c;
            }
            dst[i] = '\\0';
        }

        static const uint16_t g_vendor_id = \(vendorHex);
        static const uint16_t g_product_id = \(productHex);
        static const char *g_cancel_path = \(cancelLiteral);

        static int cancel_requested(void) {
            return g_cancel_path[0] != '\\0' && access(g_cancel_path, F_OK) == 0;
        }

        /* 取消看门狗：进度回调 return 1 是优雅中止（libmtp
         * 停发当前文件）；但取消可能发生在没有进度回调的
         * 阻塞点（打开设备/读存储），或回调中止后 libmtp
         * 仍不返回。宽限 3 秒仍活着就重置 USB 拆除 gadget
         * 通知 DBI，再 _exit 强退，绝不留孤儿继续安装。 */
        static void *cancel_watchdog(void *arg) {
            (void)arg;
            for (;;) {
                if (cancel_requested()) {
                    for (int i = 0; i < 30; i++) usleep(100000);
                    libusb_context *ctx = NULL;
                    if (libusb_init(&ctx) == 0 && ctx) {
                        libusb_device_handle *dev =
                            libusb_open_device_with_vid_pid(ctx, g_vendor_id, g_product_id);
                        if (dev) {
                            libusb_set_configuration(dev, 0);
                            libusb_reset_device(dev);
                            libusb_close(dev);
                        }
                        libusb_exit(ctx);
                    }
                    printf("ERROR:已取消\\n");
                    fflush(stdout);
                    _exit(70);
                }
                usleep(200000);
            }
            return NULL;
        }

        /* 进度回调：节流打印 PROGRESS 行（256KB 或 1 秒一次），
         * 界面实时显示进度。查到取消标志 return 1 中止传输，
         * libmtp 随即停发当前文件。 */
        static const char *g_current_name = "";
        static uint64_t g_last_sent = 0;
        static time_t g_last_at = 0;

        static int progress_callback(uint64_t sent, uint64_t total,
                                     const void *data) {
            (void)data;
            if (cancel_requested()) return 1;
            time_t now = time(NULL);
            if (sent >= total || sent - g_last_sent >= 262144 ||
                now != g_last_at) {
                char safe_name[512];
                sanitize_copy(safe_name, sizeof(safe_name), g_current_name);
                printf("PROGRESS:%s:%llu:%llu\\n", safe_name,
                       (unsigned long long)sent,
                       (unsigned long long)total);
                fflush(stdout);
                g_last_sent = sent;
                g_last_at = now;
            }
            return 0;
        }

        int main() {
            FileEntry files[] = {
                \(fileEntries.isEmpty ? "{NULL, NULL, 0}" : fileEntries)
            };
            int file_count = \(files.count);
            \(storageOverride)
            int has_override = \(hasOverride);

            pthread_t watchdog;
            int watchdog_rc = pthread_create(&watchdog, NULL,
                                             cancel_watchdog, NULL);
            if (watchdog_rc != 0) {
                /* 没有看门狗，取消就可能留孤儿 helper 继续装：
                 * 宁可中止安装，也不无看门狗开跑。 */
                printf("ERROR:取消看门狗启动失败（%d），已中止安装\\n",
                       watchdog_rc);
                fflush(stdout);
                return 1;
            }
            pthread_detach(watchdog);
            if (cancel_requested()) {
                printf("ERROR:已取消\\n");
                return 70;
            }

            // Step 1: Use libusb to detach kernel driver (requires root)
            libusb_context *usb_ctx;
            libusb_init(&usb_ctx);
            libusb_device_handle *usb_handle = libusb_open_device_with_vid_pid(usb_ctx, g_vendor_id, g_product_id);
            if (usb_handle) {
                libusb_set_auto_detach_kernel_driver(usb_handle, 1);
                int dr = libusb_detach_kernel_driver(usb_handle, 0);
                printf("LOG:内核驱动分离：%d\\n", dr); fflush(stdout);
                // Release but keep auto-detach — kernel driver stays detached briefly
                libusb_close(usb_handle);
            }
            libusb_exit(usb_ctx);
            printf("LOG:内核驱动已释放\\n"); fflush(stdout);
            if (cancel_requested()) {
                printf("ERROR:已取消\\n");
                return 70;
            }

            // Step 2: Now use libmtp while kernel driver is still detached
            LIBMTP_Init();
            printf("LOG:libmtp 已初始化\\n"); fflush(stdout);

            LIBMTP_raw_device_t *rawdevs = NULL;
            int numdevs = 0;
            LIBMTP_error_number_t err = LIBMTP_Detect_Raw_Devices(&rawdevs, &numdevs);
            if (err != LIBMTP_ERROR_NONE || numdevs == 0) {
                printf("ERROR:驱动分离后未找到 MTP 设备\\n");
                return 1;
            }
            printf("LOG:找到 %d 个 MTP 设备\\n", numdevs); fflush(stdout);

            /* 按 VID/PID 选设备：机器上可能同时挂着别的 MTP
             * 设备（手机/相机），开 rawdevs[0] 会装错设备。 */
            int chosen = -1;
            for (int i = 0; i < numdevs; i++) {
                if (rawdevs[i].device_entry.vendor_id == g_vendor_id &&
                    rawdevs[i].device_entry.product_id == g_product_id) {
                    chosen = i;
                    break;
                }
            }
            if (chosen < 0) {
                printf("ERROR:未找到指定 MTP 设备（VID %04X PID %04X）\\n",
                       g_vendor_id, g_product_id);
                free(rawdevs);
                return 1;
            }

            LIBMTP_mtpdevice_t *device = LIBMTP_Open_Raw_Device_Uncached(&rawdevs[chosen]);
            free(rawdevs);
            if (!device) {
                printf("ERROR:打开 MTP 设备失败\\n");
                return 1;
            }
            printf("LOG:已通过 libmtp 打开设备\\n"); fflush(stdout);
            if (cancel_requested()) {
                printf("ERROR:已取消\\n");
                LIBMTP_Release_Device(device);
                return 70;
            }

            // Find install storage
            LIBMTP_Get_Storage(device, LIBMTP_STORAGE_SORTBY_NOTSORTED);
            LIBMTP_devicestorage_t *install_storage = NULL;
            LIBMTP_devicestorage_t *storage = device->storage;

            if (has_override) {
                while (storage) {
                    char safe_desc[512];
                    sanitize_copy(safe_desc, sizeof(safe_desc),
                                  storage->StorageDescription);
                    printf("LOG:  存储 %u：%s\\n", storage->id, safe_desc);
                    fflush(stdout);
                    if (storage->id == target_storage) { install_storage = storage; break; }
                    storage = storage->next;
                }
                /* 指定了存储就必须用它：找不到直接报错，绝不
                 * 静默回退到 5:/6: 自动判定装错位置（用户
                 * 选了 NAND 却装到 SD，或反之）。 */
                if (!install_storage) {
                    printf("ERROR:指定存储 %u 不存在，请在 Switch 上确认 DBI 存储列表后重试\\n",
                           target_storage);
                    LIBMTP_Release_Device(device);
                    return 1;
                }
            }

            if (!install_storage) {
                // DBI storage numbering is language-independent: 5 = SD install,
                // 6 = NAND install. Localized DBI builds rename storages (e.g.
                // "5: Instalação no cartão SD"), so match the numeric prefix
                // first and only fall back to the English "install" suffix.
                LIBMTP_devicestorage_t *fallback_storage = NULL;
                storage = device->storage;
                while (storage) {
                    const char *desc = storage->StorageDescription ? storage->StorageDescription : "";
                    char safe_desc[512];
                    sanitize_copy(safe_desc, sizeof(safe_desc), desc);
                    printf("LOG:  存储 %u：%s\\n", storage->id, safe_desc); fflush(stdout);
                    if (strncmp(desc, "5:", 2) == 0) {
                        install_storage = storage; // SD install — preferred, stop here
                        printf("LOG:  → 安装存储！\\n"); fflush(stdout);
                        break;
                    }
                    if (strncmp(desc, "6:", 2) == 0 && !fallback_storage) {
                        fallback_storage = storage; // NAND install
                    }
                    int len = strlen(desc);
                    if (len >= 7 && !fallback_storage) {
                        const char *suffix = desc + len - 7; // "install" = 7 chars
                        if (strcasecmp(suffix, "install") == 0) {
                            fallback_storage = storage;
                        }
                    }
                    storage = storage->next;
                }
                if (!install_storage) install_storage = fallback_storage;
            }
            if (!install_storage) {
                printf("ERROR:未找到安装存储\\n");
                LIBMTP_Release_Device(device);
                return 1;
            }
            {
                char safe_desc[512];
                sanitize_copy(safe_desc, sizeof(safe_desc),
                              install_storage->StorageDescription);
                printf("LOG:使用存储 %u：%s\\n", install_storage->id,
                       safe_desc[0] ? safe_desc : "?");
                fflush(stdout);
            }

            // Send each file
            for (int i = 0; i < file_count; i++) {
                if (!files[i].path) continue;
                if (cancel_requested()) {
                    printf("ERROR:已取消\\n");
                    LIBMTP_Release_Device(device);
                    return 70;
                }
                {
                    char safe_name[512];
                    sanitize_copy(safe_name, sizeof(safe_name), files[i].name);
                    printf("LOG:正在安装 %s（%llu 字节）\\n", safe_name,
                           (unsigned long long)files[i].size);
                    fflush(stdout);
                }

                LIBMTP_file_t *fileMeta = LIBMTP_new_file_t();
                fileMeta->filename = strdup(files[i].name);
                fileMeta->filesize = files[i].size;
                fileMeta->filetype = LIBMTP_FILETYPE_UNKNOWN;
                fileMeta->parent_id = 0xFFFFFFFF; // root of install storage
                fileMeta->storage_id = install_storage->id;

                g_current_name = files[i].name;
                g_last_sent = 0;
                g_last_at = 0;
                int ret = LIBMTP_Send_File_From_File(
                    device,
                    files[i].path,
                    fileMeta,
                    progress_callback,
                    NULL  // callback data
                );

                LIBMTP_destroy_file_t(fileMeta);

                if (ret != 0) {
                    if (cancel_requested()) {
                        printf("ERROR:已取消\\n");
                        LIBMTP_Clear_Errorstack(device);
                        LIBMTP_Release_Device(device);
                        return 70;
                    }
                    LIBMTP_error_t *errstack = LIBMTP_Get_Errorstack(device);
                    char safe_name[512];
                    char safe_error[1024];
                    sanitize_copy(safe_name, sizeof(safe_name), files[i].name);
                    sanitize_copy(safe_error, sizeof(safe_error),
                                  errstack ? errstack->error_text : NULL);
                    printf("ERROR:%s 传输失败：%s\\n", safe_name,
                           safe_error[0] ? safe_error : "未知");
                    LIBMTP_Clear_Errorstack(device);
                    LIBMTP_Release_Device(device);
                    return 1;
                }

                {
                    char safe_name[512];
                    sanitize_copy(safe_name, sizeof(safe_name), files[i].name);
                    printf("LOG:%s 已安装\\n", safe_name);
                    printf("PROGRESS:%s:%llu:%llu\\n", safe_name,
                           (unsigned long long)files[i].size,
                           (unsigned long long)files[i].size);
                    fflush(stdout);
                }
            }

            LIBMTP_Release_Device(device);
            printf("OK\\n");
            return 0;
        }
        """
    }
}
