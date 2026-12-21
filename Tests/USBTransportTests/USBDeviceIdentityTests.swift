import XCTest
@testable import USBTransport

final class USBDeviceIdentityTests: XCTestCase {

    private func identity(bus: UInt8 = 1, address: UInt8,
                          portPath: [UInt8]) -> USBDeviceIdentity {
        USBDeviceIdentity(busNumber: bus, deviceAddress: address,
                          portPath: portPath)
    }

    // 多台 Switch：只选端口路径对上的那台，不碰另一台。
    func testSelectsOnlyPortPathMatchAmongMultipleDevices() {
        let mine = identity(address: 5, portPath: [1, 2])
        let other = identity(address: 6, portPath: [1, 3])
        XCTAssertEqual(
            USBDeviceIdentity.selectIndex(candidates: [other, mine],
                                          target: mine), 1)
    }

    // 重新枚举后地址变了、端口路径不变：仍认得出是同一台。
    func testMatchesAfterReenumerationWithNewAddress() {
        let before = identity(address: 5, portPath: [2])
        let after = identity(address: 9, portPath: [2])
        XCTAssertTrue(before.matches(after))
        XCTAssertEqual(
            USBDeviceIdentity.selectIndex(candidates: [after],
                                          target: before), 0)
    }

    // 自己的那台已拔掉、只剩另一台：宁可不选，也不误伤。
    func testRefusesWhenOnlyOtherDeviceRemains() {
        let mine = identity(address: 5, portPath: [1, 2])
        let other = identity(address: 6, portPath: [1, 3])
        XCTAssertNil(
            USBDeviceIdentity.selectIndex(candidates: [other],
                                          target: mine))
    }

    // 没有已连接身份（从未连上/已断开）：不碰任何设备。
    func testRefusesWithoutConnectedIdentity() {
        let candidate = identity(address: 5, portPath: [1])
        XCTAssertNil(
            USBDeviceIdentity.selectIndex(candidates: [candidate],
                                          target: nil))
    }

    // 端口路径拿不到时退回总线+地址，地址对不上就拒绝。
    func testFallsBackToBusAndAddressWithoutPortPath() {
        let mine = identity(address: 5, portPath: [])
        XCTAssertTrue(mine.matches(identity(address: 5, portPath: [])))
        XCTAssertFalse(mine.matches(identity(address: 6, portPath: [])))
        XCTAssertFalse(mine.matches(identity(bus: 2, address: 5,
                                             portPath: [])))
    }
}
