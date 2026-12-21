import XCTest
@testable import Installer
@testable import DBIProtocol
@testable import USBTransport
@testable import MTPTransport
@testable import NativeMTPTransport
import NetworkTransport

// MARK: - Simple mock transport for coordinator tests

private final class IdleMockTransport: TransportProtocol, @unchecked Sendable {
    func connect() async throws {}
    func disconnect() async throws {}
    func read(maxLength: Int) async throws -> Data {
        // Simulate EXIT immediately
        return DBIHeader(commandType: .request, commandID: .exit, dataSize: 0).encoded()
    }
    func write(_ data: Data) async throws {}
}

private final class FailingConnectTransport: TransportProtocol, @unchecked Sendable {
    func connect() async throws { throw USBError.deviceNotFound }
    func disconnect() async throws {}
    func read(maxLength: Int) async throws -> Data { Data() }
    func write(_ data: Data) async throws {}
}

/// Switch sits idle (user browsing DBI's list) for a few USB timeouts, then sends EXIT.
private final class SlowToChooseTransport: TransportProtocol, @unchecked Sendable {
    private var idleReadsRemaining = 4
    func connect() async throws {}
    func disconnect() async throws {}
    func read(maxLength: Int) async throws -> Data {
        if idleReadsRemaining > 0 {
            idleReadsRemaining -= 1
            throw USBError.timeout
        }
        return DBIHeader(commandType: .request, commandID: .exit, dataSize: 0).encoded()
    }
    func write(_ data: Data) async throws {}
}


