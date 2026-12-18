import Foundation
import Localization
#if canImport(Darwin)
import Darwin
#endif

/// 原生 FTP 上传：自己走 PASV + STOR，逐块发送并按 send()
/// 实际返回的字节计数。旧方案解析 curl --progress-bar 的
/// 百分比再乘文件大小推算字节，真机出现 18 秒 801MB、
/// 44.6MB/s 的假象（实际约 5MB/s），百分比与真实发送量
/// 对不上且无从定位。原生计数后字节、百分比、速度同源。
///
/// 数据 socket 发送缓冲压到 256KB：send() 在对端接收慢时
/// 阻塞等待，已计数 ≈ 对端已收 + 至多一个小缓冲，
/// 不会把内核里排队未达的数据冒充已传输。
public final class FTPUploadClient: FTPUploadClientProtocol, @unchecked Sendable {

    public init() {}

    public func upload(
        file: URL,
        to connection: FTPConnectionInfo,
        onProgress: @escaping @Sendable (UInt64) -> Void,
        onLog: @escaping @Sendable (String) -> Void
    ) async throws {
        try Task.checkCancellation()
        let session = FTPUploadSession(file: file, connection: connection,
                                       onProgress: onProgress, onLog: onLog)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // 阻塞 socket I/O 跑 GCD 队列，不占 Swift 协作线程池。
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try session.run()
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            // 取消必须真通知 Switch：ABOR + 强制重置连接（见
            // SocketRegistry.cancelAll），普通关 socket 是正常
            // 结束信号，DBI 会当文件传完收尾卡在安装界面。
            session.cancel()
        }
    }
}

/// socket 集合与取消序列。取消时从另一线程执行：
/// 1. 传输已开始先在控制连接发 ABOR（RFC 959 中止传输），
///    给 DBI 300ms 处理；
/// 2. 数据、控制 socket 依次 SO_LINGER=0 + shutdown + close，
///    发出 TCP RST 强制重置连接。
/// 普通 shutdown/close 发的是 FIN（正常结束），DBI 虚拟安装
/// 把数据通道 EOF 当文件传完，拿截断的包收尾卡在安装界面
/// （真机实测传 3% 取消卡住）。RST 才是异常断开，DBI 收到
/// 后退出安装等待。本地实测 linger=0+shutdown+close 对端
/// recv 得 ECONNRESET 且阻塞 send 立即 EPIPE 唤醒。
private final class SocketRegistry: @unchecked Sendable {
    enum Role { case control, data }

    private let lock = NSLock()
    private var fds: [Int32: Role] = [:]
    private var cancelled = false
    private var transferStarted = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    func register(_ fd: Int32, role: Role) {
        let shouldAbort = lock.withLock { () -> Bool in
            fds[fd] = role
            return cancelled
        }
        if shouldAbort { Self.abortSocket(fd) }
    }

    func markTransferStarted() {
        lock.withLock { transferStarted = true }
    }

    /// 会话线程收尾关闭；取消序列已关掉的 fd 这里不再重复关，
    /// 防 fd 号被复用后误关别人的 socket。
    func unregisterAndClose(_ fd: Int32) {
        let stillRegistered = lock.withLock { fds.removeValue(forKey: fd) != nil }
        if stillRegistered { close(fd) }
    }

    func cancelAll(onLog: @Sendable (String) -> Void) {
        let snapshot: (fds: [Int32: Role], transferStarted: Bool)? =
            lock.withLock {
                guard !cancelled else { return nil }
                cancelled = true
                return (fds, transferStarted)
            }
        guard let snapshot else { return }
        let controlFD = snapshot.fds.first(where: { $0.value == .control })?.key
        let dataFD = snapshot.fds.first(where: { $0.value == .data })?.key

        if snapshot.transferStarted, let controlFD {
            onLog(tr("正在通知 Switch 中止传输（ABOR）…"))
            if Self.sendAbortCommand(controlFD) {
                onLog(tr("已发送 ABOR，等待 Switch 端 DBI 中止安装…"))
                // 给 DBI 一点时间处理 ABOR 再强制断开。
                Thread.sleep(forTimeInterval: 0.3)
            } else {
                onLog(tr("ABOR 发送失败，直接强制断开连接通知 Switch。"))
            }
        }
        // 先断数据通道再断控制连接，顺序不能反：DBI 先感知
        // 数据异常断开退出安装，控制连接随后重置。
        if let dataFD {
            onLog(tr("正在强制重置数据连接，通知 Switch 端 DBI 退出安装…"))
            lock.withLock { _ = fds.removeValue(forKey: dataFD) }
            Self.abortSocket(dataFD)
        }
        if let controlFD {
            lock.withLock { _ = fds.removeValue(forKey: controlFD) }
            Self.abortSocket(controlFD)
        }
        onLog(tr("FTP 连接已强制断开，已通知 Switch 端 DBI 退出安装。"))
    }

