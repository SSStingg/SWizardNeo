import Foundation
import Darwin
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
        // 0600：取消标志只给本用户与 root helper 看。
        FileManager.default.createFile(
            atPath: url.path, contents: Data(),
            attributes: [.posixPermissions: 0o600])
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
        // 文件名含控制字符（换行等）一律拒绝：它会拼进安装清单、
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
        // 取消标志与清单同目录，助手启动即查。
        // 取消标志文件与源码/二进制同目录：helper 启动即查，
        // 编译期间取消、osascript 被 terminate 后孤儿 shell
        // 仍把 helper 拉起来时，helper 见标志立即退出。
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("swizardneo_mtp_\(UUID().uuidString)")
        // 0700：清单/取消标志在里面，root helper 读，
        // 同机其他用户不许看清单、不许抢先落取消标志。
        try Self.createPrivateDirectory(at: tempDir)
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
        // 0700：暂存的游戏包只给本用户与 root helper。
        try Self.createPrivateDirectory(at: stagingDir)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        var stagedFiles: [FileToInstall] = []
        for file in files {
            try Task.checkCancellation()
            let source = URL(fileURLWithPath: file.path)
            // 暂存名用 UUID，不用原文件名：同名文件不撞车，
            // 原名只作为 MTP 文件名经清单传给 helper。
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

        // 安装助手预编译打包在 App 内（Contents/Helpers/mtp-install），
        // 参数走清单文件；提权前校验包内路径与签名。
        // 不再运行时现编译，不依赖 Homebrew / Xcode 命令行工具。
        let helperPath: String
        do {
            helperPath = try MTPHelperLocator
                .verifiedHelperPath(named: "mtp-install")
        } catch {
            throw IOUSBHostError.claimFailed(String(describing: error))
        }
        let manifest = Self.buildManifest(
            vendorID: vendorID, productID: productID,
            files: stagedFiles, targetStorageID: targetStorageID,
            cancelFilePath: cancelFile.path)
        let manifestFile = tempDir.appendingPathComponent("manifest.txt")
        // 0600 落盘（不用 atomic 写：其临时文件权限随
        // umask，清单含暂存路径，不给其他用户看）。
        guard FileManager.default.createFile(
            atPath: manifestFile.path,
            contents: Data(manifest.utf8),
            attributes: [.posixPermissions: 0o600]) else {
            throw IOUSBHostError.claimFailed("安装清单写入失败，已中止安装。")
        }

        onLog("正在请求管理员权限…")

        // 路径走 shell 单引号 + AppleScript 字符串双层转义：
        // 临时目录含引号/空格/美元符也不破命令、不注入。
        let runCmd = "\(Self.shellQuoted(helperPath)) "
            + "\(Self.shellQuoted(manifestFile.path)) 2>&1"
        let osascript = "do shell script \(Self.appleScriptStringLiteral(runCmd)) with administrator privileges"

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

        // 回收子进程，绝不留僵尸：等满超时（取消 2 秒、
        // 正常 30 秒）还没退就 terminate，宽限 2 秒仍不退
        // SIGKILL，最后轮询摘牌。杀的只是
        // osascript 本身；root helper 孙进程由取消标志+
        // 看门狗收尾，不靠信号（本进程无权）。
        await Self.reapProcess(
            process, timeout: cancelState.isCancelled ? 2 : 30)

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
        // 退出码 0 但没回 OK 行也判失败：OK 是「全部装完」
        // 的唯一凭证，osascript/shell 正常退出不等于装完
        // （helper 被信号带走、输出截断都可能 0 退出无 OK）。
        throw IOUSBHostError.claimFailed(
            "特权 MTP 会话未回报完成（退出代码 \(process.terminationStatus)），已按失败处理，请确认 Switch 上安装结果后重试。")
    }

    /// 建 0700 私有目录：createDirectory 的 attributes
    /// 可能被 umask 削掉，再 setAttributes 钉死一次。
    static func createPrivateDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// 等子进程退出并摘牌，超时逐级强杀，绝不留僵尸：
    /// timeout 内自然退出最好；超时 terminate（SIGTERM），
    /// 宽限 2 秒仍不退 SIGKILL；无论哪条路最后都
    /// 轮询回收退出状态（不用 waitUntilExit，async 里会死锁）。
    static func reapProcess(_ process: Process,
                            timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if process.isRunning {
            process.terminate()
            let graceDeadline = Date().addingTimeInterval(2)
            while process.isRunning && Date() < graceDeadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        // 不用 waitUntilExit：async 上下文里它可能死等退出
        // 通知（实测挂死）。轮询 isRunning 有界等待，超时
        // 也返回，宁留僵尸不挂死界面。
        let reapDeadline = Date().addingTimeInterval(5)
        while process.isRunning && Date() < reapDeadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// 分块暂存拷贝，块间查取消：copyItem 拷几个 GB 期间
    /// 取消毫无反应，界面像卡死。
    private static func copyFileCancellable(from source: URL, to dest: URL,
                                            cancelState: MTPCancelState) throws {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        FileManager.default.createFile(
            atPath: dest.path, contents: nil,
            attributes: [.posixPermissions: 0o600])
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

    // MARK: - Manifest

    /// 安装清单：助手（Helpers/mtp-install.c）按行读取。
    /// 第 1 行 vendor/product（十六进制）/target_storage/has_override，
    /// 第 2 行取消标志文件路径，其后每行 size<TAB>暂存路径<TAB>文件名。
    /// 文件名含控制字符（含 TAB/换行）已在 installBody 入口拒绝，
    /// 字段不会被注入拆行。
    public static func buildManifest(
        vendorID: UInt16,
        productID: UInt16,
        files: [FileToInstall],
        targetStorageID: UInt32? = nil,
        cancelFilePath: String? = nil
    ) -> String {
        var lines = [
            String(format: "%04x %04x %u %d", vendorID, productID,
                   targetStorageID ?? 0, targetStorageID != nil ? 1 : 0),
            cancelFilePath ?? "",
        ]
        for file in files {
            lines.append("\(file.size)\t\(file.path)\t\(file.name)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
