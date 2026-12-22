import Foundation
@testable import DBIProtocol
@testable import USBTransport

/// Plays the Switch's side of a DBI conversation over a fake USB link.
/// Only the USB boundary is faked; the real DBISession and FileServer run against it.
///
/// 读写交错门控（08-2）：与 DBIProtocolTests 的
/// MockTransport 同一协议状态机——Switch 只在收到 Mac 的
/// ACK/RESPONSE 后才发下一段数据。该先写的时候先读、写错
/// 头/字节数，直接抛 protocolViolation，先读后写的回归
/// （真机双方互等）在这里就会让会话失败。
///
/// 空闲读阻塞模型（08-6）：idleUntilReleased 的 read 真正
/// 挂起、不响应 Swift Task 协作取消（真机 USB 读就是如
/// 此），只能被 releaseIdle()（Switch 发来下一段）或
/// forceDisconnect()（强制断开，读以 disconnected 解除）
/// 唤醒。forceDisconnect 若只是计数不解除阻塞读，取消测
/// 试会真的卡住超时，不再假通过。
final class ScriptedSwitchTransport: TransportProtocol, @unchecked Sendable {
    enum Step {
        case data(Data)
        /// Switch sits idle (user browsing / Switch busy) until `releaseIdle()` is called.
        case idleUntilReleased
        case fail(USBError)
    }

    private enum Phase: Equatable {
        case awaitingCommand
        case awaitingHeaderWrite(DBICommandType, DBICommand)
        case awaitingListAck
        case awaitingFileRangePayload
        case awaitingFileRangeAck(responseSize: Int)
        case awaitingDataWrite(remaining: Int)
        case awaitingOptionalEmptyDataWrite
        case finished
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var idleReleased = false
    private var connectFailuresRemaining: Int
    private var writes: [Data] = []
    private var forceDisconnects = 0
    private var phase: Phase = .awaitingCommand
    private var pendingListDataSize = 0
    private var violations: [String] = []
    /// 强制断开后设备已消失：后续读写一律 disconnected，
    /// 直到下一次 connect()（重连/重试重新枚举）。
    private var forceDisconnected = false
    /// 当前挂起的空闲读（同一时刻至多一个读者）。
    private var blockedRead: CheckedContinuation<Data, any Error>?
    private var blockedReadsReleasedByForce = 0
    private var connectCalls = 0

    var forceDisconnectCount: Int { lock.withLock { forceDisconnects } }
    var connectCount: Int { lock.withLock { connectCalls } }
    var protocolViolations: [String] { lock.withLock { violations } }
    /// 是否正有一条空闲读挂起等 Switch/强制断开。
    var hasBlockedRead: Bool { lock.withLock { blockedRead != nil } }
    /// 被 forceDisconnect 解除的挂起读次数。
    var blockedReadReleasedByForceCount: Int {
        lock.withLock { blockedReadsReleasedByForce }
    }

    init(steps: [Step], failingConnects: Int = 0) {
        self.steps = steps
        self.connectFailuresRemaining = failingConnects
    }

    /// Lets the Switch leave the current idle step (e.g. the user picked a game).
    /// 挂起的空闲读以 timeout 解除，会话循环随即读下一段脚本；
    /// 还没读到 idle 步时先记标志，读到时直接放行。
    func releaseIdle() {
        let continuation = lock.withLock { () -> CheckedContinuation<Data, any Error>? in
            idleReleased = true
            let pending = blockedRead
            blockedRead = nil
            return pending
        }
        continuation?.resume(throwing: USBError.timeout)
    }

    /// Everything SWizardNeo wrote to the Switch, in order.
    var writtenData: [Data] { lock.withLock { writes } }

