import Foundation
@testable import DBIProtocol

/// Test double that scripts USB conversations.
/// Plays back queued reads (data or errors) and records all writes for assertion.
///
/// 读写交错门控（08-2）：真机上 Switch 只在收到 Mac 的
/// ACK/RESPONSE 后才发下一段数据（FILE_RANGE 先 ACK 才有
/// payload，先 RESPONSE 头才有 ACK，LIST 先 RESPONSE 头
/// 才有 ACK、ACK 后才收文件列表字节）。本 mock 按协议
/// 状态机发放排队数据：该先写的时候先读、或写错头/写错
/// 字节数，直接抛 protocolViolation 让测试失败——把读写
/// 顺序调换的回归在真机上是双方互等，测试必须能抓住，
/// 不能只看读队列和写数组各自的顺序。
final class MockTransport: TransportProtocol, @unchecked Sendable {
    private var readQueue: [Result<Data, any Error>] = []
    private(set) var writtenData: [Data] = []
    private(set) var isConnected = false
    /// 已发生的协议交错违规（正常会话应始终为空）。
    private(set) var protocolViolations: [String] = []

    /// When true, an exhausted read queue simulates an idle Switch (endless timeouts).
    var idleForeverWhenExhausted = false

    /// 协议相位：下一步该读还是该写、写什么。
    private enum Phase: Equatable {
        /// 等 Switch 的下一条命令头（或空闲超时）。
        case awaitingCommand
        /// 已收到命令，下一步必须写指定头。
        case awaitingHeaderWrite(DBICommandType, DBICommand)
        /// 已写 LIST RESPONSE，等 Switch 的 ACK。
        case awaitingListAck
        /// 已写 FILE_RANGE ACK，等请求 payload。
        case awaitingFileRangePayload
        /// 已写 FILE_RANGE RESPONSE，等 Switch 的 ACK。
        case awaitingFileRangeAck(responseSize: Int)
        /// ACK 已到，必须写满 remaining 字节数据后才能再读。
        case awaitingDataWrite(remaining: Int)
        /// 零长度应答的数据写可有可无（正常 handler 写空
        /// Data，中止路径直接抛错不写）：写空或直接读下一
        /// 条命令都合法。
        case awaitingOptionalEmptyDataWrite
        /// 未知命令等终局：会话应就此抛错结束。
        case finished
    }
    private var phase: Phase = .awaitingCommand
    /// LIST RESPONSE 声明的字节数，ACK 后据此核对数据写。
    private var pendingListDataSize = 0

    /// 还没发放的排队读取数（断言错误路径没多消费脚本）。
    var remainingReadCount: Int { readQueue.count }

    /// Queue data that will be returned by successive `read` calls.
    func queueRead(_ data: Data) {
        readQueue.append(.success(data))
    }

    /// Queue a pre-built DBI header for reading.
    func queueReadHeader(_ header: DBIHeader) {
        queueRead(header.encoded())
    }

    /// Queue `count` read timeouts, simulating a Switch that is idle (e.g. user browsing files).
    func queueReadTimeouts(_ count: Int) {
        readQueue.append(contentsOf: Array(repeating: .failure(MockTimeoutError()), count: count))
    }

    /// 直调 handler 的测试（命令头直接传参、没经 read
    /// 发放）先声明已收到的命令，之后交错门控照常生效：
    /// handler 若先读 payload/ACK 再写 ACK/RESPONSE，
    /// 第一次 read 就违规。
    func primeForDirectHandler(_ header: DBIHeader) {
        phase = Self.phaseAfterCommand(header)
    }

    private static func phaseAfterCommand(_ header: DBIHeader) -> Phase {
        switch header.commandID {
        case .list: return .awaitingHeaderWrite(.response, .list)
        case .fileRange: return .awaitingHeaderWrite(.ack, .fileRange)
        case .exit: return .awaitingHeaderWrite(.response, .exit)
        }
    }

    func connect() async throws {
        isConnected = true
        phase = .awaitingCommand
    }

    func disconnect() async throws {
        isConnected = false
    }

