import XCTest
@testable import SWizardNeo
@testable import NativeMTPTransport
import Installer
import NetworkTransport

@MainActor
final class AppStateTests: XCTestCase {

    func testShowInstallHelpDefaultsToTrueWhenNotDismissed() {
        let store = InMemoryPreferencesStore()

        let state = AppState(preferences: store)

        XCTAssertTrue(state.showInstallHelp)
    }

    func testShowInstallHelpIsFalseWhenPreviouslyDismissed() {
        let store = InMemoryPreferencesStore()
        store.set(true, forKey: "swizard.installHelp.dismissed")

        let state = AppState(preferences: store)

        XCTAssertFalse(state.showInstallHelp)
    }

    func testDismissInstallHelpPersistsAcrossNewAppState() {
        let store = InMemoryPreferencesStore()
        let firstState = AppState(preferences: store)

        firstState.dismissInstallHelp()
        let secondState = AppState(preferences: store)

        XCTAssertFalse(firstState.showInstallHelp)
        XCTAssertFalse(secondState.showInstallHelp)
    }

    // 顶部提示本次关闭在 AppState 级：同一 AppState 下
    // 新窗口共用，不重现；不写偏好，下次启动还会显示。
    func testTitleModeBoxHideThisLaunchNotPersisted() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store)
        XCTAssertFalse(state.titleModeBoxHiddenThisLaunch)
        XCTAssertFalse(state.titleModeBoxPermanentlyHidden)

        state.hideTitleModeBoxThisLaunch()
        XCTAssertTrue(state.titleModeBoxHiddenThisLaunch)
        XCTAssertFalse(store.bool(forKey: "swizard.titleModeBoxPermanentlyHidden"))

        let relaunched = AppState(preferences: store)
        XCTAssertFalse(relaunched.titleModeBoxHiddenThisLaunch)
        XCTAssertFalse(relaunched.titleModeBoxPermanentlyHidden)
    }

    func testTitleModeBoxHidePermanentlyPersistsNewKey() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store)

        state.hideTitleModeBoxPermanently()

        XCTAssertTrue(state.titleModeBoxPermanentlyHidden)
        XCTAssertTrue(store.bool(forKey: "swizard.titleModeBoxPermanentlyHidden"))
        XCTAssertTrue(AppState(preferences: store).titleModeBoxPermanentlyHidden)
    }

    // 旧版无前缀键迁移：启动读一次，命中写新键，
    // 永久关闭状态不丢。
    func testTitleModeBoxLegacyKeyMigrated() {
        let store = InMemoryPreferencesStore()
        store.set(true, forKey: "titleModeBoxPermanentlyHidden")

        let state = AppState(preferences: store)

        XCTAssertTrue(state.titleModeBoxPermanentlyHidden)
        XCTAssertTrue(store.bool(forKey: "swizard.titleModeBoxPermanentlyHidden"))
    }
    // MARK: - Device monitoring adapts to transport mode

    func testNetworkModeDoesNotRequireDeviceConnection() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store)
        state.coordinator.transportMode = .network

        // Network mode should not show "等待 Switch"
        // isDeviceConnected is irrelevant for network mode
        // (Install button should work without device in network mode)
        XCTAssertFalse(state.isDeviceConnected)
    }

    func testNetworkModeShowsConnectedWhenFTPAddressEntered() async {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))
        state.coordinator.transportMode = .network
        state.coordinator.ftpAddress = "192.168.1.100:5000"
        state.validateFTPAddress() // User must click Connect

        state.startMonitoring()
        try? await Task.sleep(for: .seconds(1.5))

        XCTAssertTrue(state.isDeviceConnected,
                       "Network mode should show connected after validating FTP address")
        state.stopMonitoring()
    }

    func testNetworkModeShowsDisconnectedWhenFTPAddressEmpty() async {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store)
        state.coordinator.transportMode = .network
        state.coordinator.ftpAddress = ""

        state.startMonitoring()
        try? await Task.sleep(for: .seconds(1.5))

        XCTAssertFalse(state.isDeviceConnected,
                        "Network mode should show disconnected when FTP address is empty")
        state.stopMonitoring()
    }

    // MARK: - FTP address validation

    func testEnterValidAddressAndClickConnect_ShowsReady() async {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))
        state.coordinator.transportMode = .network

        // User types address
        state.coordinator.ftpAddress = "192.168.1.100:5000"
        // User clicks Connect
        state.validateFTPAddress()

        // Should show ready (no error, connection status green)
        state.startMonitoring()
        try? await Task.sleep(for: .seconds(1.5))
        XCTAssertNil(state.ftpValidationError)
        XCTAssertTrue(state.isDeviceConnected)
        state.stopMonitoring()
    }

    func testClickConnectWithEmptyAddress_ShowsError() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store)
        state.coordinator.transportMode = .network

        // User leaves address empty and clicks Connect
        state.coordinator.ftpAddress = ""
        state.validateFTPAddress()

        // Should show error message
        XCTAssertNotNil(state.ftpValidationError)
    }

    func testClickConnectWithInvalidPort_ShowsError() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store)
        state.coordinator.transportMode = .network

        // User types invalid port
        state.coordinator.ftpAddress = "192.168.1.100:abc"
        state.validateFTPAddress()

        // Should show error message
        XCTAssertNotNil(state.ftpValidationError)
    }

    func testEnterHostOnly_DefaultsPort_ShowsReady() async {
        let store = InMemoryPreferencesStore()
        let probe = MockFTPProbe(result: .reachable)
        let state = AppState(preferences: store, ftpProbe: probe)
        state.coordinator.transportMode = .network

        // User types just the IP without port
        state.coordinator.ftpAddress = "192.168.1.100"
        state.validateFTPAddress()
        try? await Task.sleep(for: .seconds(0.3))

        // Host only should probe the default port and show ready once reachable
        XCTAssertEqual(probe.probedAddresses, ["192.168.1.100:5000"])
        XCTAssertNil(state.ftpValidationError)
        XCTAssertTrue(state.ftpAddressValidated)
    }

    func testClickConnect_Unreachable_RetriesThreeTimesThenShowsErrorNotReady() async {
        let store = InMemoryPreferencesStore()
        let probe = MockFTPProbe(result: .unreachable("连不上：测试"))
        let state = AppState(preferences: store,
                             ftpProbe: probe,
                             ftpProbeRetryDelay: .zero)
        state.coordinator.transportMode = .network
        state.coordinator.ftpAddress = "192.168.1.100:5000"

        state.validateFTPAddress()
        XCTAssertTrue(state.isFTPProbing)
        try? await Task.sleep(for: .seconds(0.3))

        // 首次 + 自动重试 3 次，全部失败后才报错，等用户手动再连接
        XCTAssertEqual(probe.probedAddresses.count, 4)
        XCTAssertFalse(state.isFTPProbing)
        XCTAssertFalse(state.ftpAddressValidated)
        XCTAssertEqual(state.ftpValidationError, "连不上：测试")
        XCTAssertNil(store.string(forKey: "swizard.ftp.lastAddress"))
    }

    // 超时型失败（单次探测耗时达阈值）不重试：探满
    // 10 秒再重试 3 次会把报错拖到 44.5 秒。快速失败
    // 仍重试（上一条测试）。
    func testClickConnect_SlowFailure_DoesNotRetry() async {
        let store = InMemoryPreferencesStore()
        let probe = SlowFTPProbe(delay: .milliseconds(150))
        let state = AppState(preferences: store,
                             ftpProbe: probe,
                             ftpProbeRetryDelay: .zero,
                             ftpProbeSlowFailureThreshold: 0.05)
        state.coordinator.transportMode = .network
        state.coordinator.ftpAddress = "192.168.1.100:5000"

        state.validateFTPAddress()
        try? await Task.sleep(for: .seconds(0.6))

        XCTAssertEqual(probe.probedAddresses.count, 1)
        XCTAssertFalse(state.isFTPProbing)
        XCTAssertFalse(state.ftpAddressValidated)
        XCTAssertEqual(state.ftpValidationError, "连不上：超时")
    }

    func testClickConnect_FailsTwiceThenReachable_AutoRetryConnects() async {
        let store = InMemoryPreferencesStore()
        let probe = SequencedFTPProbe(results: [
            .unreachable("连不上：第一次"),
            .unreachable("连不上：第二次"),
            .reachable,
        ])
        let state = AppState(preferences: store,
                             ftpProbe: probe,
                             ftpProbeRetryDelay: .zero)
        state.coordinator.transportMode = .network
        state.coordinator.ftpAddress = "192.168.1.100:5000"

        state.validateFTPAddress()
        try? await Task.sleep(for: .seconds(0.3))

        XCTAssertEqual(probe.probedAddresses.count, 3)
        XCTAssertFalse(state.isFTPProbing)
        XCTAssertTrue(state.ftpAddressValidated)
        XCTAssertNil(state.ftpValidationError)
        XCTAssertEqual(store.string(forKey: "swizard.ftp.lastAddress"), "192.168.1.100:5000")
    }

    func testFTPProbeCancelDuringRetryDelay_StopsRetrying() async {
        let store = InMemoryPreferencesStore()
        let probe = SequencedFTPProbe(results: [
            .unreachable("连不上：第一次"),
            .reachable,
        ])
        let state = AppState(preferences: store,
                             ftpProbe: probe,
                             ftpProbeRetryDelay: .milliseconds(200))
        state.coordinator.transportMode = .network
        state.coordinator.ftpAddress = "192.168.1.100:5000"

        state.validateFTPAddress()
        // 等首次探测失败、进入重试间隔后取消
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(probe.probedAddresses.count, 1)
        state.cancelFTPProbe()
        try? await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(probe.probedAddresses.count, 1, "取消后不应再自动重试")
        XCTAssertFalse(state.isFTPProbing)
        XCTAssertFalse(state.ftpAddressValidated)
    }

    func testEnteringFTPMode_ProbesSavedAddress() async {
        let store = InMemoryPreferencesStore()
        store.setString("192.168.1.100:5000", forKey: "swizard.ftp.lastAddress")
        let probe = MockFTPProbe(result: .reachable)
        let state = AppState(preferences: store, ftpProbe: probe)

        // 进 FTP 页就探测，本地网络权限弹窗在连接阶段出现
        state.setTransportMode(.network)
        try? await Task.sleep(for: .seconds(0.3))

        XCTAssertEqual(probe.probedAddresses, ["192.168.1.100:5000"])
        XCTAssertTrue(state.ftpAddressValidated)
    }

    func testEnteringFTPMode_EmptyAddress_DoesNotProbe() async {
        let store = InMemoryPreferencesStore()
        let probe = MockFTPProbe(result: .reachable)
        let state = AppState(preferences: store, ftpProbe: probe)

        state.setTransportMode(.network)
        try? await Task.sleep(for: .seconds(0.3))

        XCTAssertTrue(probe.probedAddresses.isEmpty)
        XCTAssertFalse(state.ftpAddressValidated)
    }

    func testDefaultMTPModeStartsDisconnected() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store)

        // MTP is default mode — starts disconnected until monitoring detects device
        XCTAssertEqual(state.coordinator.transportMode, .mtp)
        XCTAssertFalse(state.isDeviceConnected)
    }

    // MARK: - FTP address persistence

    func testSuccessfulConnectSavesAddress() async {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: MockFTPProbe(result: .reachable))
        state.coordinator.transportMode = .network
        state.coordinator.ftpAddress = "192.168.1.100:5000"

        state.validateFTPAddress()
        try? await Task.sleep(for: .seconds(0.3))

        // Address should be persisted for next launch
        XCTAssertEqual(store.string(forKey: "swizard.ftp.lastAddress"), "192.168.1.100:5000")
    }

    func testPreviousAddressRestoredOnLaunch() {
        let store = InMemoryPreferencesStore()
        store.setString("10.0.0.5:6000", forKey: "swizard.ftp.lastAddress")

        let state = AppState(preferences: store)
        state.coordinator.transportMode = .network

        // Should pre-fill the FTP address from last session
        XCTAssertEqual(state.coordinator.ftpAddress, "10.0.0.5:6000")
    }

    // MARK: - Transport mode order & default

    func testTransportModeOrderIsMTPDBIbackendFTPHekateUSB() {
        XCTAssertEqual(InstallationCoordinator.TransportMode.allCases,
                       [.mtp, .dbiBackend, .network, .hekateUSB])
        XCTAssertEqual(InstallationCoordinator.TransportMode.allCases.map(\.displayName),
                       ["MTP", "DBIbackend", "FTP", "Hekate USB"])
    }

    func testTransportModeNotPersisted() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store)

        state.setTransportMode(.dbiBackend)
        XCTAssertNil(store.string(forKey: "swizard.transportMode"))

        state.setTransportMode(.network)
        XCTAssertNil(store.string(forKey: "swizard.transportMode"))
    }

    func testSwitchInterceptedWhileFileManagerTransferring() async {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, fileDaemon: MockFileDaemon())
        // MTP 模式直接是文件管理，无安装页页签
        XCTAssertEqual(state.coordinator.transportMode, .mtp)
        state.fileManager.isBusyOperation = true

        state.setTransportMode(.dbiBackend)
        XCTAssertEqual(state.coordinator.transportMode, .mtp, "传输中切换应被拦截留在 MTP")
        XCTAssertNotNil(state.pendingSwitch)
        state.cancelPendingSwitch()
        XCTAssertNil(state.pendingSwitch)
        XCTAssertEqual(state.coordinator.transportMode, .mtp)

        state.setTransportMode(.network)
        XCTAssertEqual(state.coordinator.transportMode, .mtp)
        XCTAssertNotNil(state.pendingSwitch)
        state.confirmPendingSwitch()
        // 确认后等任务收尾才切换：busy 未清前模式不变
        XCTAssertTrue(state.isSwitchingMode)
        XCTAssertEqual(state.coordinator.transportMode, .mtp)
        state.fileManager.isBusyOperation = false
        try? await Task.sleep(for: .seconds(0.3))
        XCTAssertNil(state.pendingSwitch)
        XCTAssertFalse(state.isSwitchingMode)
        XCTAssertEqual(state.coordinator.transportMode, .network)
    }

    func testFTPProbeCancellable() async {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: HangingFTPProbe())
        state.coordinator.transportMode = .network
        state.coordinator.ftpAddress = "192.168.1.100:5000"
        state.validateFTPAddress()
        XCTAssertTrue(state.isFTPProbing)
        state.cancelFTPProbe()
        XCTAssertFalse(state.isFTPProbing)
        XCTAssertFalse(state.ftpAddressValidated)
        try? await Task.sleep(for: .seconds(0.2))
        XCTAssertFalse(state.ftpAddressValidated, "迟到探测结果作废")
    }

    func testLaunchAlwaysDefaultsToMTP() {
        let store = InMemoryPreferencesStore()
        // 旧版本存的上次模式不再恢复，每次打开默认 MTP
        store.setString("DBI Backend", forKey: "swizard.transportMode")

        let state = AppState(preferences: store)
        XCTAssertEqual(state.coordinator.transportMode, .mtp)
    }

    func testDefaultTransportModeIsMTP() {
        let store = InMemoryPreferencesStore()
        // No saved preference
        let state = AppState(preferences: store)
        XCTAssertEqual(state.coordinator.transportMode, .mtp)
    }

    func testFailedValidationDoesNotSaveAddress() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store)
        state.coordinator.transportMode = .network
        state.coordinator.ftpAddress = "invalid:abc"

        state.validateFTPAddress()

        XCTAssertNil(store.string(forKey: "swizard.ftp.lastAddress"))
    }

    // MARK: - Copy logs

    func testCopyLogsReturnsFormattedString() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store)

        state.coordinator.log("First message", level: .info)
        state.coordinator.log("Second error", level: .error)

        let copied = state.copyLogsToString()

        XCTAssertTrue(copied.contains("First message"))
        XCTAssertTrue(copied.contains("Second error"))
        XCTAssertTrue(copied.contains("[信息]"))
        XCTAssertTrue(copied.contains("[错误]"))
    }

    func testCopyLogsIsEmptyWhenNoLogs() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store)

        let copied = state.copyLogsToString()
        XCTAssertTrue(copied.isEmpty)
    }

    func testAppVersionDisplayIncludesVPrefixForReleaseVersion() {
        let store = InMemoryPreferencesStore()
        let state = AppState(
            preferences: store,
            appVersionProvider: StubVersionProvider(displayVersion: "1.2.3 (45)"),
            diagnosticsExportRunner: SpyDiagnosticsExportRunner()
        )

        XCTAssertEqual(state.appVersionDisplay, "v1.2.3 (45)")
    }

    func testAppVersionDisplayUsesDevWithoutPrefix() {
        let store = InMemoryPreferencesStore()
        let state = AppState(
            preferences: store,
            appVersionProvider: StubVersionProvider(displayVersion: "dev"),
            diagnosticsExportRunner: SpyDiagnosticsExportRunner()
        )

        XCTAssertEqual(state.appVersionDisplay, "dev")
    }

    func testAppVersionDisplayDoesNotPrefixNonNumericLabels() {
        let store = InMemoryPreferencesStore()
        let state = AppState(
            preferences: store,
            appVersionProvider: StubVersionProvider(displayVersion: "main-snapshot"),
            diagnosticsExportRunner: SpyDiagnosticsExportRunner()
        )

        XCTAssertEqual(state.appVersionDisplay, "main-snapshot")
    }

    func testExportDiagnosticsPassesContextToRunner() {
        let store = InMemoryPreferencesStore()
        let runner = SpyDiagnosticsExportRunner()
        let state = AppState(
            preferences: store,
            appVersionProvider: StubVersionProvider(displayVersion: "2.0.0"),
            diagnosticsExportRunner: runner
        )
        state.coordinator.transportMode = .network

        state.exportDiagnosticsLogs()

        XCTAssertEqual(runner.receivedRequest?.appVersion, "2.0.0")
        XCTAssertEqual(runner.receivedRequest?.transportMode, "FTP")
        XCTAssertEqual(runner.receivedRequest?.installationState, "空闲")
    }
}

