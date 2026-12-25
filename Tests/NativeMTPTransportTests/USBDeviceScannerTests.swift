import XCTest
@testable import NativeMTPTransport

final class USBDeviceScannerTests: XCTestCase {

    func testBogusDeviceNotPresent() {
        XCTAssertFalse(USBDeviceScanner.isDevicePresent(
            vendorID: 0xFFFF, productID: 0xFFFF))
    }

    func testIOUSBHostErrorDescriptions() {
        XCTAssertNotNil(IOUSBHostError.deviceNotFound.errorDescription)
        XCTAssertNotNil(IOUSBHostError.seizeRejected.errorDescription)
        XCTAssertTrue(IOUSBHostError.seizeRejected.errorDescription!.contains("重新插上"))
        XCTAssertNotNil(IOUSBHostError.claimFailed("x").errorDescription)
    }
}