    func read(maxLength: Int) async throws -> Data {
        // 该写的时候先读：真机 Switch 还在等 ACK/RESPONSE，
        // 不会发这段数据——直接违规，不发放排队数据。
        switch phase {
        case .awaitingHeaderWrite(let type, let command):
            throw violation("先读后写：应先写 \(type)/\(command) 头，Switch 才发下一段数据")
        case .awaitingDataWrite(let remaining):
            throw violation("先读后写：应先写满剩余 \(remaining) 字节数据，Switch 才发下一条命令")
        case .awaitingOptionalEmptyDataWrite:
            phase = .awaitingCommand
        case .awaitingCommand, .awaitingListAck,
             .awaitingFileRangePayload, .awaitingFileRangeAck,
             .finished:
            break
        }

        guard !readQueue.isEmpty else {
            if idleForeverWhenExhausted {
                await Task.yield()
                throw MockTimeoutError()
            }
            throw MockTransportError.noMoreData
        }
        let result = readQueue.removeFirst()
        advancePhaseAfterRead(result)
        return try result.get()
    }

    /// 发放一段读取后推进相位。超时/错误也推进：命令中途
    /// 超时会话就此失败，后续不应再有读写。
    private func advancePhaseAfterRead(_ result: Result<Data, any Error>) {
        switch phase {
        case .awaitingCommand:
            guard case .success(let data) = result,
                  let header = try? DBIHeader(from: data) else {
                // 超时仍在等命令；坏头/未知命令会话抛错终局。
                if case .success = result { phase = .finished }
                return
            }
            phase = Self.phaseAfterCommand(header)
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

    func write(_ data: Data) async throws {
        switch phase {
        case .awaitingHeaderWrite(let expectedType, let expectedCommand):
            guard let header = try? DBIHeader(from: data),
                  data.count == DBIConstants.headerSize,
                  header.commandType == expectedType,
                  header.commandID == expectedCommand else {
                throw violation(
                    "写错头：期望 \(expectedType)/\(expectedCommand)，实际 \(data.count) 字节")
            }
            writtenData.append(data)
            switch (expectedType, expectedCommand) {
            case (.response, .list):
                pendingListDataSize = Int(header.dataSize)
                phase = .awaitingListAck
            case (.ack, .fileRange):
                phase = .awaitingFileRangePayload
            case (.response, .fileRange):
                phase = .awaitingFileRangeAck(responseSize: Int(header.dataSize))
            case (.response, .exit):
                phase = .finished
            default:
                phase = .finished
            }
        case .awaitingDataWrite(let remaining):
            guard data.count <= remaining else {
                throw violation(
                    "数据写超量：应写 \(remaining) 字节，实际 \(data.count)")
            }
            writtenData.append(data)
            phase = data.count == remaining
                ? .awaitingCommand
                : .awaitingDataWrite(remaining: remaining - data.count)
        case .awaitingOptionalEmptyDataWrite:
            guard data.isEmpty else {
                throw violation(
                    "零长度应答后不应再写 \(data.count) 字节数据")
            }
            writtenData.append(data)
            phase = .awaitingCommand
        case .awaitingCommand:
            throw violation("未收到命令就写数据（\(data.count) 字节）")
        case .awaitingListAck, .awaitingFileRangePayload,
             .awaitingFileRangeAck:
            throw violation(
                "该读的时候先写：Switch 的 ACK/payload 还没到就写了 \(data.count) 字节")
        case .finished:
            throw violation("会话终局后仍写数据（\(data.count) 字节）")
        }
    }

    private func violation(_ message: String) -> MockTransportError {
        protocolViolations.append(message)
        return .protocolViolation(message)
    }

    /// Decode a written header at a given index in the write log.
    func writtenHeader(at index: Int) throws -> DBIHeader {
        try DBIHeader(from: writtenData[index])
    }
}

enum MockTransportError: Error, Equatable {
    case noMoreData
    /// 读写交错与真机协议不符（先读后写/写错头等）。
    case protocolViolation(String)
}

struct MockTimeoutError: TransportError {
    var isTimeout: Bool { true }
}
