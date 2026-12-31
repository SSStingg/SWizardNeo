import Foundation
import Localization
#if canImport(Darwin)
import Darwin
#endif

/// 原生 FTP 上传：自己走 PASV/EPSV + STOR，逐块发送并按 send()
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

    /// 解析 EPSV 的 229 应答：`229 Entering Extended Passive
    /// Mode (|||6446|)`。分隔符是括号内第一个字符，字段依次
    /// 为协议/地址（EPSV 应答里为空）/端口。格式不对返回 nil。
    static func parseExtendedPassivePort(_ text: String) -> UInt16? {
        guard let range = text.range(of: #"\(([!-~])\1\1([0-9]+)\1\)"#,
                                     options: .regularExpression),
              let port = UInt16(text[range].dropFirst(4).dropLast(2)),
              port > 0 else { return nil }
        return port
    }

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
/// internal 而非 private：double-close 回归测试直接验
/// fd 所有权模型。
final class SocketRegistry: @unchecked Sendable {
    enum Role { case control, data }

    private let lock = NSLock()
    private var fds: [Int32: Role] = [:]
    private var cancelled = false
    private var completed = false
    private var transferStarted = false
    /// 传输已开始后异常收尾：关闭时走 RST 不走 FIN（见
    /// markAbnormalTeardown）。
    private var abnormalTeardown = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    /// 最终确认与取消在同一把锁下裁决，只有一方能提交。
    func completeTransfer() throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            completed = true
        }
    }

    /// fd 所有权模型：谁在锁内把 fd 从登记表摘走，谁负责
    /// 关闭；摘不到说明别人已关，绝不再关。旧版取消序列
    /// 在 ABOR 等待后才摘表，会话线程 defer 先摘表关闭、
    /// 取消序列随后对同一 fd 号 abortSocket 二次关闭，
    /// fd 号若已被复用就误关别人的 socket；register 时
    /// 已取消的路径 abort 后 fd 还留在表里，defer 再关
    /// 一次，同样 double-close。
    func register(_ fd: Int32, role: Role) {
        let shouldAbort = lock.withLock { () -> Bool in
            if cancelled { return true }
            fds[fd] = role
            return false
        }
        // 已取消：不入表，本函数独占关闭，不留 double-close。
        if shouldAbort { Self.abortSocket(fd) }
    }

    func markTransferStarted() {
        lock.withLock { transferStarted = true }
    }

    /// STOR 最后一次写入与开始标记不可分割；等待可写时不持锁。
    func sendStore(_ fd: Int32, data: Data) throws {
        var offset = 0
        var deadline = DispatchTime.now() + .seconds(30)
        while offset < data.count {
            let failure: Int32 = try lock.withLock {
                guard !cancelled else { throw CancellationError() }
                let sent = data.withUnsafeBytes { raw -> Int in
                    send(fd, raw.baseAddress!.advanced(by: offset),
                         data.count - offset, MSG_DONTWAIT)
                }
                guard sent > 0 else { return sent == 0 ? EPIPE : errno }
                offset += sent
                if offset == data.count { transferStarted = true }
                return 0
            }
            if failure == 0 {
                deadline = DispatchTime.now() + .seconds(30)
                continue
            }
            if failure == EINTR { continue }
            if failure == EAGAIN || failure == EWOULDBLOCK {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&pfd, 1, 100)
                if ready < 0 && errno == EINTR { continue }
                if ready >= 0 && DispatchTime.now() < deadline { continue }
            }
            if isCancelled { throw CancellationError() }
            throw FTPUploadError.transferFailed(
                trf("发送数据失败，连接可能已断开或长时间停滞（错误 {0}）", failure))
        }
    }

    /// STOR 已开始后会话异常结束（发送失败/等 226 超时/
    /// 非 226 应答等非取消错误）：收尾关闭改走 RST。
    /// 普通 close 发 FIN，DBI 把数据通道 EOF 当文件传完，
    /// 截断包收尾卡安装界面——取消路径已用 RST，异常
    /// 路径同理。取消已 RST 的 fd 不在表里，不重复关。
    func markAbnormalTeardown() {
        lock.withLock { abnormalTeardown = true }
    }

    /// 会话线程收尾关闭；取消序列已摘走的 fd 这里摘不到，
    /// 不再重复关，防 fd 号被复用后误关别人的 socket。
    func unregisterAndClose(_ fd: Int32) {
        let claim: (registered: Bool, abort: Bool) = lock.withLock {
            (fds.removeValue(forKey: fd) != nil, abnormalTeardown)
        }
        guard claim.registered else { return }
        if claim.abort {
            Self.abortSocket(fd)
        } else {
            close(fd)
        }
    }

    func cancelAll(group: DispatchGroup? = nil,
                   onLog: @escaping @Sendable (String) -> Void) {
        // 快照同时摘表取得所有权：ABOR 等待期间会话线程
        // defer 摘不到这些 fd、不会先关，取消序列是唯一
        // 关闭者，杜绝 double-close。
        let snapshot: (fds: [Int32: Role], transferStarted: Bool)? =
            lock.withLock {
                guard !cancelled, !completed else { return nil }
                group?.enter()
                cancelled = true
                let claimed = fds
                fds = [:]
                return (claimed, transferStarted)
            }
        guard let snapshot else { return }
        let controlFD = snapshot.fds.first(where: { $0.value == .control })?.key
        let dataFD = snapshot.fds.first(where: { $0.value == .data })?.key

        if let group {
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                Self.finishCancellation(controlFD: controlFD, dataFD: dataFD,
                                        transferStarted: snapshot.transferStarted,
                                        onLog: onLog)
            }
        } else {
            Self.finishCancellation(controlFD: controlFD, dataFD: dataFD,
                                    transferStarted: snapshot.transferStarted, onLog: onLog)
        }
    }

    private static func finishCancellation(controlFD: Int32?, dataFD: Int32?,
                                           transferStarted: Bool,
                                           onLog: @Sendable (String) -> Void) {
        if transferStarted, let controlFD {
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
            Self.abortSocket(dataFD)
        }
        if let controlFD {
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
        // 不先 shutdown：shutdown 会先发 FIN，对端可能先读到
        // EOF 而非 RST（全量并行测试下偶发）。linger=0 直接
        // close 即发 RST 并唤醒阻塞 send/recv。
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
    private let cancellationGroup = DispatchGroup()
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

    func cancel() { registry.cancelAll(group: cancellationGroup, onLog: onLog) }

    func run() throws {
        defer {
            if registry.isCancelled { cancellationGroup.wait() }
        }
        let fileSize = (try? FileManager.default
            .attributesOfItem(atPath: file.resolvingSymlinksInPath().path)[.size] as? UInt64) ?? 0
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

        let dataFD = try openPassiveDataConnection()
        defer { registry.unregisterAndClose(dataFD) }
        // 发送缓冲压小：已计数贴近对端实收。发送超时 120 秒
        // 防误杀 DBI 写 NAND 的长时间停顿，超时判停滞。
        var sendBuffer: Int32 = 256 * 1024
        setsockopt(dataFD, SOL_SOCKET, SO_SNDBUF,
                   &sendBuffer, socklen_t(MemoryLayout<Int32>.size))
        setTimeouts(dataFD, recv: 30, send: 120)

        do {
            // STOR 完整写入与传输开始标记在注册表锁内原子完成。
            // 任何异常收尾都走 RST（见 catch）。
            let store = Data("STOR \(file.lastPathComponent)\r\n".utf8)
            try registry.sendStore(controlFD, data: store)
            try expectReply(codes: [150, 125], stage: tr("开始上传"))

            try sendFile(dataFD: dataFD, fileSize: fileSize)
            // 取消序列已摘走并 RST 数据 fd 时不再 shutdown，
            // 防对已复用的 fd 号误操作。
            if !registry.isCancelled {
                shutdown(dataFD, SHUT_WR)
            }

            // DBI 收到完整文件后才回 226，安装可能要等一会；
            // 给足时间，取消靠关 socket 立即唤醒。
            setTimeouts(controlFD, recv: 900, send: 30)
            let finalReply = try readReply(stage: tr("等待 Switch 确认"))
            guard [226, 250].contains(finalReply.code) else {
                throw replyError(finalReply, stage: tr("等待 Switch 确认"))
            }
            try registry.completeTransfer()
        } catch {
            // 传输开始后任何异常（发送失败、等 226 超时/断开、
            // 非 226 应答、取消）收尾都走 RST：defer 关闭时
            // unregisterAndClose 据此 abortSocket，DBI 收到
            // 异常断开退出安装，不把截断包当传完收尾。
            // 取消路径 fd 已被取消序列摘走 RST，这里不重复关。
            registry.markAbnormalTeardown()
            throw error
        }
        onProgress(fileSize)
        onLog(trf("{0} 上传完成，以 Switch 显示为准。", file.lastPathComponent))
        try? sendCommand("QUIT")
    }

    /// 打开被动数据通道并连上，返回已注册的数据 fd。
    /// 控制连接是 IPv6 时先走 EPSV（RFC 2428）：PASV 的
    /// 227 应答只能带 IPv4 地址，纯 IPv6 网络下数据通道
    /// 连不上。EPSV 被拒（旧 DBI 不认）、应答看不懂，或
    /// 回了 229 但数据连接连不上（服务端只在 IPv4 上听
    /// 数据端口之类）时，回落 PASV 一次——双栈时 227 的
    /// IPv4 地址仍可达。EPSV 回 421 是服务端在关控制
    /// 连接，直接抛，不盲发 PASV。IPv4 控制连接保持原
    /// PASV 路径不变，绝不发 EPSV。
    private func openPassiveDataConnection() throws -> Int32 {
        if controlConnectionIsIPv6() {
            // 发送/读应答出错（断开、取消）直接抛，不回落：
            // 连接已死时再发 PASV 只会多等一个超时。
            try sendCommand("EPSV")
            let reply = try readReply(stage: tr("打开数据通道"))
            if reply.code == 421 {
                // 421 = 服务端关闭控制连接，再发 PASV 无意义，
                // 只会把真因（连接已关）掩盖成二次失败。
                throw replyError(reply, stage: tr("打开数据通道"))
            }
            if reply.code == 229,
               let port = FTPUploadClient.parseExtendedPassivePort(reply.text) {
                // EPSV 应答不带地址：数据通道连控制连接同一主机。
                do {
                    return try connectSocket(host: connection.host, port: port,
                                             timeout: 10, role: .data)
                } catch {
                    // 取消必须原样抛，绝不回落 PASV 继续传；
                    // 只有数据连接本身连不上才回落一次。
                    if registry.isCancelled || error is CancellationError {
                        throw error
                    }
                    guard error is FTPUploadError else { throw error }
                }
            }
            // EPSV 被拒/应答看不懂/229 数据连不上，回落 PASV。
        }
        try sendCommand("PASV")
        let pasvReply = try readReply(stage: tr("打开数据通道"))
        guard pasvReply.code == 227,
              let passive = FTPReplyParser.parsePassiveAddress(pasvReply.text) else {
            throw replyError(pasvReply, stage: tr("打开数据通道"))
        }
        // DBI 回的地址若是 0.0.0.0 或与控制连接对端 IP 不一致，回退控制连接地址（防 PASV bounce）。
        let peerIP = controlPeerIPv4()
        let dataHost = (passive.host == "0.0.0.0" || (peerIP != nil && passive.host != peerIP))
            ? connection.host : passive.host
        return try connectSocket(host: dataHost, port: passive.port,
                                 timeout: 10, role: .data)
    }

    private func controlPeerIPv4() -> String? {
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getpeername(controlFD, $0, &length)
            }
        }
        guard result == 0, address.ss_family == sa_family_t(AF_INET) else { return nil }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                var addr = sin.pointee.sin_addr
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                    return nil
                }
                return String(cString: buf)
            }
        }
    }

    private func controlConnectionIsIPv6() -> Bool {
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(controlFD, $0, &length)
            }
        }
        if result == 0 {
            return address.ss_family == sa_family_t(AF_INET6)
        }
        return connection.host.contains(":")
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
            // 末块只读剩余字节：文件上传中变大时，整块读会
            // 把超出 fileSize 的字节也发过去，DBI 收到的
            // 文件与进度总量对不上（截断/变长都算坏包）。
            let wanted = min(UInt64(256 * 1024), fileSize - sent)
            let chunk = try handle.read(upToCount: Int(wanted)) ?? Data()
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
        // 探读 1 字节：还能读到说明文件在上传中变大了，
        // 已发的是旧大小的截断版，不能当完整文件收尾；
        // 抛错走异常 RST 收尾，DBI 丢弃截断包。
        if let extra = try handle.read(upToCount: 1), !extra.isEmpty {
            throw FTPUploadError.transferFailed(
                tr("本地文件在上传中变大了，已中止传输，请确认文件写完后重试"))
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
            if registry.isCancelled { throw CancellationError() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let received = recv(controlFD, &buffer, buffer.count, 0)
            if received > 0 {
                let incoming = buffer[..<received]
                let incompleteLength: Int
                if let nl = incoming.firstIndex(of: 0x0A) {
                    incompleteLength = controlBuffer.count + incoming.distance(from: incoming.startIndex, to: nl)
                } else {
                    incompleteLength = controlBuffer.count + received
                }
                if incompleteLength > 65_536 {
                    throw FTPUploadError.transferFailed(
                        trf("{0}时响应行过长，已断开连接", stage))
                }
                controlBuffer.append(contentsOf: incoming)
            } else if registry.isCancelled {
                throw CancellationError()
            } else if received < 0 && errno == EINTR {
                continue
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
            // 部分发送成功后也要查取消：取消已 close(fd) 时
            // fd 号可能被复用，再 send 会写进无关 socket。
            if registry.isCancelled { throw CancellationError() }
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
        final class Resolution: @unchecked Sendable {
            let done = DispatchSemaphore(value: 0)
            var first: UnsafeMutablePointer<addrinfo>?
            deinit { if let first = first { freeaddrinfo(first) } }
        }

        if registry.isCancelled { throw CancellationError() }
        let deadline = DispatchTime.now() + timeout
        let resolution = Resolution()
        DispatchQueue.global(qos: .utility).async {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            if getaddrinfo(host, String(port), &hints, &result) == 0 {
                resolution.first = result
            }
            resolution.done.signal()
        }
        while resolution.done.wait(timeout: min(deadline, .now() + .milliseconds(50))) == .timedOut {
            if registry.isCancelled { throw CancellationError() }
            if DispatchTime.now() >= deadline { break }
        }
        if registry.isCancelled { throw CancellationError() }
        defer { withExtendedLifetime(resolution) {} }
        guard DispatchTime.now() < deadline, let first = resolution.first else {
            throw FTPUploadError.connectionFailed(
                trf("解析不了 Switch 地址 {0}，检查 IP 是否填对", host))
        }

        var lastError: Int32 = 0
        var node: UnsafeMutablePointer<addrinfo>? = first
        while let current = node {
            if registry.isCancelled { throw CancellationError() }
            let now = DispatchTime.now()
            guard now < deadline else {
                lastError = ETIMEDOUT
                break
            }
            let remaining = TimeInterval(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
            let fd = socket(current.pointee.ai_family,
                            current.pointee.ai_socktype,
                            current.pointee.ai_protocol)
            if fd >= 0 {
                var noSigpipe: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE,
                           &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
                if connectWithTimeout(fd, address: current.pointee.ai_addr,
                                      length: current.pointee.ai_addrlen,
                                      timeout: remaining) {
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
