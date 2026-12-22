import Foundation
@testable import DBIProtocol
@testable import USBTransport

/// Mock transport that fails a specified number of times before succeeding.
/// Used to test RetryableTransport's retry behavior.
/// connect/disconnect/forceDisconnect 都记调用次数并可注入
/// 错误：透传测试据此断言包装层真的调用了底层（08-12），
/// 不再是「不抛错就算透传」。
final class FailableMockTransport: TransportProtocol, @unchecked Sendable {
    private let failureCount: Int
    private let failureError: any Error
    private let connectError: (any Error)?
    private let disconnectError: (any Error)?
    private var readAttempts = 0
    private var writeAttempts = 0
    private(set) var stallRecoveryCalls = 0
    private(set) var connectCalls = 0
    private(set) var disconnectCalls = 0
    private(set) var forceDisconnectCalls = 0
    private(set) var isConnected = false

    let successData: Data

    init(failureCount: Int, failureError: any Error, successData: Data = Data([0x01, 0x02]),
         connectError: (any Error)? = nil,
         disconnectError: (any Error)? = nil) {
        self.failureCount = failureCount
        self.failureError = failureError
        self.successData = successData
        self.connectError = connectError
        self.disconnectError = disconnectError
    }

    func connect() async throws {
        connectCalls += 1
        if let connectError { throw connectError }
        isConnected = true
    }

    func disconnect() async throws {
        disconnectCalls += 1
        if let disconnectError { throw disconnectError }
        isConnected = false
    }

    func forceDisconnect() async -> Bool {
        forceDisconnectCalls += 1
        isConnected = false
        return true
    }

    func read(maxLength: Int) async throws -> Data {
        readAttempts += 1
        if readAttempts <= failureCount {
            throw failureError
        }
        return successData
    }

    func write(_ data: Data) async throws {
        writeAttempts += 1
        if writeAttempts <= failureCount {
            throw failureError
        }
    }

    var totalReadAttempts: Int { readAttempts }
    var totalWriteAttempts: Int { writeAttempts }
}