final class InMemoryPreferencesStore: PreferencesStore {
    private var boolValues: [String: Bool] = [:]
    private var stringValues: [String: String] = [:]
    private var dataValues: [String: Data] = [:]

    func bool(forKey defaultName: String) -> Bool {
        boolValues[defaultName] ?? false
    }

    func set(_ value: Bool, forKey defaultName: String) {
        boolValues[defaultName] = value
    }

    func string(forKey defaultName: String) -> String? {
        stringValues[defaultName]
    }

    func setString(_ value: String, forKey defaultName: String) {
        stringValues[defaultName] = value
    }

    func data(forKey defaultName: String) -> Data? {
        dataValues[defaultName]
    }

    func setData(_ value: Data, forKey defaultName: String) {
        dataValues[defaultName] = value
    }
}

private struct StubVersionProvider: AppVersionProviding {
    let displayVersion: String
}

private final class SpyDiagnosticsExportRunner: DiagnosticsExportRunning {
    private(set) var receivedRequest: DiagnosticsExportRequest?

    @MainActor
    func export(request: DiagnosticsExportRequest, entries: [Installer.LogEntry]) throws -> URL? {
        receivedRequest = request
        return nil
    }
}

/// 挂起的 FTP 探测 mock：验证探测可取消。
final class HangingFTPProbe: FTPReachabilityProbing, @unchecked Sendable {
    func probe(_ connection: FTPConnectionInfo) async -> FTPProbeResult {
        try? await Task.sleep(for: .seconds(5))
        return .reachable
    }
}