    /// SO_LINGER=0 后 shutdown+close 发 RST 而非 FIN，
    /// 同时唤醒阻塞的 send/recv。
    private static func abortSocket(_ fd: Int32) {
        var lingerValue = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER,
                   &lingerValue, socklen_t(MemoryLayout<linger>.size))
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    /// 控制连接发 ABOR：先 poll 可写（0.5 秒），发送超时压到
    /// 1 秒，绝不在取消路径上无限阻塞。
    private static func sendAbortCommand(_ fd: Int32) -> Bool {
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, 500) > 0, pfd.revents & Int16(POLLOUT) != 0
        else { return false }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO,
                   &timeout, socklen_t(MemoryLayout<timeval>.size))
        let bytes = Array("ABOR\r\n".utf8)
        var offset = 0
        while offset < bytes.count {
            let sent = bytes.withUnsafeBufferPointer { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return send(fd, base.advanced(by: offset),
                            bytes.count - offset, 0)
            }
            if sent > 0 { offset += sent }
            else if errno == EINTR { continue }
            else { return false }
        }
        return true
    }
}

private final class FTPUploadSession: @unchecked Sendable {
    private let file: URL
    private let connection: FTPConnectionInfo
    private let onProgress: @Sendable (UInt64) -> Void
    private let onLog: @Sendable (String) -> Void
    private let registry = SocketRegistry()
    private var controlFD: Int32 = -1
    private var controlBuffer = Data()

    init(file: URL, connection: FTPConnectionInfo,
         onProgress: @escaping @Sendable (UInt64) -> Void,
         onLog: @escaping @Sendable (String) -> Void) {
        self.file = file
        self.connection = connection
        self.onProgress = onProgress
        self.onLog = onLog
    }

    func cancel() { registry.cancelAll(onLog: onLog) }

    func run() throws {
        let fileSize = (try? FileManager.default
            .attributesOfItem(atPath: file.path)[.size] as? UInt64) ?? 0
        guard fileSize > 0 else {
            throw FTPUploadError.invalidFile(tr("读不到本地文件，确认文件还在且可读"))
        }
        onLog(trf("正在上传 {0} 到 {1}…", file.lastPathComponent, connection.displayString))
        onLog(trf("文件大小 {0} 字节，原生 FTP 实际发送计数。", fileSize))

        controlFD = try connectSocket(host: connection.host,
                                      port: connection.port, timeout: 10,
                                      role: .control)
        defer {
            registry.unregisterAndClose(controlFD)
            controlFD = -1
        }
        setTimeouts(controlFD, recv: 30, send: 30)

        try expectReply(codes: [220], stage: tr("连接"))
        try sendCommand("USER \(DBIFTPConstants.username)")
        let userReply = try readReply(stage: tr("登录"))
        if userReply.code == 331 {
            try sendCommand("PASS \(DBIFTPConstants.password)")
            try expectReply(codes: [230, 202], stage: tr("登录"))
        } else if userReply.code != 230 {
            throw replyError(userReply, stage: tr("登录"))
        }
        try sendCommand("TYPE I")
        try expectReply(codes: [200], stage: tr("设置二进制模式"))

        try sendCommand("PASV")
        let pasvReply = try readReply(stage: tr("打开数据通道"))
        guard pasvReply.code == 227,
              let passive = FTPReplyParser.parsePassiveAddress(pasvReply.text) else {
            throw replyError(pasvReply, stage: tr("打开数据通道"))
        }
        // DBI 回的地址若是 0.0.0.0 就用控制连接的地址。
        let dataHost = passive.host == "0.0.0.0" ? connection.host : passive.host
        let dataFD = try connectSocket(host: dataHost, port: passive.port,
                                       timeout: 10, role: .data)
        defer { registry.unregisterAndClose(dataFD) }
        // 发送缓冲压小：已计数贴近对端实收。发送超时 120 秒
        // 防误杀 DBI 写 NAND 的长时间停顿，超时判停滞。
        var sendBuffer: Int32 = 256 * 1024
        setsockopt(dataFD, SOL_SOCKET, SO_SNDBUF,
                   &sendBuffer, socklen_t(MemoryLayout<Int32>.size))
        setTimeouts(dataFD, recv: 30, send: 120)

        try sendCommand("STOR \(file.lastPathComponent)")
        try expectReply(codes: [150, 125], stage: tr("开始上传"))
        registry.markTransferStarted()

        try sendFile(dataFD: dataFD, fileSize: fileSize)
        shutdown(dataFD, SHUT_WR)

        // DBI 收到完整文件后才回 226，安装可能要等一会；
        // 给足时间，取消靠关 socket 立即唤醒。
        setTimeouts(controlFD, recv: 900, send: 30)
        let finalReply = try readReply(stage: tr("等待 Switch 确认"))
        guard [226, 250].contains(finalReply.code) else {
            throw replyError(finalReply, stage: tr("等待 Switch 确认"))
        }
        onProgress(fileSize)
        onLog(trf("{0} 上传完成，以 Switch 显示为准。", file.lastPathComponent))
        try? sendCommand("QUIT")
    }

