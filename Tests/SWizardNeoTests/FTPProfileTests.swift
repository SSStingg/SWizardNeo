import XCTest
@testable import SWizardNeo

@MainActor
final class FTPProfileTests: XCTestCase {

    func testLegacyAddressMigratesToProfile() {
        let store = InMemoryPreferencesStore()
        store.setString("10.0.0.5:6000", forKey: "swizard.ftp.lastAddress")

        let state = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))

        XCTAssertEqual(state.ftpProfiles.count, 1)
        XCTAssertEqual(state.selectedFTPProfile?.address, "10.0.0.5:6000")
        XCTAssertEqual(state.coordinator.ftpAddress, "10.0.0.5:6000")
    }

    func testSaveSelectAndRestoreAcrossLaunches() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))

        state.coordinator.ftpAddress = "192.168.1.100:5000"
        XCTAssertNil(state.saveCurrentFTPProfile(name: "SwitchOled"))
        state.coordinator.ftpAddress = "192.168.0.97:5000"
        XCTAssertNil(state.saveCurrentFTPProfile(name: "SwitchLite"))
        XCTAssertEqual(state.ftpProfiles.count, 2)
        XCTAssertEqual(state.selectedFTPProfile?.name, "SwitchLite")

        // 下拉选回第一台，地址自动填
        let oled = state.ftpProfiles.first { $0.name == "SwitchOled" }!
        state.selectFTPProfile(oled)
        XCTAssertEqual(state.coordinator.ftpAddress, "192.168.1.100:5000")

        // 重新打开：档案还在，上次选中的自动选中
        let relaunched = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))
        XCTAssertEqual(relaunched.ftpProfiles.count, 2)
        XCTAssertEqual(relaunched.selectedFTPProfile?.name, "SwitchOled")
        XCTAssertEqual(relaunched.coordinator.ftpAddress, "192.168.1.100:5000")
    }

    func testSaveSameNameUpdatesAddress() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))

        state.coordinator.ftpAddress = "192.168.1.100:5000"
        XCTAssertNil(state.saveCurrentFTPProfile(name: "SwitchOled"))
        state.coordinator.ftpAddress = "192.168.0.120:5000"
        XCTAssertNil(state.saveCurrentFTPProfile(name: "SwitchOled"))

        XCTAssertEqual(state.ftpProfiles.count, 1)
        XCTAssertEqual(state.selectedFTPProfile?.address, "192.168.0.120:5000")
    }

    func testSaveRejectsEmptyNameAndBadAddress() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))

        state.coordinator.ftpAddress = "192.168.1.100:5000"
        XCTAssertNotNil(state.saveCurrentFTPProfile(name: "  "))

        state.coordinator.ftpAddress = "192.168.1.100:abc"
        XCTAssertNotNil(state.saveCurrentFTPProfile(name: "SwitchOled"))
        XCTAssertTrue(state.ftpProfiles.isEmpty)
    }

    func testRenameAndDuplicateNameRejected() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))
        state.coordinator.ftpAddress = "192.168.1.100:5000"
        XCTAssertNil(state.saveCurrentFTPProfile(name: "SwitchOled"))
        state.coordinator.ftpAddress = "192.168.0.97:5000"
        XCTAssertNil(state.saveCurrentFTPProfile(name: "SwitchLite"))

        let lite = state.ftpProfiles.first { $0.name == "SwitchLite" }!
        XCTAssertNotNil(state.renameFTPProfile(lite, to: "SwitchOled"))
        XCTAssertNil(state.renameFTPProfile(lite, to: "Lite二号"))
        XCTAssertEqual(state.selectedFTPProfile?.name, "Lite二号")

        let relaunched = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))
        XCTAssertEqual(relaunched.selectedFTPProfile?.name, "Lite二号")
    }

    func testDeleteSelectedFallsBackToFirst() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))
        state.coordinator.ftpAddress = "192.168.1.100:5000"
        XCTAssertNil(state.saveCurrentFTPProfile(name: "SwitchOled"))
        state.coordinator.ftpAddress = "192.168.0.97:5000"
        XCTAssertNil(state.saveCurrentFTPProfile(name: "SwitchLite"))

        state.deleteFTPProfile(state.selectedFTPProfile!)
        XCTAssertEqual(state.ftpProfiles.count, 1)
        XCTAssertEqual(state.selectedFTPProfile?.name, "SwitchOled")
        XCTAssertEqual(state.coordinator.ftpAddress, "192.168.1.100:5000")

        state.deleteFTPProfile(state.selectedFTPProfile!)
        XCTAssertTrue(state.ftpProfiles.isEmpty)
        XCTAssertNil(state.selectedFTPProfile)
    }

    func testConnectedLocksAddressAndProfilesUntilDisconnect() async {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))
        state.coordinator.ftpAddress = "192.168.1.100:5000"
        XCTAssertNil(state.saveCurrentFTPProfile(name: "SwitchOled"))
        state.coordinator.ftpAddress = "192.168.0.97:5000"
        XCTAssertNil(state.saveCurrentFTPProfile(name: "SwitchLite"))
        state.validateFTPAddress()
        try? await Task.sleep(for: .seconds(0.3))
        XCTAssertTrue(state.isFTPConnected)

        // 已连接：选档案/保存/改名/删除/改地址全部锁定
        let oled = state.ftpProfiles.first { $0.name == "SwitchOled" }!
        state.selectFTPProfile(oled)
        XCTAssertEqual(state.selectedFTPProfile?.name, "SwitchLite")
        XCTAssertNotNil(state.saveCurrentFTPProfile(name: "新设备"))
        XCTAssertNotNil(state.renameFTPProfile(oled, to: "改名"))
        state.deleteFTPProfile(oled)
        XCTAssertEqual(state.ftpProfiles.count, 2)
        state.ftpAddressEdited()
        XCTAssertTrue(state.isFTPConnected)

        // 断开后解锁，可切换档案
        state.requestDisconnectFTP()
        XCTAssertFalse(state.isFTPConnected)
        state.selectFTPProfile(oled)
        XCTAssertEqual(state.selectedFTPProfile?.name, "SwitchOled")
        XCTAssertEqual(state.coordinator.ftpAddress, "192.168.1.100:5000")
    }

    func testValidateSyncsEditedAddressBackToProfile() async {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))
        state.coordinator.ftpAddress = "192.168.1.100:5000"
        XCTAssertNil(state.saveCurrentFTPProfile(name: "SwitchOled"))

        state.coordinator.ftpAddress = "192.168.0.130:5000"
        state.validateFTPAddress()
        try? await Task.sleep(for: .seconds(0.3))

        XCTAssertTrue(state.ftpAddressValidated)
        XCTAssertEqual(state.selectedFTPProfile?.address, "192.168.0.130:5000")
    }
}