/// FTP 探测 mock：不真连网络，记录被探测的地址。
final class MockFTPProbe: FTPReachabilityProbing, @unchecked Sendable {
    private let result: FTPProbeResult
    private let lock = NSLock()
    private(set) var probedAddresses: [String] = []

    init(result: FTPProbeResult) {
        self.result = result
    }

    func probe(_ connection: FTPConnectionInfo) async -> FTPProbeResult {
        lock.withLock { probedAddresses.append(connection.displayString) }
        return result
    }
}

/// FTP 探测 mock：按顺序返回预设结果，验证自动重试。
final class SequencedFTPProbe: FTPReachabilityProbing, @unchecked Sendable {
    private var results: [FTPProbeResult]
    private let lock = NSLock()
    private(set) var probedAddresses: [String] = []

    init(results: [FTPProbeResult]) {
        self.results = results
    }

    func probe(_ connection: FTPConnectionInfo) async -> FTPProbeResult {
        lock.withLock {
            probedAddresses.append(connection.displayString)
            return results.isEmpty ? .unreachable("连不上：无预设结果") : results.removeFirst()
        }
    }
}

/// FTP 探测 mock：慢失败，模拟探满超时才返回。
final class SlowFTPProbe: FTPReachabilityProbing, @unchecked Sendable {
    private let delay: Duration
    private let lock = NSLock()
    private(set) var probedAddresses: [String] = []

    init(delay: Duration) {
        self.delay = delay
    }

    func probe(_ connection: FTPConnectionInfo) async -> FTPProbeResult {
        lock.withLock { probedAddresses.append(connection.displayString) }
        try? await Task.sleep(for: delay)
        return .unreachable("连不上：超时")
    }
}
