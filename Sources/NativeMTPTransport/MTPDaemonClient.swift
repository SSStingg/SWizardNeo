import Foundation
import Localization
#if canImport(Darwin)
import Darwin
#endif

/// MTP 文件管理守护进程的客户端抽象，便于状态层注入 mock 测试。
public protocol MTPFileDaemonProtocol: AnyObject, Sendable {
    var isRunning: Bool { get }
    /// 守护进程探活发现 Switch 断开（按 B 退出 MTP 等）时回调。
    var onDeviceGone: (@Sendable (String) -> Void)? { get set }
    /// 上传暂存/下载落点目录（守护进程只认这里的单层文件名）。
    var stagingDirectory: URL? { get }

    /// 编译并提权启动守护进程（弹一次管理员密码），随后 HELLO 鉴权。
    func start(onLog: @escaping @Sendable (String) -> Void) async throws
    func openDevice() async throws
    /// 释放设备给安装让路，进程与 socket 保留，恢复时不用再输密码。
    func suspend() async throws
    func resume() async throws
    func listStorages() async throws -> [MTPDaemonStorage]
    /// 设备基本信息（型号/序列号/固件版本等，DBI 未报告的字段为空串）。
    func deviceInfo() async throws -> MTPDeviceInfo
    func list(storageID: UInt32, parentID: UInt32,
              onItem: @escaping @Sendable (MTPDaemonItem) -> Void) async throws -> (count: Int, skipped: Int)
    func stat(itemID: UInt32) async throws -> MTPDaemonItem
    func resolve(storageID: UInt32, path: String) async throws -> (itemID: UInt32, isDirectory: Bool)
    func mkdir(storageID: UInt32, parentID: UInt32, name: String) async throws -> (itemID: UInt32, existed: Bool)
    func upload(storageID: UInt32, parentID: UInt32, name: String, stagingName: String,
                size: UInt64, overwrite: MTPOverwriteMode,
                onProgress: @escaping @Sendable (UInt64, UInt64) -> Void) async throws -> (itemID: UInt32, replaced: Bool, skipped: Bool)
    func download(itemID: UInt32, stagingName: String,
                  onProgress: @escaping @Sendable (UInt64, UInt64) -> Void) async throws -> UInt64
    func delete(itemID: UInt32, recursive: Bool,
                onProgressCount: @escaping @Sendable (Int) -> Void) async throws -> Int
    func rename(itemID: UInt32, newName: String) async throws
    /// 取消当前进行中的命令（传输/列目录/删除），无进行中命令时无操作。
    func cancelCurrent()
    func quit() async
}

