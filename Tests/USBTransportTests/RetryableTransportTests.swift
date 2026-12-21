import XCTest
@testable import USBTransport
@testable import DBIProtocol

final class RetryableTransportTests: XCTestCase {

    // MARK: - Read retry behavior

    func testReadDoesNotRetryWholeBufferOnTimeout() async {
        let inner = FailableMockTransport(failureCount: 2, failureError: USBError.timeout)
        let transport = RetryableTransport(inner: inner)

        do {
            _ = try await transport.read(maxLength: 16)
            XCTFail("Should have thrown")
        } catch {
            XCTAssertEqual(inner.totalReadAttempts, 1) // 可能已消费部分字节，整段重读会错位
        }
    }

    func testReadDoesNotRetryOnFatalError() async {
        let inner = FailableMockTransport(failureCount: 1, failureError: USBError.disconnected)
        let transport = RetryableTransport(inner: inner)

        do {
            _ = try await transport.read(maxLength: 16)
            XCTFail("Should have thrown")
        } catch {
            XCTAssertEqual(inner.totalReadAttempts, 1) // no retry
        }
    }

    func testReadThrowsAfterExhaustingRetries() async {
        let inner = FailableMockTransport(failureCount: 5, failureError: USBError.timeout)
        let transport = RetryableTransport(inner: inner)

        do {
            _ = try await transport.read(maxLength: 16)
            XCTFail("Should have thrown")
        } catch let error as USBError {
            XCTAssertEqual(error, .timeout)
            XCTAssertEqual(inner.totalReadAttempts, 1)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    // MARK: - Write retry behavior

    func testWriteDoesNotRetryWholeBuffer() async {
        // 写失败时可能已写出一部分，整段重发会让协议流错位：只试一次
        let inner = FailableMockTransport(failureCount: 1, failureError: USBError.timeout)
        let transport = RetryableTransport(inner: inner)

        do {
            try await transport.write(Data([0xAA]))
            XCTFail("Should have thrown")
        } catch {
            XCTAssertEqual(inner.totalWriteAttempts, 1)
        }
    }

    // MARK: - Stall recovery

    func testStallRecoveryCalledOnPipeError() async {
        let inner = FailableMockTransport(
            failureCount: 1,
            failureError: USBError.transferFailed(-9) // PIPE
        )

        var stallRecoveryCalled = false
        let transport = RetryableTransport(inner: inner) {
            stallRecoveryCalled = true
        }

        _ = try? await transport.read(maxLength: 16)

        XCTAssertTrue(stallRecoveryCalled)
    }

    func testStallRecoveryNotCalledOnTimeout() async {
        let inner = FailableMockTransport(failureCount: 1, failureError: USBError.timeout)

        var stallRecoveryCalled = false
        let transport = RetryableTransport(inner: inner) {
            stallRecoveryCalled = true
        }

        _ = try? await transport.read(maxLength: 16)

        XCTAssertFalse(stallRecoveryCalled)
    }

    // MARK: - Pass-through

    func testConnectPassesThrough() async throws {
        let inner = FailableMockTransport(failureCount: 0, failureError: USBError.timeout)
        let transport = RetryableTransport(inner: inner)

        try await transport.connect()
        // No error means pass-through worked
    }

    func testDisconnectPassesThrough() async throws {
        let inner = FailableMockTransport(failureCount: 0, failureError: USBError.timeout)
        let transport = RetryableTransport(inner: inner)

        try await transport.disconnect()
    }

    // MARK: - 半截失败不重试、只做 stall 恢复

    func testPartialReadFailureDoesNotRetryButRecoversStall() async {
        let inner = FailableMockTransport(
            failureCount: 1,
            failureError: USBError.partialReadTransferFailed(-9))
        var stallRecoveryCalled = false
        let transport = RetryableTransport(inner: inner) {
            stallRecoveryCalled = true
        }
        do {
            _ = try await transport.read(maxLength: 16)
            XCTFail("Should have thrown")
        } catch let error as USBError {
            XCTAssertEqual(error, .partialReadTransferFailed(-9))
            XCTAssertFalse(error.isRetryable)
            XCTAssertEqual(inner.totalReadAttempts, 1)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
        XCTAssertTrue(stallRecoveryCalled)
    }

    func testPartialWriteTimeoutDoesNotRetry() async {
        let inner = FailableMockTransport(
            failureCount: 1, failureError: USBError.partialWriteTimeout)
        let transport = RetryableTransport(inner: inner)
        do {
            try await transport.write(Data([0xAA]))
            XCTFail("Should have thrown")
        } catch let error as USBError {
            XCTAssertEqual(error, .partialWriteTimeout)
            XCTAssertFalse(error.isRetryable)
            XCTAssertFalse(error.isTimeout)
            XCTAssertEqual(inner.totalWriteAttempts, 1)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }
}