/// FTP 上传挂起直到取消：验取消自动清空队列。
private final class HangingFTPClient: FTPUploadClientProtocol, @unchecked Sendable {
    func upload(file: URL, to connection: FTPConnectionInfo,
                onProgress: @escaping @Sendable (UInt64) -> Void,
                onLog: @escaping @Sendable (String) -> Void) async throws {
        while true {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

// MARK: - Tests

final class InstallationCoordinatorTests: XCTestCase {

    // MARK: - State guards

    @MainActor
    func testDBIBackendDisplayNameMatchesDBIMenuRawValueUnchanged() {
        XCTAssertEqual(InstallationCoordinator.TransportMode.dbiBackend.displayName,
                       "DBIbackend")
        XCTAssertEqual(InstallationCoordinator.TransportMode.dbiBackend.rawValue,
                       "DBI Backend", "rawValue 不变，已存设置不受影响")
    }

    @MainActor
    func testStartInstallationRequiresIdleState() async {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        coordinator.transportMode = .dbiBackend

        let url = try! createTempFile(name: "guard_idle.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()

        // Try starting again while already running
        let stateBefore = coordinator.state
        coordinator.startInstallation() // should be no-op
        // State shouldn't restart
        try? await Task.sleep(for: .seconds(0.3))
        // No crash, no double-start
        cleanup(url)
    }

    @MainActor
    func testStartInstallationWithNoFilesLogs() async {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        coordinator.startInstallation()

        XCTAssertTrue(coordinator.logs.contains(where: { $0.message == "队列中没有文件" }))
    }

    // MARK: - DBI Backend mode

    @MainActor
    func testDBIBackendExitWithZeroChunksReportsNotInstalled() async {
        // EXIT 只说明会话结束：Switch 一个 chunk 都没请求，
        // 文件报未安装（部分完成），绝不无条件报 complete。
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        coordinator.transportMode = .dbiBackend

        let url = try! createTempFile(name: "dbi_complete.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()

        try? await Task.sleep(for: .seconds(0.5))

        if case .error(let message) = coordinator.state {
            XCTAssertTrue(message.contains("未安装"), message)
            XCTAssertTrue(message.contains("dbi_complete.nsp"), message)
        } else {
            XCTFail("Expected .error partial, got \(coordinator.state)")
        }
        XCTAssertTrue(coordinator.logs.contains {
            $0.message.contains("部分完成") && $0.message.contains("未安装")
        })
        cleanup(url)
    }

    @MainActor
    func testDBIBackendModeReachesErrorOnConnectionFailure() async {
        let coordinator = InstallationCoordinator(transport: FailingConnectTransport())
        coordinator.transportMode = .dbiBackend

        let url = try! createTempFile(name: "dbi_fail.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()

        try? await Task.sleep(for: .seconds(0.3))

        if case .error = coordinator.state { } else {
            XCTFail("Expected .error, got \(coordinator.state)")
        }
        cleanup(url)
    }

    @MainActor
    func testDBIBackendModeToleratesSwitchIdleWhileUserChoosesFiles() async {
        let coordinator = InstallationCoordinator(transport: SlowToChooseTransport())
        coordinator.transportMode = .dbiBackend

        let url = try! createTempFile(name: "dbi_idle.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()

        try? await Task.sleep(for: .seconds(0.5))

        // 空闲超时被容忍、会话正常走到 EXIT；但零 chunk
        // 仍按未安装报部分完成，不冒充 complete。
        if case .error(let message) = coordinator.state {
            XCTAssertTrue(message.contains("未安装"), message)
        } else {
            XCTFail("Expected .error partial, got \(coordinator.state)")
        }
        cleanup(url)
    }

    // MARK: - MTP mode

    @MainActor
    func testMTPModeLogsAdminWarning() async {
        // Verify the coordinator logs the admin privilege warning when MTP starts.
        // We don't actually run the privileged session in tests (would prompt for password).
        let coordinator = InstallationCoordinator(transport: IdleMockTransport(), mtpSession: MockMTPSession())
        coordinator.transportMode = .mtp

        let url = try! createTempFile(name: "mtp_log.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()

        try? await Task.sleep(for: .seconds(0.5))

        XCTAssertTrue(coordinator.logs.contains(where: { $0.message.contains("管理员权限") }))
        cleanup(url)
    }

    // MARK: - Queue management

    @MainActor
    func testQueueFilesRegistersProgress() {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        let url = try! createTempFile(name: "queue_test.nsp", content: Data(repeating: 0, count: 500))

        coordinator.queueFiles([url])

        XCTAssertEqual(coordinator.progress.files.count, 1)
        XCTAssertEqual(coordinator.progress.files[0].name, "queue_test.nsp")
        XCTAssertEqual(coordinator.progress.files[0].totalBytes, 500)
        cleanup(url)
    }

    // MARK: - Reset

    @MainActor
    func testResetClearsEverything() {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        let url = try! createTempFile(name: "reset_test.nsp", content: Data(repeating: 0, count: 10))

        coordinator.queueFiles([url])
        coordinator.reset()

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(coordinator.progress.files.isEmpty)
        XCTAssertTrue(coordinator.logs.isEmpty)
        cleanup(url)
    }

    // MARK: - Mode switching

    @MainActor
    func testTransportModeDefaultsToMTP() {
        let coordinator = InstallationCoordinator()
        XCTAssertEqual(coordinator.transportMode, .mtp)
    }

    @MainActor
    func testTransportModeCanBeChanged() {
        let coordinator = InstallationCoordinator()
        coordinator.transportMode = .dbiBackend
        XCTAssertEqual(coordinator.transportMode, .dbiBackend)
        coordinator.transportMode = .network
        XCTAssertEqual(coordinator.transportMode, .network)
    }

    // MARK: - UX Journey: MTP connecting state visible before transferring

    @MainActor
    func testMTPModePassesThroughConnectingState() async {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport(), mtpSession: MockMTPSession())
        coordinator.transportMode = .mtp

        let url = try! createTempFile(name: "mtp_state.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()

        try? await Task.sleep(for: .seconds(0.5))

        XCTAssertTrue(coordinator.logs.contains(where: { $0.message.contains("正在连接 Switch（MTP）") }))
        cleanup(url)
    }

    // 一次点击取消立即有反馈：isCancelling 当场置位 + 日志说明，
    // 不用连点。DBI 模式同时断开 USB 会话通知 Switch 端退出等待。
    @MainActor
    func testCancelOnceImmediatelyShowsCancelling() async {
        let transport = ScriptedSwitchTransport(steps: [.idleUntilReleased])
        let coordinator = InstallationCoordinator(transport: transport)
        coordinator.transportMode = .dbiBackend

        let url = try! createTempFile(name: "dbi_cancel.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()
        try? await Task.sleep(for: .seconds(0.2))

        coordinator.cancel()

        XCTAssertTrue(coordinator.isCancelling)
        XCTAssertTrue(coordinator.logs.contains(where: { $0.message.contains("正在取消安装") }))
        await coordinator.waitForInstallToFinish()
        // Switch 无新请求时看门狗强制断开 USB 通知，普通断开它感知不到
        XCTAssertEqual(transport.forceDisconnectCount, 1)
        XCTAssertTrue(coordinator.logs.contains(where: { $0.message.contains("通知 Switch 中止") }))
        XCTAssertTrue(coordinator.logs.contains(where: { $0.message.contains("已通知 Switch") }))
        XCTAssertFalse(coordinator.isCancelling)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(coordinator.progress.files.isEmpty, "取消自动清空队列，不用手动清")
        cleanup(url)
    }

    // MARK: - UX Journey: cancel stops network server immediately

    @MainActor
    func testCancelClearsNetworkInfo() async {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        coordinator.transportMode = .network

        let url = try! createTempFile(name: "net_cancel.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()

        try? await Task.sleep(for: .seconds(0.3))

        coordinator.cancel()

        // networkInfo should be cleared immediately
        XCTAssertNil(coordinator.networkInfo)
        cleanup(url)
    }

    // MARK: - UX Journey: network mode shows server info

    @MainActor
    func testNetworkModeShowsServerInfo() async {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        coordinator.transportMode = .network

        // FTP mode needs a valid address — without it, should reach error
        coordinator.ftpAddress = ""

        let url = try! createTempFile(name: "net_info.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()

        try? await Task.sleep(for: .seconds(0.5))

        // Empty FTP address should produce error state
        if case .error = coordinator.state { } else {
            XCTFail("Expected .error for empty FTP address, got \(coordinator.state)")
        }
        XCTAssertTrue(coordinator.logs.contains(where: { $0.message.contains("FTP 地址无效") }))
        cleanup(url)
    }

    // MARK: - UX Journey: MTP retries on transient error

    @MainActor
    func testMTPModeReachesErrorWithMockSession() async {
        // MockMTPSession fails with deviceNotFound — verify coordinator reaches .error
        let coordinator = InstallationCoordinator(transport: IdleMockTransport(), mtpSession: MockMTPSession())
        coordinator.transportMode = .mtp

        let url = try! createTempFile(name: "mtp_err.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()

        try? await Task.sleep(for: .seconds(0.5))

        if case .error = coordinator.state { } else {
            XCTFail("Expected .error, got \(coordinator.state)")
        }
        cleanup(url)
    }

    // MARK: - UX Journey: reset during transfer

    @MainActor
    func testResetDuringNetworkTransfer() async {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        coordinator.transportMode = .network

        let url = try! createTempFile(name: "net_reset.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()

        try? await Task.sleep(for: .seconds(0.3))

        coordinator.reset()

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(coordinator.progress.files.isEmpty)
        XCTAssertNil(coordinator.networkInfo)
        cleanup(url)
    }

    @MainActor
    func testStartInstallationSynchronouslyOccupiesBusyState() async {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        coordinator.transportMode = .dbiBackend
        let url = try! createTempFile(name: "sync_busy.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()
        // 同步占位：任务跑起来之前状态已是 busy，防双启动
        XCTAssertTrue(coordinator.state.isBusy)
        // busy 期间队列不能变
        let other = try! createTempFile(name: "sync_busy2.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([other])
        XCTAssertEqual(coordinator.progress.files.count, 1)
        try? await Task.sleep(for: .seconds(0.5))
        cleanup(url)
        cleanup(other)
    }

    @MainActor
    func testLogEntriesCappedAt2000() {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        for index in 0..<2100 {
            coordinator.log("条目 \(index)")
        }
        XCTAssertEqual(coordinator.logs.count, 2000)
        XCTAssertEqual(coordinator.logs.last?.message, "条目 2099")
    }


    @MainActor
    func testFTPCancelAutoClearsQueue() async {
        let coordinator = InstallationCoordinator(
            transport: IdleMockTransport(), ftpClient: HangingFTPClient())
        coordinator.transportMode = .network
        coordinator.ftpAddress = "192.168.1.100:5000"
        let url = try! createTempFile(name: "ftp_cancel_clear.nsp",
                                      content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()
        try? await Task.sleep(for: .seconds(0.3))
        coordinator.cancel()
        await coordinator.waitForInstallToFinish()
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(coordinator.progress.files.isEmpty, "FTP 取消自动清空队列")
        cleanup(url)
    }

    @MainActor
    func testFTPErrorKeepsQueueForRetry() async {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        coordinator.transportMode = .network
        coordinator.ftpAddress = ""
        let url = try! createTempFile(name: "ftp_error_keep.nsp",
                                      content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()
        try? await Task.sleep(for: .seconds(0.3))
        if case .error = coordinator.state {} else {
            XCTFail("Expected .error, got \(coordinator.state)")
        }
        XCTAssertEqual(coordinator.progress.files.map(\.name),
                       ["ftp_error_keep.nsp"], "失败保留队列供重试")
        cleanup(url)
    }

    // EXIT + 只探了尾部元数据一小块（覆盖率 10%）：
    // 不得报 complete，必须报未完成并保留队列。
    @MainActor
    func testDBIExitWithInsufficientCoverageReportsIncomplete() async {
        typealias Step = ScriptedSwitchTransport.Step
        let transport = ScriptedSwitchTransport(steps:
            Step.listExchange
            + Step.fileRange("probe.nsp", offset: 90, size: 10)
            + [.exit])
        let coordinator = InstallationCoordinator(
            transport: transport, reconnectPolicy: .none)
        coordinator.transportMode = .dbiBackend
        let url = try! createTempFile(
            name: "probe.nsp", content: Data(repeating: 0, count: 100))
        coordinator.queueFiles([url])
        coordinator.startInstallation()
        await coordinator.waitForInstallToFinish()

        if case .error(let message) = coordinator.state {
            XCTAssertTrue(message.contains("未完成"), message)
            XCTAssertTrue(message.contains("probe.nsp"), message)
            XCTAssertTrue(message.contains("10%"), message)
        } else {
            XCTFail("Expected .error partial, got \(coordinator.state)")
        }
        XCTAssertEqual(coordinator.progress.files.map(\.name), ["probe.nsp"],
                       "未完成保留队列供重试")
        XCTAssertEqual(transport.forceDisconnectCount, 0,
                       "正常 EXIT 不强制断开")
        cleanup(url)
    }

    // 会话异常收尾（断线且不重连）必须 forceDisconnect
    // 拆除 gadget，普通 disconnect DBI 感知不到会死等。
    @MainActor
    func testDBIAbnormalDisconnectForceDisconnects() async {
        typealias Step = ScriptedSwitchTransport.Step
        let transport = ScriptedSwitchTransport(steps:
            Step.listExchange + [.fail(.disconnected)])
        let coordinator = InstallationCoordinator(
            transport: transport, reconnectPolicy: .none)
        coordinator.transportMode = .dbiBackend
        let url = try! createTempFile(
            name: "abnormal.nsp", content: Data(repeating: 0, count: 100))
        coordinator.queueFiles([url])
        coordinator.startInstallation()
        await coordinator.waitForInstallToFinish()

        if case .error = coordinator.state {} else {
            XCTFail("Expected .error, got \(coordinator.state)")
        }
        XCTAssertEqual(transport.forceDisconnectCount, 1,
                       "异常收尾必须强制断开通知 DBI")
        cleanup(url)
    }

    // 从未连上（设备不在）不碰设备：不 forceDisconnect。
    @MainActor
    func testDBIConnectFailureDoesNotForceDisconnect() async {
        let transport = ScriptedSwitchTransport(steps: [], failingConnects: 1)
        let coordinator = InstallationCoordinator(
            transport: transport, reconnectPolicy: .none)
        coordinator.transportMode = .dbiBackend
        let url = try! createTempFile(
            name: "noconn.nsp", content: Data(repeating: 0, count: 100))
        coordinator.queueFiles([url])
        coordinator.startInstallation()
        await coordinator.waitForInstallToFinish()

        if case .error = coordinator.state {} else {
            XCTFail("Expected .error, got \(coordinator.state)")
        }
        XCTAssertEqual(transport.forceDisconnectCount, 0)
        cleanup(url)
    }

    @MainActor
    func testQueueFilesSameNameSkippedAndFolderRejected() throws {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let a = root.appendingPathComponent("a")
        let b = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = a.appendingPathComponent("update.nsp")
        let second = b.appendingPathComponent("update.nsp")
        try Data(repeating: 0, count: 10).write(to: first)
        try Data(repeating: 0, count: 10).write(to: second)
        // 同名包第二个跳过并回报，队列只一行；文件夹不入队
        let result = coordinator.queueFiles([first, second, root])
        XCTAssertEqual(result.added, [first])
        XCTAssertEqual(result.skippedNames, ["update.nsp"])
        XCTAssertEqual(coordinator.progress.files.map(\.name), ["update.nsp"])
    }

    /// 合并包已含更新：入队跳过原因明说主程序包内已
    /// 包含（不许写「已在队列中」），完成时日志再复述。
    @MainActor
    func testMergedPackageSkipReasonQueuedAndRepeatedOnComplete() async throws {
        let session = MockMTPSession()
        session.shouldSucceed = true
        let coordinator = InstallationCoordinator(
            transport: IdleMockTransport(), mtpSession: session)
        coordinator.transportMode = .mtp
        let merged = try createTempFile(
            name: "merged_skip.xci", content: Self.mergedXCIData())
        let upd = try createTempFile(
            name: "upd_skip.nsz", content: Self.updateNSZData())
        defer { cleanup(merged); cleanup(upd) }
        let result = coordinator.queueFiles([upd, merged])
        XCTAssertEqual(result.added, [merged])
        XCTAssertEqual(result.skippedItems.map(\.name), ["upd_skip.nsz"])
        XCTAssertTrue(result.skippedItems.first?.reason
            .contains("主程序包内已包含此更新") == true)
        XCTAssertFalse(result.skippedItems.first?.reason
            .contains("已在队列中") == true)
        coordinator.startInstallation()
        await coordinator.waitForInstallToFinish()
        XCTAssertEqual(coordinator.state, .complete)
        let messages = coordinator.logs.map(\.message)
        let completeIndex = try XCTUnwrap(messages.firstIndex {
            $0.contains("安装完成")
        })
        XCTAssertTrue(messages[completeIndex...].contains {
            $0.contains("upd_skip.nsz")
                && $0.contains("主程序包内已包含此更新")
        }, "完成时须再逐项写清跳过原因")
    }

    // MARK: - Helpers

    private static func pfs0Data(names: [String]) -> Data {
        var strings = Data()
        var offsets: [Int] = []
        for name in names {
            offsets.append(strings.count)
            strings.append(Data(name.utf8)); strings.append(0)
        }
        var data = Data("PFS0".utf8)
        func le32(_ v: UInt32) { for i in 0..<4 { data.append(UInt8((v >> (8 * i)) & 0xff)) } }
        func le64(_ v: UInt64) { for i in 0..<8 { data.append(UInt8((v >> (8 * i)) & 0xff)) } }
        le32(UInt32(names.count)); le32(UInt32(strings.count)); le32(0)
        var offset: UInt64 = 0
        for index in names.indices {
            le64(offset); le64(16); le32(UInt32(offsets[index])); le32(0)
            offset += 16
        }
        data.append(strings)
        data.append(Data(count: names.count * 16))
        return data
    }

    private static func hfs0Data(entries: [(String, Int)]) -> Data {
        var strings = Data()
        var offsets: [Int] = []
        for (name, _) in entries {
            offsets.append(strings.count)
            strings.append(Data(name.utf8)); strings.append(0)
        }
        var data = Data("HFS0".utf8)
        func le32(_ v: UInt32) { for i in 0..<4 { data.append(UInt8((v >> (8 * i)) & 0xff)) } }
        func le64(_ v: UInt64) { for i in 0..<8 { data.append(UInt8((v >> (8 * i)) & 0xff)) } }
        le32(UInt32(entries.count)); le32(UInt32(strings.count)); le32(0)
        var offset: UInt64 = 0
        for (index, entry) in entries.enumerated() {
            le64(offset); le64(UInt64(entry.1))
            le32(UInt32(offsets[index])); le32(0)
            data.append(Data(count: 40))
            offset += UInt64(entry.1)
        }
        data.append(strings)
        return data
    }

    private static func mergedXCIData() -> Data {
        let secure = hfs0Data(entries: [
            ("aaaa.nca", 16),
            ("010061701db380000000000000000011.tik", 16),
            ("010061701db388000000000000000011.tik", 16),
        ]) + Data(count: 48)
        let root = hfs0Data(entries: [("secure", secure.count)])
        var header = Data(count: 0x200)
        header.replaceSubrange(0x100..<0x104, with: Data("HEAD".utf8))
        for i in 0..<8 {
            header[0x130 + i] = UInt8((UInt64(0x200) >> (8 * i)) & 0xff)
        }
        return header + root + secure
    }

    private static func updateNSZData() -> Data {
        pfs0Data(names: ["010061701db388000000000000000011.tik"])
    }

    private func createTempFile(name: String, content: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try content.write(to: url)
        return url
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Private mock for MTP tests (minimal, just enough for coordinator)

private final class MockMTPDevice: MTPDeviceProtocol, @unchecked Sendable {
    func detectDevices() async throws -> [MTPRawDevice] { throw MTPError.deviceNotFound }
    func open(device: MTPRawDevice) async throws {}
    func close() async {}
    func getStorages() async throws -> [MTPStorage] { [] }
    func getFolders(storageId: UInt32) async throws -> [MTPFolder] { [] }
    func sendFile(localPath: String, fileName: String, fileSize: UInt64,
                  parentFolderId: UInt32, storageId: UInt32,
                  progress: @escaping @Sendable (UInt64, UInt64) -> Bool) async throws {}
}

/// Mock MTP session that never prompts for password — fails immediately.
private final class MockMTPSession: MTPSessionProtocol, @unchecked Sendable {
    var shouldSucceed = false

    func install(
        files: [PrivilegedMTPSession.FileToInstall],
        targetStorageID: UInt32?,
        onProgress: @escaping @Sendable (String, UInt64, UInt64) -> Void,
        onLog: @escaping @Sendable (String) -> Void
    ) async throws {
        onLog("Mock MTP session")
        if shouldSucceed {
            for file in files {
                onProgress(file.name, file.size, file.size)
            }
        } else {
            throw IOUSBHostError.deviceNotFound
        }
    }
}

/// MTP device that fails N times then succeeds — for testing retry behavior.
private final class RetryableMockMTPDevice: MTPDeviceProtocol, @unchecked Sendable {
    private var failCount: Int
    private var callCount = 0

    init(failCount: Int) { self.failCount = failCount }

    func detectDevices() async throws -> [MTPRawDevice] {
        callCount += 1
        if callCount <= failCount {
            throw MTPError.transferFailed("transient")
        }
        return [MTPRawDevice(busNumber: 1, deviceNumber: 2, vendorId: NintendoSwitchUSB.vendorID, productId: NintendoSwitchUSB.mtpProductID)]
    }

    func open(device: MTPRawDevice) async throws {}
    func close() async {}

    func getStorages() async throws -> [MTPStorage] {
        [MTPStorage(id: 1, description: "SD", freeSpaceInBytes: 32_000_000_000, maxCapacity: 64_000_000_000)]
    }

    func getFolders(storageId: UInt32) async throws -> [MTPFolder] {
        [MTPFolder(id: 10, parentId: 0, storageId: 1, name: "MicroSD Install")]
    }

    func sendFile(localPath: String, fileName: String, fileSize: UInt64,
                  parentFolderId: UInt32, storageId: UInt32,
                  progress: @escaping @Sendable (UInt64, UInt64) -> Bool) async throws {
        _ = progress(fileSize, fileSize)
    }
}
