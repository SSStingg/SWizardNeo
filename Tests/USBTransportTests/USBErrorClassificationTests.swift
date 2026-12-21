import XCTest
@testable import USBTransport

final class USBErrorClassificationTests: XCTestCase {

    // MARK: - isRetryable

    func testTimeoutIsRetryable() {
        XCTAssertTrue(USBError.timeout.isRetryable)
    }

    func testPipeErrorIsRetryable() {
        // LIBUSB_ERROR_PIPE = -9
        XCTAssertTrue(USBError.transferFailed(-9).isRetryable)
    }

    func testOverflowErrorIsRetryable() {
        // LIBUSB_ERROR_OVERFLOW = -8
        XCTAssertTrue(USBError.transferFailed(-8).isRetryable)
    }

    func testDisconnectedIsNotRetryable() {
        XCTAssertFalse(USBError.disconnected.isRetryable)
    }

    func testDeviceNotFoundIsNotRetryable() {
        XCTAssertFalse(USBError.deviceNotFound.isRetryable)
    }

    func testNotConnectedIsNotRetryable() {
        XCTAssertFalse(USBError.notConnected.isRetryable)
    }

    func testClaimFailedIsNotRetryable() {
        XCTAssertFalse(USBError.claimFailed(-1).isRetryable)
    }

    func testGenericTransferFailedIsNotRetryable() {
        // Random error code that isn't pipe/overflow/interrupted
        XCTAssertFalse(USBError.transferFailed(-99).isRetryable)
    }

    // MARK: - 半截读/写不可重试

    func testPartialReadTimeoutIsNotRetryableOrTimeout() {
        XCTAssertFalse(USBError.partialReadTimeout.isRetryable)
        XCTAssertFalse(USBError.partialReadTimeout.isTimeout)
    }

    func testPartialWriteTimeoutIsNotRetryableOrTimeout() {
        XCTAssertFalse(USBError.partialWriteTimeout.isRetryable)
        XCTAssertFalse(USBError.partialWriteTimeout.isTimeout)
    }

    // PIPE/OVERFLOW/INTERRUPTED 零进展时可重试，
    // 半截时同码也不可重试。
    func testPartialTransferFailedIsNotRetryable() {
        for code: Int32 in [-9, -8, -10] {
            XCTAssertTrue(USBError.transferFailed(code).isRetryable)
            XCTAssertFalse(
                USBError.partialReadTransferFailed(code).isRetryable)
            XCTAssertFalse(
                USBError.partialWriteTransferFailed(code).isRetryable)
            XCTAssertFalse(
                USBError.partialReadTransferFailed(code).isTimeout)
        }
    }

    // 分类助手：零进展报可重试原码，半截报不可重试变体。
    func testPartialClassificationHelpers() {
        XCTAssertEqual(USBTransport.readFailure(consumed: 0, code: -9),
                       .transferFailed(-9))
        XCTAssertEqual(USBTransport.readFailure(consumed: 1, code: -9),
                       .partialReadTransferFailed(-9))
        XCTAssertEqual(USBTransport.writeFailure(written: 0, code: -8),
                       .transferFailed(-8))
        XCTAssertEqual(USBTransport.writeFailure(written: 1, code: -8),
                       .partialWriteTransferFailed(-8))
        XCTAssertEqual(USBTransport.writeTimeoutFailure(written: 0),
                       .timeout)
        XCTAssertEqual(USBTransport.writeTimeoutFailure(written: 1),
                       .partialWriteTimeout)
    }

    // MARK: - requiresStallRecovery

    func testPipeErrorRequiresStallRecovery() {
        XCTAssertTrue(USBError.transferFailed(-9).requiresStallRecovery)
    }

    func testTimeoutDoesNotRequireStallRecovery() {
        XCTAssertFalse(USBError.timeout.requiresStallRecovery)
    }

    func testDisconnectedDoesNotRequireStallRecovery() {
        XCTAssertFalse(USBError.disconnected.requiresStallRecovery)
    }

    // 半截 PIPE 仍要 clearHalt 恢复端点，只是不可整段重试。
    func testPartialPipeStillRequiresStallRecovery() {
        XCTAssertTrue(
            USBError.partialReadTransferFailed(-9).requiresStallRecovery)
        XCTAssertTrue(
            USBError.partialWriteTransferFailed(-9).requiresStallRecovery)
        XCTAssertFalse(
            USBError.partialReadTransferFailed(-8).requiresStallRecovery)
        XCTAssertFalse(USBError.partialWriteTimeout.requiresStallRecovery)
    }
}