    func connect() async throws {
        let shouldFail = lock.withLock {
            connectCalls += 1
            guard connectFailuresRemaining > 0 else { return false }
            connectFailuresRemaining -= 1
            return true
        }
        if shouldFail { throw USBError.deviceNotFound }
        // (重)连接即重新枚举：清强制断开状态与协议相位，
        // Switch 会从 LIST 重新开始对话。
        lock.withLock {
            forceDisconnected = false
            phase = .awaitingCommand
        }
    }

    func disconnect() async throws {
        // 普通断开不解除挂起读（真机 DBI 感知不到普通
        // close、继续等数据）：只有 forceDisconnect 能。
    }

    func forceDisconnect() async -> Bool {
        let continuation = lock.withLock { () -> CheckedContinuation<Data, any Error>? in
            forceDisconnects += 1
            forceDisconnected = true
            let pending = blockedRead
            blockedRead = nil
            if pending != nil { blockedReadsReleasedByForce += 1 }
            return pending
        }
        continuation?.resume(throwing: USBError.disconnected)
        return true
    }

    func read(maxLength: Int) async throws -> Data {
        // 该写的时候先读：Switch 还在等 ACK/RESPONSE，
        // 不会发这段数据——违规，不发放脚本。
        let gateError: String? = lock.withLock {
            if forceDisconnected { return nil }
            switch phase {
            case .awaitingHeaderWrite(let type, let command):
                return "先读后写：应先写 \(type)/\(command) 头，Switch 才发下一段数据"
            case .awaitingDataWrite(let remaining):
                return "先读后写：应先写满剩余 \(remaining) 字节数据，Switch 才发下一条命令"
            case .awaitingOptionalEmptyDataWrite:
                phase = .awaitingCommand
                return nil
            case .awaitingCommand, .awaitingListAck,
                 .awaitingFileRangePayload, .awaitingFileRangeAck,
                 .finished:
                return nil
            }
        }
        if let gateError { throw recordViolation(gateError) }
        if lock.withLock({ forceDisconnected }) {
            throw USBError.disconnected
        }

        switch nextStep() {
        case .none:
            throw USBError.disconnected
        case .idleUntilReleased:
            // 真正挂起：不装取消处理器，Task.cancel 解不
            // 开，只有 releaseIdle/forceDisconnect 能唤醒。
            // 若在挂起登记前已被 release/force，立即按对应
            // 结果返回，不丢唤醒。
            return try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<Data, any Error>? = lock.withLock {
                    if forceDisconnected {
                        blockedReadsReleasedByForce += 1
                        return .failure(USBError.disconnected)
                    }
                    if idleReleased {
                        return .failure(USBError.timeout)
                    }
                    blockedRead = continuation
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        case .fail(let error):
            advancePhaseAfterRead(.failure(error))
            throw error
        case .data(let data):
            advancePhaseAfterRead(.success(data))
            return data
        }
    }

    /// Pops the next step, skipping past an idle step once it has been released.
    private func nextStep() -> Step? {
        lock.withLock {
            if case .idleUntilReleased = steps.first, idleReleased {
                steps.removeFirst()
                idleReleased = false
            }
            guard let first = steps.first else { return nil }
            if case .idleUntilReleased = first { return first }
            return steps.removeFirst()
        }
    }

    private func advancePhaseAfterRead(_ result: Result<Data, any Error>) {
        lock.withLock {
            switch phase {
            case .awaitingCommand:
                guard case .success(let data) = result,
                      let header = try? DBIHeader(from: data) else {
                    if case .success = result { phase = .finished }
                    return
                }
                switch header.commandID {
                case .list: phase = .awaitingHeaderWrite(.response, .list)
                case .fileRange: phase = .awaitingHeaderWrite(.ack, .fileRange)
                case .exit: phase = .awaitingHeaderWrite(.response, .exit)
                }
            case .awaitingListAck:
                phase = pendingListDataSize > 0
                    ? .awaitingDataWrite(remaining: pendingListDataSize)
                    : .awaitingOptionalEmptyDataWrite
            case .awaitingFileRangePayload:
                phase = .awaitingHeaderWrite(.response, .fileRange)
            case .awaitingFileRangeAck(let responseSize):
                phase = responseSize > 0
                    ? .awaitingDataWrite(remaining: responseSize)
                    : .awaitingOptionalEmptyDataWrite
            case .awaitingHeaderWrite, .awaitingDataWrite,
                 .awaitingOptionalEmptyDataWrite, .finished:
                break
            }
        }
    }

    func write(_ data: Data) async throws {
        if lock.withLock({ forceDisconnected }) {
            throw USBError.disconnected
        }
        let error: String? = lock.withLock {
            switch phase {
            case .awaitingHeaderWrite(let expectedType, let expectedCommand):
                guard let header = try? DBIHeader(from: data),
                      data.count == DBIConstants.headerSize,
                      header.commandType == expectedType,
                      header.commandID == expectedCommand else {
                    return "写错头：期望 \(expectedType)/\(expectedCommand)，实际 \(data.count) 字节"
                }
                writes.append(data)
                switch (expectedType, expectedCommand) {
                case (.response, .list):
                    pendingListDataSize = Int(header.dataSize)
                    phase = .awaitingListAck
                case (.ack, .fileRange):
                    phase = .awaitingFileRangePayload
                case (.response, .fileRange):
                    phase = .awaitingFileRangeAck(
                        responseSize: Int(header.dataSize))
                case (.response, .exit):
                    phase = .finished
                default:
                    phase = .finished
                }
                return nil
            case .awaitingDataWrite(let remaining):
                guard data.count <= remaining else {
                    return "数据写超量：应写 \(remaining) 字节，实际 \(data.count)"
                }
                writes.append(data)
                phase = data.count == remaining
                    ? .awaitingCommand
                    : .awaitingDataWrite(remaining: remaining - data.count)
                return nil
            case .awaitingOptionalEmptyDataWrite:
                guard data.isEmpty else {
                    return "零长度应答后不应再写 \(data.count) 字节数据"
                }
                writes.append(data)
                phase = .awaitingCommand
                return nil
            case .awaitingCommand:
                return "未收到命令就写数据（\(data.count) 字节）"
            case .awaitingListAck, .awaitingFileRangePayload,
                 .awaitingFileRangeAck:
                return "该读的时候先写：Switch 的 ACK/payload 还没到就写了 \(data.count) 字节"
            case .finished:
                return "会话终局后仍写数据（\(data.count) 字节）"
            }
        }
        if let error { throw recordViolation(error) }
    }

    private func recordViolation(
        _ message: String
    ) -> ScriptedSwitchTransportError {
        lock.withLock { violations.append(message) }
        return .protocolViolation(message)
    }
}

enum ScriptedSwitchTransportError: Error, Equatable {
    /// 读写交错与真机协议不符（先读后写/写错头等）。
    case protocolViolation(String)
}

// MARK: - Conversation building blocks

extension ScriptedSwitchTransport.Step {
    static func header(_ type: DBICommandType, _ command: DBICommand, size: UInt32 = 0) -> Self {
        .data(DBIHeader(commandType: type, commandID: command, dataSize: size).encoded())
    }

    /// Switch asks for the file list and ACKs our response.
    static var listExchange: [Self] {
        [header(.request, .list), header(.ack, .list)]
    }

    /// Switch requests `size` bytes of `fileName` at `offset`, then ACKs our response header.
    static func fileRange(_ fileName: String, offset: UInt64, size: UInt32) -> [Self] {
        let nameData = Data(fileName.utf8)
        var payload = Data()
        payload.appendLittleEndian(size)
        payload.appendLittleEndian(offset)
        payload.appendLittleEndian(UInt32(nameData.count))
        payload.append(nameData)
        return [
            header(.request, .fileRange, size: UInt32(payload.count)),
            .data(payload),
            header(.ack, .fileRange),
        ]
    }

    static var exit: Self { header(.request, .exit) }
}
