import Foundation
import Localization

/// Protocol state machine that dispatches incoming commands to handlers.
/// Reads headers from the Switch in a loop and delegates to the appropriate handler.
public final class DBISession: @unchecked Sendable {
    private let handlers: [DBICommand: any DBICommandHandler]
    public weak var delegate: (any DBISessionDelegate)?
    /// 用户取消标志：下一条命令不喂数据，改回零长度应答，
    /// DBI 拿到短读报错退出安装——协议层通知，比 USB reset
    /// 可靠（macOS reset 后系统自动恢复配置，DBI 感知不到
    /// 断开、继续等数据，真机反复实测卡住）。
    private let abortLock = NSLock()
    private var abortRequested = false

    public func requestAbort() {
        abortLock.withLock { abortRequested = true }
    }

    /// 新一轮安装开始前清掉上一轮的中止标志。
    public func clearAbort() {
        abortLock.withLock { abortRequested = false }
    }

    private var isAbortRequested: Bool {
        abortLock.withLock { abortRequested }
    }

    public init(handlers: [any DBICommandHandler]? = nil) {
        let handlerList = handlers ?? [
            ListCommandHandler(),
            FileRangeCommandHandler(),
            ExitCommandHandler(),
        ]
        self.handlers = Dictionary(
            uniqueKeysWithValues: handlerList.map { ($0.commandID, $0) }
        )
    }

    /// Run the protocol loop until EXIT or error.
    /// inactivityLimit 非空时，等待下一条命令超过时限判失败
    /// （重连后用：Switch 应很快恢复请求，无限等只会卡死界面）；
    /// 首次会话传 nil，用户在 DBI 里选游戏多久都等。
    public func run(
        transport: any TransportProtocol,
        fileServer: any FileServing,
        inactivityLimit: Duration? = nil
    ) async throws {
        delegate?.sessionDidLog(tr("DBI 会话已开始"), level: .info)

        // fileRange 一秒几十条，逐条记日志刷屏还拖慢界面：
        // 连续同命令只记第一条，换命令/结束时合并报总数。
        var repeatedCommand: DBICommand?
        var repeatedCount = 0
        func flushRepeatedLog() {
            if let repeatedCommand, repeatedCount > 1 {
                delegate?.sessionDidLog(
                    trf("收到命令 {0} 共 {1} 次（已合并）", repeatedCommand, repeatedCount),
                    level: .debug)
            }
            repeatedCommand = nil
            repeatedCount = 0
        }

        while true {
            let headerData: Data
            do {
                headerData = try await awaitNextHeader(
                    from: transport, inactivityLimit: inactivityLimit)
            } catch {
                flushRepeatedLog()
                throw error
            }
            let header = try DBIHeader(from: headerData)

            if header.commandID == repeatedCommand {
                repeatedCount += 1
            } else {
                flushRepeatedLog()
                repeatedCommand = header.commandID
                repeatedCount = 1
                delegate?.sessionDidLog(trf("收到命令 {0}（{1}）", header.commandID, header.commandType), level: .debug)
            }

            if isAbortRequested, header.commandID != .exit {
                flushRepeatedLog()
                do {
                    try await sendAbortResponse(
                        for: header, transport: transport)
                } catch {
                    throw CancellationError()
                }
                delegate?.sessionDidLog(
                    tr("已按协议回零长度应答通知 Switch 中止安装。"),
                    level: .warning)
                throw DBIError.abortedByUser
            }

            guard let handler = handlers[header.commandID] else {
                throw DBIError.unknownCommand(header.commandID.rawValue)
            }

            let result: DBICommandResult
            do {
                result = try await handler.handle(
                    header: header,
                    transport: transport,
                    fileServer: fileServer,
                    delegate: delegate
                )
            } catch {
                flushRepeatedLog()
                throw error
            }

            if result == .exit {
                flushRepeatedLog()
                delegate?.sessionDidReceiveExit()
                delegate?.sessionDidLog(tr("DBI 会话已结束"), level: .info)
                break
            }
        }
    }

    // MARK: - Private

    /// 取消应答：走完握手但数据长度为零。DBI 请求文件块
    /// 拿到 0 字节短读，安装报错退出，不再等数据卡住。
    /// 当前块已在发送中时先发完（最多约 1MB），下一条
    /// 请求才触发这里，所以不会截断半块让 DBI 死等。
    private func sendAbortResponse(
        for header: DBIHeader,
        transport: any TransportProtocol
    ) async throws {
        if header.commandID == .fileRange {
            let ack = DBIHeader(
                commandType: .ack, commandID: .fileRange,
                dataSize: header.dataSize)
            try await transport.write(ack.encoded())
            // 吞掉请求载荷，保持协议流对齐；dataSize 不在合法
            // 区间就别按它读（中止收尾，错位也无所谓），
            // 免得天文数字逼传输层分配巨型缓冲。
            if (DBIConstants.minFileRangePayloadSize...DBIConstants.maxFileRangePayloadSize).contains(Int(header.dataSize)) {
                _ = try? await transport.read(maxLength: Int(header.dataSize))
            }
        }
        let response = DBIHeader(
            commandType: .response,
            commandID: header.commandID,
            dataSize: 0)
        try await transport.write(response.encoded())
        // Switch 的 ACK 尽力读，读不到也不挡中止收尾
        _ = try? await transport.read(maxLength: DBIConstants.headerSize)
    }

    /// The Switch drives the conversation, so silence between commands is normal
    /// (user browsing DBI's file list, NSZ decompression, NAND writes).
    /// Only this idle wait tolerates timeouts; timeouts inside a handler still fail.
    private func awaitNextHeader(
        from transport: any TransportProtocol,
        inactivityLimit: Duration?
    ) async throws -> Data {
        var hasLoggedWaiting = false
        let clock = ContinuousClock()
        let startedAt = clock.now

        while true {
            try Task.checkCancellation()
            do {
                return try await transport.read(maxLength: DBIConstants.headerSize)
            } catch let error as any TransportError where error.isTimeout {
                if let inactivityLimit,
                   startedAt.duration(to: clock.now) >= inactivityLimit {
                    delegate?.sessionDidLog(
                        tr("重连后 Switch 长时间无响应，判定安装失败。"),
                        level: .error)
                    throw DBIError.inactivityTimeout
                }
                if !hasLoggedWaiting {
                    delegate?.sessionDidLog(tr("等待 Switch…"), level: .info)
                    hasLoggedWaiting = true
                }
            }
        }
    }
}