    // MARK: - 文件发送

    private func sendFile(dataFD: Int32, fileSize: UInt64) throws {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            throw FTPUploadError.invalidFile(tr("读不到本地文件，确认文件还在且可读"))
        }
        defer { try? handle.close() }

        let startedAt = Date()
        var sent: UInt64 = 0
        var lastProgressAt = Date.distantPast
        var lastSampleLogAt = startedAt
        onProgress(0)

        while sent < fileSize {
            if registry.isCancelled { throw CancellationError() }
            let chunk = handle.readData(ofLength: 256 * 1024)
            if chunk.isEmpty { break }
            try sendAll(dataFD, data: chunk)
            sent += UInt64(chunk.count)

            let now = Date()
            if now.timeIntervalSince(lastProgressAt) >= 0.25 || sent >= fileSize {
                lastProgressAt = now
                onProgress(min(sent, fileSize))
            }
            // 原始样本日志：字节与用时同源记录，速度再有争议
            // 直接看样本定位，不靠猜。
            if now.timeIntervalSince(lastSampleLogAt) >= 5 {
                lastSampleLogAt = now
                let elapsed = now.timeIntervalSince(startedAt)
                let average = elapsed > 0 ? Double(sent) / elapsed / 1_000_000 : 0
                let percent = fileSize > 0
                    ? Double(sent) * 100 / Double(fileSize) : 0
                onLog(String(
                    format: tr("样本：已用时 %.0f 秒，已发送 %.1f MB（%.1f%%），平均 %.1f MB/s"),
                    elapsed, Double(sent) / 1_000_000, percent, average))
            }
        }
        guard sent >= fileSize else {
            throw FTPUploadError.transferFailed(
                trf("本地文件只读到 {0}/{1} 字节，文件可能已被移动或删除", sent, fileSize))
        }
    }

    // MARK: - 控制连接

    private func sendCommand(_ command: String) throws {
        try sendAll(controlFD, data: Data((command + "\r\n").utf8))
    }

    private func expectReply(codes: [Int], stage: String) throws {
        let reply = try readReply(stage: stage)
        guard codes.contains(reply.code) else {
            throw replyError(reply, stage: stage)
        }
    }

    private func replyError(_ reply: FTPReplyParser.Reply,
                            stage: String) -> FTPUploadError {
        let hint: String
        switch reply.code {
        case 421: hint = tr("Switch 关闭了连接，确认 DBI 已启动 FTP 服务后重试")
        case 425, 426: hint = tr("数据通道断开，确认 Wi-Fi 稳定后重试")
        case 450, 550: hint = tr("Switch 拒绝了文件，确认 DBI 处于 FTP 安装界面且空间足够")
        case 530: hint = tr("FTP 登录被拒绝，确认 DBI 的 FTP 服务已启动")
        default: hint = tr("确认 DBI 处于 FTP 安装界面后重试")
        }
        return .transferFailed(trf("{0}失败（FTP 代码 {1}）：{2}", stage, reply.code, hint))
    }

    /// 读一条完整应答（处理多行 `220-` … `220 `）。
    private func readReply(stage: String) throws -> FTPReplyParser.Reply {
        var lines: [String] = []
        while true {
            let line = try readLine(stage: stage)
            lines.append(line)
            if let parsed = FTPReplyParser.parseLine(line) {
                if parsed.isFinal {
                    return FTPReplyParser.Reply(
                        code: parsed.code, text: lines.joined(separator: "\n"))
                }
            } else if lines.count == 1 {
                // 无代码的杂行跳过，继续等正式应答。
                lines.removeAll()
            }
        }
    }

    private func readLine(stage: String) throws -> String {
        while true {
            if let newline = controlBuffer.firstIndex(of: 0x0A) {
                let lineData = controlBuffer[..<newline]
                controlBuffer.removeSubrange(...newline)
                var line = String(decoding: lineData, as: UTF8.self)
                if line.hasSuffix("\r") { line.removeLast() }
                return line
            }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let received = recv(controlFD, &buffer, buffer.count, 0)
            if received > 0 {
                controlBuffer.append(contentsOf: buffer[..<received])
            } else if registry.isCancelled {
                throw CancellationError()
            } else {
                throw FTPUploadError.transferFailed(
                    trf("{0}时连接断开或超时，确认 Switch 未休眠、DBI 仍在 FTP 界面后重试", stage))
            }
        }
    }

    // MARK: - socket 基础

    private func sendAll(_ fd: Int32, data: Data) throws {
        var offset = 0
        while offset < data.count {
            let result = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return send(fd, base.advanced(by: offset),
                            data.count - offset, 0)
            }
            if result > 0 {
                offset += result
            } else if registry.isCancelled {
                throw CancellationError()
            } else if errno == EINTR {
                continue
            } else {
                throw FTPUploadError.transferFailed(
                    trf("发送数据失败，连接可能已断开或长时间停滞（错误 {0}）", errno))
            }
        }
    }

    private func setTimeouts(_ fd: Int32, recv recvSeconds: Int, send sendSeconds: Int) {
        var recvTimeout = timeval(tv_sec: recvSeconds, tv_usec: 0)
        var sendTimeout = timeval(tv_sec: sendSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO,
                   &recvTimeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO,
                   &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
    }

    /// 带超时连接：非阻塞 connect + poll，10 秒连不上就失败，
    /// 不无限挂。连上恢复阻塞模式并注册到取消集合。
    private func connectSocket(host: String, port: UInt16,
                               timeout: TimeInterval,
                               role: SocketRegistry.Role) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0,
              let first = result else {
            throw FTPUploadError.connectionFailed(
                trf("解析不了 Switch 地址 {0}，检查 IP 是否填对", host))
        }
        defer { freeaddrinfo(result) }

        var lastError: Int32 = 0
        var node: UnsafeMutablePointer<addrinfo>? = first
        while let current = node {
            let fd = socket(current.pointee.ai_family,
                            current.pointee.ai_socktype,
                            current.pointee.ai_protocol)
            if fd >= 0 {
                var noSigpipe: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE,
                           &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
                if connectWithTimeout(fd, address: current.pointee.ai_addr,
                                      length: current.pointee.ai_addrlen,
                                      timeout: timeout) {
                    registry.register(fd, role: role)
                    if registry.isCancelled {
                        registry.unregisterAndClose(fd)
                        throw CancellationError()
                    }
                    return fd
                }
                lastError = errno
                close(fd)
            }
            node = current.pointee.ai_next
        }
        if registry.isCancelled { throw CancellationError() }
        throw FTPUploadError.connectionFailed(
            trf("连不上 {0}:{1}（错误 {2}），确认 DBI 已启动 FTP 服务、", host, port, lastError)
            + tr("与 Mac 在同一 Wi-Fi，且本地网络权限已允许"))
    }

    private func connectWithTimeout(_ fd: Int32,
                                    address: UnsafeMutablePointer<sockaddr>,
                                    length: socklen_t,
                                    timeout: TimeInterval) -> Bool {
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        defer { _ = fcntl(fd, F_SETFL, flags) }

        if connect(fd, address, length) == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if registry.isCancelled { return false }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return false }
            let ready = poll(&pfd, 1, Int32(min(remaining, 0.5) * 1000))
            if ready > 0 {
                var error: Int32 = 0
                var errorLength = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &errorLength)
                if error != 0 { errno = error }
                return error == 0
            }
            if ready < 0 && errno != EINTR { return false }
        }
    }
}