/// 真实客户端：运行时编译 C 助手，osascript 一次提权启动长驻守护进程，
/// 之后全部走 Unix socket 行协议。参数不拼进源码，只走 socket。
public final class PrivilegedMTPDaemonClient: MTPFileDaemonProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let writeLock = NSLock()
    private let requestQueue = DispatchQueue(label: "swizardneo.mtpd.requests")
    private var fd: Int32 = -1
    private var baseDirectory: URL?
    private var token = ""
    private var nextRequestID: UInt64 = 1
    private var activeRequestID: UInt64?
    /// 已入队未执行的请求取消标志表（lock 保护）：cancelCurrent
    /// 不只取消正在执行的，还要让排队中的请求轮到时直接作废，
    /// 绝不出现「取消了当前传输，排队的下一个上传又跑起来」。
    private var pendingCancellations: [UInt64: RequestCancellation] = [:]
    private var readLeftover = Data()
    private var logHandler: (@Sendable (String) -> Void)?
    private var deviceGoneHandler: (@Sendable (String) -> Void)?
    private var heartbeatTask: Task<Void, Never>?
    /// start 并发守卫：同一时刻只允许一个启动流程（防重复弹密码/双守护进程）。
    private var isStarting = false
    /// 守护进程代次：quit/start 后递增，排队中的旧请求凭它作废，
    /// 绝不把旧命令写进新守护进程的 socket。
    private var daemonGeneration = 0

    public var onDeviceGone: (@Sendable (String) -> Void)? {
        get { lock.withLock { deviceGoneHandler } }
        set { lock.withLock { deviceGoneHandler = newValue } }
    }

    public init() {}

    public var isRunning: Bool {
        lock.withLock { fd >= 0 }
    }

    public var stagingDirectory: URL? {
        lock.withLock { baseDirectory?.appendingPathComponent("staging") }
    }

    // MARK: - 启动

    public func start(onLog: @escaping @Sendable (String) -> Void) async throws {
        // 并发 start 合并：已有人在启动就等它结束，成功直接返回，
        // 失败再由等待者接力尝试（同一时刻只有一个启动流程）。
        while true {
            if isRunning { return }
            let claimed = lock.withLock { () -> Bool in
                if isStarting { return false }
                isStarting = true
                return true
            }
            if claimed { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        defer { lock.withLock { isStarting = false } }
        if isRunning { return }
        let generation = lock.withLock { daemonGeneration }
        lock.withLock { logHandler = onLog }

        // socket 断开后守护进程保留 30 秒同 token 重连宽限：
        // 先试免密重连旧守护进程，成功直接返回，不弹管理员
        // 密码。只有确认旧守护进程已死（connect 被拒/socket
        // 已消失）才清旧工作目录再全新启动，否则下面覆盖
        // baseDirectory 后旧目录连同暂存文件永久泄漏在
        // /private/tmp。旧守护进程还活着（忙于恢复收尾/鉴权
        // 失败）时保留 base/token 报错，绝不删活进程的目录
        // 再拉第二个守护进程抢设备。
        switch await reconnectRetainedDaemon(generation: generation, onLog: onLog) {
        case .reconnected:
            return
        case .cancelled:
            throw CancellationError()
        case .aliveBusy(let error):
            throw error
        case .unavailable:
            break
        }
        guard lock.withLock({ daemonGeneration }) == generation else {
            throw CancellationError()
        }
        cleanupAfterFailure()

        let fileManager = FileManager.default
        let base = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("swizardneo_mtpd_\(UUID().uuidString)")
        let staging = base.appendingPathComponent("staging")
        do {
            try fileManager.createDirectory(
                at: staging, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try fileManager.setAttributes([.posixPermissions: 0o700],
                                          ofItemAtPath: base.path)
        } catch {
            throw MTPDaemonError(code: "IO_ERROR",
                                 message: trf("创建守护进程工作目录失败：{0}", error.localizedDescription))
        }

        let newToken = (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "").lowercased()
        let tokenFile = base.appendingPathComponent("token")
        guard fileManager.createFile(atPath: tokenFile.path,
                                     contents: Data((newToken + "\n").utf8),
                                     attributes: [.posixPermissions: 0o600]) else {
            try? fileManager.removeItem(at: base)
            throw MTPDaemonError(code: "IO_ERROR", message: tr("创建鉴权文件失败。"))
        }

        let sourceFile = base.appendingPathComponent("mtpd.c")
        let binaryFile = base.appendingPathComponent("mtpd")
        do {
            try MTPDaemonSource.source.write(to: sourceFile, atomically: true, encoding: .utf8)
        } catch {
            try? fileManager.removeItem(at: base)
            throw MTPDaemonError(code: "IO_ERROR",
                                 message: trf("写入守护进程源码失败：{0}", error.localizedDescription))
        }

        lock.withLock {
            baseDirectory = base
            token = newToken
        }

        onLog(tr("正在请求管理员权限以启动文件管理守护进程…"))
        // 守护进程自己 double-fork + setsid 脱离，父进程立即退出；
        // osascript 环境无控制终端，nohup 会报 can't detach from console。
        let shellCommand = "cc -O2 -o '\(binaryFile.path)' '\(sourceFile.path)' "
            + "-I/opt/homebrew/include -L/opt/homebrew/lib -lmtp -lusb-1.0 "
            + "&& '\(binaryFile.path)' '\(base.path)' \(getuid()) "
            + ">>'\(base.path)/daemon.log' 2>&1 && echo SWIZARD_DAEMON_STARTED"
        do {
            try await runPrivilegedShell(shellCommand)
        } catch {
            cleanupAfterFailure()
            throw error
        }

        // 启动期间被 quit 打断：刚拉起的守护进程随工作目录一起清掉
        guard lock.withLock({ daemonGeneration }) == generation else {
            cleanupAfterFailure()
            throw CancellationError()
        }

        // 等 socket 出现并连接
        let socketPath = base.appendingPathComponent("mtpd.sock").path
        var connectedFD: Int32 = -1
        for _ in 0..<50 {
            connectedFD = Self.connectUnixSocket(path: socketPath)
            if connectedFD >= 0 { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard connectedFD >= 0 else {
            let logTail = (try? String(contentsOf: base.appendingPathComponent("daemon.log"),
                                       encoding: .utf8)) ?? ""
            cleanupAfterFailure()
            throw MTPDaemonError(
                code: "LAUNCH",
                message: trf("守护进程启动后未响应。{0}", logTail.isEmpty ? "" : trf("日志：{0}", logTail)))
        }

        let generationStillCurrent = lock.withLock { () -> Bool in
            guard daemonGeneration == generation else { return false }
            daemonGeneration += 1 // 新守护进程新代次，旧排队请求作废
            fd = connectedFD
            // leftover 只在串行请求队列上读写：重置也入队，
            // 排在旧请求之后、HELLO 之前，绝不与在途 readLine
            // 并发写同一 Data（旧连接残行也不串进新连接）。
            enqueueLeftoverResetLocked()
            return true
        }
        guard generationStillCurrent else {
            close(connectedFD)
            cleanupAfterFailure()
            throw CancellationError()
        }

        do {
            _ = try await perform { id in MTPDaemonCodec.hello(id: id, token: newToken) }
        } catch {
            await quit()
            throw error
        }
        guard lock.withLock({ daemonGeneration }) == generation + 1 else {
            await quit()
            throw CancellationError()
        }
        onLog(tr("文件管理守护进程已启动。"))
        startHeartbeat()
    }

    /// leftover 重置入串行请求队列（调用方须持 lock，保证重置
    /// 排在之后入队的新请求之前）。readLeftover 只在请求队列
    /// 上访问，任何线程都不得直接写。
    private func enqueueLeftoverResetLocked() {
        requestQueue.async { [weak self] in
            self?.readLeftover = Data()
        }
    }

    /// 连接级错误（socket 读/写失败、响应过长、守护进程回
    /// id=0 的断开类错误）：invalidate fd 并回调 deviceGone，
    /// 界面立即变未连接，不再拿死 fd 假装 isRunning。
    /// 守护进程回的 DEVICE_GONE（会话恢复失败、进程还活着）
    /// 不走这里——那条路要保留 socket 自动重连免输密码。
    /// fd 已被 quit/看门狗先行作废时不重复关、不重复回调。
    private func invalidateConnection(
        fd currentFD: Int32, message: String,
        handler: (@Sendable (String) -> Void)?
    ) {
        // baseDirectory/token 保留：守护进程断开后保留 30 秒
        // 同 token 重连宽限，下次 start 先试免密重连（见
        // reconnectRetainedDaemon）；宽限过后仍未重连由延迟
        // 清理删目录，不无限保留。
        let snapshot = lock.withLock { () -> (generation: Int, base: URL?)? in
            guard fd == currentFD else { return nil }
            fd = -1
            daemonGeneration += 1 // 排队旧请求凭代次作废
            return (daemonGeneration, baseDirectory)
        }
        guard let snapshot else { return }
        // 持 writeLock 关 fd：与 cancelCurrent 的快照+写 CANCEL
        // 互斥，防关后 fd 号被新连接复用、CANCEL 写串话。
        writeLock.withLock {
            shutdown(currentFD, SHUT_RDWR)
            close(currentFD)
        }
        if let base = snapshot.base {
            scheduleRetainedCleanup(base: base, generation: snapshot.generation)
        }
        handler?(message)
    }

    /// socket 断开后保留工作目录给同 token 免密重连（守护进程
    /// 宽限 30 秒），但不能无限保留：确认守护进程已死且仍未
    /// 重连才删目录并清 token/base。守护进程崩溃时其
    /// cleanup_staging 不会跑，暂存区可能留 GB 级文件；不删
    /// 的话下次 start 覆盖 baseDirectory 后旧目录永久泄漏在
    /// /private/tmp。代次校验保证重连成功/新守护进程的目录
    /// 不被误删。
    ///
    /// 40 秒到时不等于守护进程已死：取消恢复链最坏约 63 秒
    /// （宽限 3 + USB 重置硬截止 30 + 恢复会话 15 + 清半成品
    /// 15），忙于收尾的守护进程超过断开宽限也不会退出。删
    /// 目录前必须探活 connect：被拒/socket 已消失才证明已
    /// 死；连得上（哪怕回 BUSY）或其它错误都当活着，保留
    /// 目录重排下一次探活，绝不删活进程目录。探活间隔 40
    /// 秒大于断开宽限 30 秒：空闲活进程被探活连接重置宽限
    /// 后也会在下次探活前自行退出，不会被探活续命不死。
    private func scheduleRetainedCleanup(base: URL, generation: Int) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 40) { [weak self] in
            guard let self else { return }
            let state = self.lock.withLock { () -> (current: Bool, starting: Bool) in
                (self.fd < 0 && self.daemonGeneration == generation
                    && self.baseDirectory == base,
                 self.isStarting)
            }
            // 已重连/新代次/已被清理：这条清理链作废。
            guard state.current else { return }
            if state.starting {
                // start 正在重连/清理旧目录，不抢在它脚下删；
                // 重排等它收尾（重连成功或全新启动后代次/base
                // 变化，下次探活自会作废；保留报错则继续探活）。
                self.scheduleRetainedCleanup(base: base, generation: generation)
                return
            }
            let probe = Self.connectUnixSocketDetailed(
                path: base.appendingPathComponent("mtpd.sock").path)
            if probe.fd >= 0 { close(probe.fd) }
            guard Self.isDaemonGone(connectError: probe.error) else {
                self.scheduleRetainedCleanup(base: base, generation: generation)
                return
            }
            let shouldRemove = self.lock.withLock { () -> Bool in
                // 探活期间 start 可能已介入：它自会确认已死后
                // 清目录全新启动，这里不抢删、不清它的状态。
                guard self.fd < 0, !self.isStarting,
                      self.daemonGeneration == generation,
                      self.baseDirectory == base else { return false }
                self.baseDirectory = nil
                self.token = ""
                return true
            }
            if shouldRemove {
                try? FileManager.default.removeItem(at: base)
            }
        }
    }

    private enum ReconnectOutcome {
        case reconnected, unavailable, cancelled
        /// 旧守护进程还活着但没重连上（忙于恢复收尾/鉴权
        /// 失败/无响应）：调用方保留 base/token 报错，绝不
        /// 删其工作目录再拉第二个守护进程。
        case aliveBusy(MTPDaemonError)
    }

    /// 先试同 token 重连旧守护进程（其保留 30 秒宽限，见
    /// MTPDaemonSource 的 DISCONNECT_GRACE_MS）：成功免管理
    /// 员密码。只有 connect 被拒/socket 已消失才证明守护
    /// 进程已死，返回 unavailable 由调用方清旧工作目录后走
    /// 全新启动；BUSY（旧命令还在收尾）、HELLO 超时/断开
    /// （已连上但主线程忙）、其它 connect 错误都不证明已
    /// 死，按活着忙重试。重试窗口 75 秒盖过取消恢复链最坏
    /// 时限（宽限 3 + USB 重置硬截止 30 + 恢复会话 15 + 清
    /// 半成品 15 ≈ 63 秒）：收尾一完成就抢在断开宽限退出前
    /// 重连上。窗口耗尽或鉴权被拒（活着但不接受本 token，
    /// 重试只会反复重置其断开宽限、永不退出）则 aliveBusy
    /// 保留 base 报错，等它退出后重试 start 再确认已死全新
    /// 启动，延迟清理探活也会回收目录。
    private func reconnectRetainedDaemon(
        generation: Int,
        onLog: @escaping @Sendable (String) -> Void
    ) async -> ReconnectOutcome {
        let retained = lock.withLock { () -> (base: URL, token: String)? in
            guard fd < 0, let baseDirectory, !token.isEmpty else { return nil }
            return (baseDirectory, token)
        }
        guard let retained else { return .unavailable }
        onLog(tr("正在自动重新连接…"))
        let socketPath = retained.base.appendingPathComponent("mtpd.sock").path
        let deadline = Date().addingTimeInterval(75)
        var loggedWaiting = false
        while true {
            guard lock.withLock({ daemonGeneration }) == generation else {
                return .cancelled
            }
            let attempt = Self.connectUnixSocketDetailed(path: socketPath)
            guard attempt.fd >= 0 else {
                if Self.isDaemonGone(connectError: attempt.error) {
                    return .unavailable
                }
                // 连不上但不证明已死（backlog 满/权限等）：
                // 当活着忙重试，窗口耗尽保留 base 报错。
                if Date() >= deadline {
                    return lock.withLock({ daemonGeneration }) == generation
                        ? Self.aliveBusyOutcome() : .cancelled
                }
                if !loggedWaiting {
                    loggedWaiting = true
                    onLog(tr("旧守护进程仍在恢复中，等待其收尾…"))
                }
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            let connectedFD = attempt.fd
            switch await helloOnReconnect(fd: connectedFD, token: retained.token) {
            case .authenticated:
                let published = lock.withLock { () -> Bool in
                    guard daemonGeneration == generation, fd < 0,
                          baseDirectory == retained.base else { return false }
                    daemonGeneration += 1 // 新连接新代次，旧排队请求作废
                    fd = connectedFD
                    return true
                }
                guard published else {
                    close(connectedFD)
                    return .cancelled
                }
                onLog(tr("文件管理守护进程已启动。"))
                startHeartbeat()
                return .reconnected
            case .busy, .unresponsive:
                close(connectedFD)
                if Date() >= deadline {
                    return lock.withLock({ daemonGeneration }) == generation
                        ? Self.aliveBusyOutcome() : .cancelled
                }
                if !loggedWaiting {
                    loggedWaiting = true
                    onLog(tr("旧守护进程仍在恢复中，等待其收尾…"))
                }
                try? await Task.sleep(for: .milliseconds(500))
                continue
            case .rejected(let error):
                close(connectedFD)
                return lock.withLock({ daemonGeneration }) == generation
                    ? .aliveBusy(error) : .cancelled
            }
        }
    }

    /// 重连窗口耗尽但旧守护进程未证明已死：保留 base/token
    /// 报错，不删目录、不拉第二个守护进程。
    private static func aliveBusyOutcome() -> ReconnectOutcome {
        .aliveBusy(MTPDaemonError(
            code: "BUSY",
            message: tr("旧守护进程仍在运行（可能正在恢复与 Switch 的连接），已保留其工作目录、未启动第二个守护进程。请稍后重试连接。")))
    }

    private enum HelloOutcome {
        case authenticated, busy
        /// 守护进程明确回了错误（AUTH 等）：活着但拒绝本次
        /// 鉴权，保留 base 报错，不重试、不删目录。
        case rejected(MTPDaemonError)
        /// 已连上但超时/EOF 无响应：主线程可能忙于收尾，
        /// 也可能正在退出；不证明已死，由上层重试并靠下一次
        /// connect 是否被拒区分。
        case unresponsive
    }

    /// 重连 HELLO 不走 perform：fd 尚未发布，失败不许触发
    /// invalidateConnection 的 deviceGone 回调打断正在进行
    /// 的 connect 代次。读行仍入串行请求队列，leftover 只
    /// 在该队列上读写；先重置 leftover，旧连接残行不串进
    /// 来。设 5 秒接收超时防守护进程卡死时 start 永久挂
    /// 住，成功后清掉超时恢复长连接语义。
    private func helloOnReconnect(
        fd connectedFD: Int32, token: String
    ) async -> HelloOutcome {
        let requestID = lock.withLock { () -> UInt64 in
            let id = nextRequestID
            nextRequestID += 1
            return id
        }
        var timeout = timeval()
        timeout.tv_sec = 5
        setsockopt(connectedFD, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))
        let outcome: HelloOutcome = await withCheckedContinuation {
            (continuation: CheckedContinuation<HelloOutcome, Never>) in
            requestQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: .unresponsive)
                    return
                }
                self.readLeftover = Data()
                // BUSY 时守护进程先回一行就关连接，HELLO 可能
                // 写不进去（EPIPE）：写失败不直接判死，继续读
                // 那行 BUSY 以便上层重试等旧命令收尾。
                try? self.writeAll(
                    fd: connectedFD,
                    text: MTPDaemonCodec.hello(id: requestID, token: token) + "\n")
                do {
                    while true {
                        let line = try self.readLine(fd: connectedFD)
                        guard let response = MTPDaemonCodec.parse(line: line)
                        else { continue }
                        switch response {
                        case .ok(let id, _) where id == requestID:
                            continuation.resume(returning: .authenticated)
                            return
                        case .error(let id, let code, let message)
                            where id == requestID || id == 0:
                            if code == "BUSY" {
                                continuation.resume(returning: .busy)
                            } else {
                                // AUTH 等明确错误回复证明守护进程
                                // 活着：保留 base 报错，绝不当已死
                                // 删目录拉第二个。
                                let text = message.isEmpty || message == "-"
                                    ? tr("守护进程拒绝了重新连接。") : message
                                continuation.resume(returning: .rejected(
                                    MTPDaemonError(code: code, message: text)))
                            }
                            return
                        default:
                            continue
                        }
                    }
                } catch {
                    // 接收超时/EOF/读错误：连上过就不证明已死，
                    // 上层重试并靠下一次 connect 区分死活。
                    continuation.resume(returning: .unresponsive)
                }
            }
        }
        if case .authenticated = outcome {
            var noTimeout = timeval()
            setsockopt(connectedFD, SOL_SOCKET, SO_RCVTIMEO, &noTimeout,
                       socklen_t(MemoryLayout<timeval>.size))
        }
        return outcome
    }

    private func cleanupAfterFailure() {
        let base = lock.withLock { () -> URL? in
            let base = baseDirectory
            baseDirectory = nil
            token = ""
            return base
        }
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func runPrivilegedShell(_ shellCommand: String) async throws {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        let output: (status: Int32, text: String) = try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        }.value
        guard output.status == 0, output.text.contains("SWIZARD_DAEMON_STARTED") else {
            let detail = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
            throw MTPDaemonError(
                code: "LAUNCH",
                message: detail.isEmpty
                    ? tr("启动守护进程失败（可能取消了管理员密码输入）。")
                    : trf("启动守护进程失败：{0}", detail))
        }
    }

    private static func connectUnixSocket(path: String) -> Int32 {
        connectUnixSocketDetailed(path: path).fd
    }

    /// 只有这两种 connect 错误证明守护进程已死：ECONNREFUSED
    /// 是 socket 文件还在但无人 listen（崩溃/被杀），ENOENT
    /// 是正常退出已 unlink socket。其余错误（EAGAIN backlog
    /// 满、EACCES 等）一律不证明已死，调用方必须保留其工作
    /// 目录当活着处理。
    private static func isDaemonGone(connectError: Int32) -> Bool {
        connectError == ECONNREFUSED || connectError == ENOENT
    }

    /// 带 errno 的 connect：重连与延迟清理探活靠它区分已死
    /// 与活着忙（见 isDaemonGone），不能只看 fd 成败。
    private static func connectUnixSocketDetailed(
        path: String
    ) -> (fd: Int32, error: Int32) {
        let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else { return (-1, errno) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(socketFD)
            return (-1, ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
            buffer[pathBytes.count] = 0
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(socketFD, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let connectError = errno
            close(socketFD)
            return (-1, connectError)
        }
        var one: Int32 = 1
        setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &one,
                   socklen_t(MemoryLayout<Int32>.size))
        return (socketFD, 0)
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                // 2.5 秒一跳：守护进程在 PING 时探活，设备消失会回
                // DEVICE_GONE 事件，界面几秒内变未连接；传输中跳过，
                // 靠传输本身的失败判定，不打扰。
                try? await Task.sleep(for: .milliseconds(2500))
                guard let self, self.isRunning else { return }
                let busy = self.lock.withLock { self.activeRequestID != nil }
                if !busy {
                    _ = try? await self.perform { id in
                        MTPDaemonCodec.request(id: id, command: "PING")
                    }
                }
            }
        }
    }

    // MARK: - 请求执行（串行队列，一次一条）

    private struct PerformResult {
        let fields: [String]
        let itemFields: [[String]]
    }

    /// 排队请求取消标志（任务取消时置位，请求真正执行前检查）。
    private final class RequestCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        var isCancelled: Bool { lock.withLock { cancelled } }
    }

    private func perform(
        buildLine: @escaping @Sendable (UInt64) -> String,
        onItem: (@Sendable ([String]) -> Void)? = nil,
        onProgress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws -> PerformResult {
        // 入队时就预留请求 ID 与代次并登记取消标志：取消能精确
        // 指向这条请求（包括还在排队的），quit/重启后排队中的
        // 旧请求也不会写进新 socket。
        let cancellation = RequestCancellation()
        let (requestID, generation) = lock.withLock { () -> (UInt64, Int) in
            let id = nextRequestID
            nextRequestID += 1
            pendingCancellations[id] = cancellation
            return (id, daemonGeneration)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                requestQueue.async { [weak self] in
                    guard let self else {
                        continuation.resume(throwing: MTPDaemonError(
                            code: "DEVICE_GONE", message: tr("守护进程客户端已释放。")))
                        return
                    }
                    do {
                        let result = try self.performSync(
                            requestID: requestID, generation: generation,
                            cancellation: cancellation,
                            buildLine: buildLine,
                            onItem: onItem, onProgress: onProgress)
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: { [weak self] in
            cancellation.cancel()
            // 已在执行的请求发 CANCEL 打断；还在排队的靠标志位跳过
            self?.cancelRequestIfActive(requestID)
        }
    }

    private func cancelRequestIfActive(_ requestID: UInt64) {
        // 与 performSync 同锁序：还在排队就只置标志（调用方已置），
        // 已 active 则命令必已写出，此时写 CANCEL 守护进程必认。
        writeLock.lock()
        defer { writeLock.unlock() }
        let (currentFD, cancelID) = lock.withLock { () -> (Int32, UInt64?) in
            if pendingCancellations[requestID] != nil {
                pendingCancellations[requestID]?.cancel()
                return (-1, nil)
            }
            guard activeRequestID == requestID, fd >= 0 else { return (-1, nil) }
            let cancelID = nextRequestID
            nextRequestID += 1
            return (fd, cancelID)
        }
        guard currentFD >= 0, let cancelID else { return }
        try? writeAllLocked(
            fd: currentFD,
            text: MTPDaemonCodec.cancel(id: cancelID, targetID: requestID) + "\n")
    }

    private func performSync(
        requestID: UInt64,
        generation: Int,
        cancellation: RequestCancellation,
        buildLine: (UInt64) -> String,
        onItem: (@Sendable ([String]) -> Void)?,
        onProgress: (@Sendable (UInt64, UInt64) -> Void)?
    ) throws -> PerformResult {
        // 锁序固定 writeLock -> lock（cancelCurrent/cancelRequest
        // 同序）：「摘除排队登记 + 标记 active + 写出命令」与
        // 「快照排队/当前 + 写出 CANCEL」互斥。否则 CANCEL 可能
        // 先于命令本身写进 socket，守护进程回 OK 无事可取消，
        // 命令随后照常执行——取消就丢了。
        writeLock.lock()
        let started: (Int32, (@Sendable (String) -> Void)?,
                      (@Sendable (String) -> Void)?)? = lock.withLock {
            pendingCancellations.removeValue(forKey: requestID)
            guard !cancellation.isCancelled,
                  daemonGeneration == generation, fd >= 0 else { return nil }
            activeRequestID = requestID
            return (fd, logHandler, deviceGoneHandler)
        }
        guard let (currentFD, handler, goneHandler) = started else {
            writeLock.unlock()
            if cancellation.isCancelled {
                throw MTPDaemonError(code: "CANCELLED", message: tr("请求已取消。"))
            }
            throw MTPDaemonError(code: "DEVICE_GONE",
                                 message: tr("文件管理守护进程未运行，请先连接。"))
        }
        do {
            try writeAllLocked(fd: currentFD, text: buildLine(requestID) + "\n")
        } catch {
            writeLock.unlock()
            lock.withLock {
                if activeRequestID == requestID { activeRequestID = nil }
            }
            // 写 socket 失败即连接已死：invalidate + 回调，
            // 不留死 fd 让 isRunning 继续假装守护进程活着。
            invalidateConnection(
                fd: currentFD,
                message: (error as? MTPDaemonError)?.message
                    ?? tr("与守护进程的连接已断开。"),
                handler: goneHandler)
            throw error
        }
        writeLock.unlock()
        defer {
            lock.withLock {
                if activeRequestID == requestID { activeRequestID = nil }
            }
        }

        var itemFields: [[String]] = []
        while true {
            let line: String
            do {
                line = try readLine(fd: currentFD)
            } catch {
                // 读 socket 失败/EOF/响应过长都是连接级错误：
                // 本函数就在串行队列上，leftover 直接清；
                // invalidate fd 并回调 deviceGone 后再上抛。
                readLeftover = Data()
                invalidateConnection(
                    fd: currentFD,
                    message: (error as? MTPDaemonError)?.message
                        ?? tr("与守护进程的连接已断开。"),
                    handler: goneHandler)
                throw error
            }
            guard let response = MTPDaemonCodec.parse(line: line) else { continue }
            switch response {
            case .log(let message):
                handler?(message)
            case .deviceGone(let message):
                // 无主事件：通知状态层后继续等本条命令的响应
                goneHandler?(message)
            case .progress(let id, let sent, let total):
                if id == requestID { onProgress?(sent, total) }
            case .item(let id, let fields):
                if id == requestID {
                    itemFields.append(fields)
                    onItem?(fields)
                }
            case .ok(let id, let fields):
                if id == requestID {
                    return PerformResult(fields: fields, itemFields: itemFields)
                }
            case .error(let id, let code, let message):
                if id == requestID {
                    throw MTPDaemonError(code: code, message: message)
                }
                if id == 0 && (code == "BUSY" || code == "AUTH"
                               || code == "BAD_REQUEST") {
                    // id=0 断开类错误：守护进程随即关连接
                    // （已有连接占用/鉴权超时/请求过长），
                    // 连接已不可用，invalidate + 回调后上抛。
                    let text = code == "BUSY"
                        ? tr("守护进程已有连接占用。") : message
                    readLeftover = Data()
                    invalidateConnection(fd: currentFD, message: text,
                                         handler: goneHandler)
                    throw MTPDaemonError(code: code, message: text)
                }
            }
        }
    }

    private func writeAll(fd: Int32, text: String) throws {
        try writeLock.withLock {
            try writeAllLocked(fd: fd, text: text)
        }
    }

    private func writeAllLocked(fd: Int32, text: String) throws {
        let bytes = Array(text.utf8)
        var sent = 0
        while sent < bytes.count {
            let written = bytes.withUnsafeBufferPointer { buffer in
                write(fd, buffer.baseAddress! + sent, bytes.count - sent)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw MTPDaemonError(code: "DEVICE_GONE",
                                     message: tr("与守护进程的连接已断开。"))
            }
            guard written > 0 else {
                throw MTPDaemonError(code: "DEVICE_GONE",
                                     message: tr("与守护进程的连接已断开。"))
            }
            sent += written
        }
    }

    private func readLine(fd: Int32) throws -> String {
        while true {
            if let newlineIndex = readLeftover.firstIndex(of: 0x0A) {
                let lineData = readLeftover[..<newlineIndex]
                readLeftover = Data(readLeftover[(newlineIndex + 1)...])
                return String(data: lineData, encoding: .utf8) ?? ""
            }
            var buffer = [UInt8](repeating: 0, count: 8192)
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw MTPDaemonError(code: "DEVICE_GONE",
                                     message: tr("与守护进程的连接已断开。"))
            }
            if count == 0 {
                throw MTPDaemonError(code: "DEVICE_GONE",
                                     message: tr("守护进程已退出或连接被关闭。"))
            }
            readLeftover.append(contentsOf: buffer[..<count])
            if readLeftover.count > 1_048_576 {
                throw MTPDaemonError(code: "BAD_RESPONSE",
                                     message: tr("守护进程响应过长，已断开。"))
            }
        }
    }

    public func cancelCurrent() {
        // 排队中的请求一并取消：它们轮到执行时凭标志直接作废，
        // 不写进 socket。快照时刻之后新入队的请求是取消之后
        // 发起的新操作，不受影响。锁序 writeLock -> lock，
        // 与 performSync 一致，保证 CANCEL 不先于命令写出。
        writeLock.lock()
        let (currentFD, target, cancelID) = lock.withLock { () -> (Int32, UInt64?, UInt64) in
            let queued = Array(pendingCancellations.values)
            pendingCancellations.removeAll()
            queued.forEach { $0.cancel() }
            let currentFD = fd
            let target = activeRequestID
            let cancelID = nextRequestID
            nextRequestID += 1
            return (currentFD, target, cancelID)
        }
        if currentFD >= 0, let target {
            try? writeAllLocked(
                fd: currentFD,
                text: MTPDaemonCodec.cancel(id: cancelID, targetID: target) + "\n")
        }
        writeLock.unlock()
        guard currentFD >= 0, let target else { return }
        // 看门狗（最后兜底）：守护进程取消后会先在进程内恢复连接
        // （进度回调中止 -> 宽限期满重置 USB 打断阻塞 -> 重开会话，
        // 约需数秒到十几秒），正常会回 CANCELLED 且保持连接。
        // 90 秒仍不回才断开 socket 让请求以 DEVICE_GONE 收尾，
        // 界面状态闭环，不再永远卡「正在传输」。时限须盖住
        // 守护进程最坏收尾链：取消宽限 3 秒 + USB 重置硬截止
        // 30 秒 + 恢复会话 15 秒 + 清半成品 15 秒 ≈ 63 秒，
        // 旧的 45 秒会在守护进程正常恢复途中误断连接。
        DispatchQueue.global().asyncAfter(deadline: .now() + 90) { [weak self] in
            guard let self else { return }
            let stale: (fd: Int32, base: URL?,
                        handler: (@Sendable (String) -> Void)?)? =
                self.lock.withLock {
                    guard self.activeRequestID == target,
                          self.fd == currentFD else { return nil }
                    self.fd = -1
                    self.daemonGeneration += 1 // 排队旧请求作废
                    let base = self.baseDirectory
                    self.baseDirectory = nil
                    self.token = ""
                    // leftover 重置入串行队列，排在被 shutdown
                    // 唤醒的旧请求之后，绝不在本线程直接写。
                    self.enqueueLeftoverResetLocked()
                    return (currentFD, base, self.deviceGoneHandler)
                }
            if let stale {
                self.writeLock.withLock {
                    shutdown(stale.fd, SHUT_RDWR)
                    close(stale.fd)
                }
                // 工作目录一并删：不清的话 stagingDirectory 还指着
                // 死守护进程的目录，下次 start 覆盖 base 后旧目录
                // 连同 token/暂存文件永久泄漏在 /private/tmp。
                if let base = stale.base {
                    try? FileManager.default.removeItem(at: base)
                }
                stale.handler?(tr("与守护进程的连接已断开。"))
            }
        }
    }

    public func quit() async {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        cancelCurrent()
        let (currentFD, base, quitID) = lock.withLock { () -> (Int32, URL?, UInt64) in
            let currentFD = fd
            let base = baseDirectory
            let quitID = nextRequestID
            nextRequestID += 1
            fd = -1
            baseDirectory = nil
            token = ""
            daemonGeneration += 1 // 排队旧请求与进行中的 start 全部作废
            enqueueLeftoverResetLocked()
            return (currentFD, base, quitID)
        }
        if currentFD >= 0 {
            try? writeAll(fd: currentFD,
                          text: MTPDaemonCodec.request(id: quitID, command: "QUIT") + "\n")
            try? await Task.sleep(for: .milliseconds(300))
            // shutdown 先唤醒阻塞在 read 的请求线程，再 close；
            // 只 close 不保证唤醒，且 fd 号可能被复用误伤新连接。
            shutdown(currentFD, SHUT_RDWR)
            close(currentFD)
        }
        if let base {
            try? FileManager.default.removeItem(at: base)
        }
    }

    // MARK: - 命令

    public func openDevice() async throws {
        _ = try await perform { id in MTPDaemonCodec.request(id: id, command: "OPEN") }
    }

    public func suspend() async throws {
        guard isRunning else { return }
        _ = try await perform { id in MTPDaemonCodec.request(id: id, command: "SUSPEND") }
    }

    public func resume() async throws {
        _ = try await perform { id in MTPDaemonCodec.request(id: id, command: "RESUME") }
    }

    public func listStorages() async throws -> [MTPDaemonStorage] {
        let result = try await perform { id in
            MTPDaemonCodec.request(id: id, command: "LIST_STORAGES")
        }
        return result.itemFields.compactMap { MTPDaemonCodec.parseStorage(fields: $0) }
            .sortedForDisplay()
    }

    public func deviceInfo() async throws -> MTPDeviceInfo {
        let result = try await perform { id in
            MTPDaemonCodec.request(id: id, command: "DEVICE_INFO")
        }
        guard let info = MTPDaemonCodec.parseDeviceInfo(fields: result.fields) else {
            throw MTPDaemonError(code: "BAD_RESPONSE",
                                 message: tr("守护进程 DEVICE_INFO 响应无法解析。"))
        }
        return info
    }

    public func list(storageID: UInt32, parentID: UInt32,
                     onItem: @escaping @Sendable (MTPDaemonItem) -> Void) async throws -> (count: Int, skipped: Int) {
        let result = try await perform(
            buildLine: { id in MTPDaemonCodec.list(id: id, storageID: storageID, parentID: parentID) },
            onItem: { fields in
                if let item = MTPDaemonCodec.parseItem(fields: fields) {
                    onItem(item)
                }
            })
        let count = result.fields.first.flatMap(Int.init) ?? result.itemFields.count
        let skipped = result.fields.count > 1 ? (Int(result.fields[1]) ?? 0) : 0
        return (count, skipped)
    }

    public func stat(itemID: UInt32) async throws -> MTPDaemonItem {
        let result = try await perform { id in
            MTPDaemonCodec.request(id: id, command: "STAT", arguments: [String(itemID)])
        }
        guard let item = MTPDaemonCodec.parseItem(fields: result.fields) else {
            throw MTPDaemonError(code: "BAD_RESPONSE", message: tr("守护进程 STAT 响应无法解析。"))
        }
        return item
    }

    public func resolve(storageID: UInt32, path: String) async throws -> (itemID: UInt32, isDirectory: Bool) {
        let result = try await perform { id in
            MTPDaemonCodec.resolve(id: id, storageID: storageID, path: path)
        }
        guard result.fields.count >= 2, let itemID = UInt32(result.fields[0]) else {
            throw MTPDaemonError(code: "BAD_RESPONSE", message: tr("守护进程 RESOLVE 响应无法解析。"))
        }
        return (itemID, result.fields[1] == "1")
    }

    public func mkdir(storageID: UInt32, parentID: UInt32, name: String) async throws -> (itemID: UInt32, existed: Bool) {
        let result = try await perform { id in
            MTPDaemonCodec.mkdir(id: id, storageID: storageID, parentID: parentID, name: name)
        }
        guard result.fields.count >= 2, let itemID = UInt32(result.fields[0]) else {
            throw MTPDaemonError(code: "BAD_RESPONSE", message: tr("守护进程 MKDIR 响应无法解析。"))
        }
        return (itemID, result.fields[1] == "1")
    }

    public func upload(storageID: UInt32, parentID: UInt32, name: String, stagingName: String,
                       size: UInt64, overwrite: MTPOverwriteMode,
                       onProgress: @escaping @Sendable (UInt64, UInt64) -> Void) async throws -> (itemID: UInt32, replaced: Bool, skipped: Bool) {
        let result = try await perform(
            buildLine: { id in
                MTPDaemonCodec.upload(id: id, storageID: storageID, parentID: parentID,
                                      name: name, stagingName: stagingName, size: size,
                                      overwrite: overwrite)
            },
            onProgress: onProgress)
        guard result.fields.count >= 3, let itemID = UInt32(result.fields[0]) else {
            throw MTPDaemonError(code: "BAD_RESPONSE", message: tr("守护进程 UPLOAD 响应无法解析。"))
        }
        return (itemID, result.fields[1] == "1", result.fields[2] == "1")
    }

    public func download(itemID: UInt32, stagingName: String,
                         onProgress: @escaping @Sendable (UInt64, UInt64) -> Void) async throws -> UInt64 {
        let result = try await perform(
            buildLine: { id in MTPDaemonCodec.download(id: id, itemID: itemID, stagingName: stagingName) },
            onProgress: onProgress)
        guard let size = result.fields.first.flatMap(UInt64.init) else {
            throw MTPDaemonError(code: "BAD_RESPONSE", message: tr("守护进程 DOWNLOAD 响应无法解析。"))
        }
        return size
    }

    public func delete(itemID: UInt32, recursive: Bool,
                       onProgressCount: @escaping @Sendable (Int) -> Void) async throws -> Int {
        let result = try await perform(
            buildLine: { id in MTPDaemonCodec.delete(id: id, itemID: itemID, recursive: recursive) },
            onProgress: { sent, _ in onProgressCount(Int(sent)) })
        guard let count = result.fields.first.flatMap(Int.init) else {
            throw MTPDaemonError(code: "BAD_RESPONSE", message: tr("守护进程 DELETE 响应无法解析。"))
        }
        return count
    }

    public func rename(itemID: UInt32, newName: String) async throws {
        _ = try await perform { id in
            MTPDaemonCodec.rename(id: id, itemID: itemID, newName: newName)
        }
    }
}
