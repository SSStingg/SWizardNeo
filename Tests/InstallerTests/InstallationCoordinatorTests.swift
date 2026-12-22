import XCTest
@testable import Installer
@testable import DBIProtocol
@testable import USBTransport
@testable import MTPTransport
@testable import NativeMTPTransport
import NetworkTransport

// MARK: - Simple mock transport for coordinator tests

private final class IdleMockTransport: TransportProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var connects = 0
    private var disconnects = 0
    var connectCount: Int { lock.withLock { connects } }
    var disconnectCount: Int { lock.withLock { disconnects } }
    func connect() async throws { lock.withLock { connects += 1 } }
    func disconnect() async throws { lock.withLock { disconnects += 1 } }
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
/// 记录已开始/已观察到取消，测试据此确认「正在上传」
/// 前置条件真的成立，而不是连接先失败了还假通过（08-9）。
private final class HangingFTPClient: FTPUploadClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var uploads = 0
    private var startedFiles: [String] = []
    private var cancellationObserved = false
    var uploadCalls: Int { lock.withLock { uploads } }
    var startedFileNames: [String] { lock.withLock { startedFiles } }
    var sawCancellation: Bool { lock.withLock { cancellationObserved } }

    func upload(file: URL, to connection: FTPConnectionInfo,
                onProgress: @escaping @Sendable (UInt64) -> Void,
                onLog: @escaping @Sendable (String) -> Void) async throws {
        lock.withLock {
            uploads += 1
            startedFiles.append(file.lastPathComponent)
        }
        onProgress(1)
        do {
            while true {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(20))
            }
        } catch is CancellationError {
            lock.withLock { cancellationObserved = true }
            throw CancellationError()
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
        let transport = IdleMockTransport()
        let coordinator = InstallationCoordinator(transport: transport)
        coordinator.transportMode = .dbiBackend

        let url = try! createTempFile(name: "guard_idle.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()

        // 同步占位后立刻第二次启动（同一 MainActor 回合，
        // 第一个任务还没机会跑完）：busy 拦截必须是行为
        // 断言——状态不变、只连一次、只起一轮（08-10）。
        // 旧测试保存 stateBefore 后从不断言，双启动也过。
        let stateBefore = coordinator.state
        XCTAssertTrue(stateBefore.isBusy)
        coordinator.startInstallation() // should be no-op
        XCTAssertEqual(coordinator.state, stateBefore,
                       "第二次启动不得重启状态机")
        coordinator.startInstallation()
        XCTAssertEqual(coordinator.state, stateBefore)

        await coordinator.waitForInstallToFinish()
        XCTAssertEqual(transport.connectCount, 1,
                       "双启动只许真正连接一次")
        XCTAssertEqual(
            coordinator.logs.filter {
                $0.message.contains("正在连接 Switch（DBIbackend）")
            }.count, 1, "只许起一轮安装任务")
        // EXIT 零 chunk 报未安装，队列保留且只有一行。
        XCTAssertEqual(coordinator.progress.files.map(\.name),
                       ["guard_idle.nsp"])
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
            XCTAssertTrue(message.contains("完整高内存模式（Title Mode）"), message)
            XCTAssertTrue(message.contains("按住 R"), message)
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

        // 03-8：首次连接失败先走三次重连，耗尽后才报错。
        var sawReconnecting = false
        for _ in 0..<200 {
            if case .reconnecting = coordinator.state {
                sawReconnecting = true
            }
            if case .error = coordinator.state { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(sawReconnecting, "首次连接失败应先重连")
        if case .error = coordinator.state { } else {
            XCTFail("Expected .error after reconnects, got \(coordinator.state)")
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
        // 先确认读真的挂起在等 Switch（08-6）：mock 的空闲
        // 读不响应 Task 协作取消，与真机 USB 阻塞读一致。
        await waitUntil("空闲读挂起") { transport.hasBlockedRead }

        coordinator.cancel()

        XCTAssertTrue(coordinator.isCancelling)
        XCTAssertTrue(coordinator.logs.contains(where: { $0.message.contains("正在取消安装") }))
        // 取消标志/协议中止本身解不开阻塞读：看门狗到期前
        // 读仍挂起、任务仍 busy、还没强制断开。旧 mock 用
        // 可取消的 sleep 冒充空闲读，这一步根本区分不了。
        try? await Task.sleep(for: .seconds(0.3))
        XCTAssertTrue(transport.hasBlockedRead,
                      "协作取消不得解除阻塞读")
        XCTAssertTrue(coordinator.state.isBusy)
        XCTAssertEqual(transport.forceDisconnectCount, 0)
        XCTAssertEqual(transport.blockedReadReleasedByForceCount, 0)

        // 看门狗（6 秒）强制断开后阻塞读才解除、任务收尾；
        // forceDisconnect 若只是计数不解除读，这里超时失败
        // 而不是无限挂住整套测试。
        await waitUntil("强制断开解除阻塞读并收尾", timeout: .seconds(12)) {
            coordinator.state == .idle && !coordinator.isCancelling
        }
        await coordinator.waitForInstallToFinish()
        // Switch 无新请求时看门狗强制断开 USB 通知，普通断开它感知不到
        XCTAssertEqual(transport.forceDisconnectCount, 1)
        XCTAssertEqual(transport.blockedReadReleasedByForceCount, 1,
                       "阻塞读必须由 forceDisconnect 解除")
        XCTAssertFalse(transport.hasBlockedRead)
        XCTAssertTrue(transport.protocolViolations.isEmpty,
                      "\(transport.protocolViolations)")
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
        // 必须先建立「正在上传」前置条件（08-9）：有效 FTP
        // 地址 + 挂起的上传客户端，确认 upload 已进入执行、
        // 状态 transferring 后才 reset。旧测试没设地址，
        // 连接先失败进 error 后 reset 也能假通过。
        let ftp = HangingFTPClient()
        let coordinator = InstallationCoordinator(
            transport: IdleMockTransport(), ftpClient: ftp)
        coordinator.transportMode = .network
        coordinator.ftpAddress = "192.168.1.100:5000"

        let url = try! createTempFile(name: "net_reset.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()

        await waitUntil("FTP 上传已开始") {
            ftp.uploadCalls == 1 && coordinator.state == .transferring
        }
        XCTAssertEqual(ftp.startedFileNames, ["net_reset.nsp"])
        XCTAssertTrue(coordinator.state.isBusy)
        XCTAssertFalse(ftp.sawCancellation)

        coordinator.reset()

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(coordinator.progress.files.isEmpty)
        XCTAssertNil(coordinator.networkInfo)
        // reset 必须真的取消正在跑的上传任务，不只是清界面。
        await waitUntil("上传任务观察到取消") { ftp.sawCancellation }
        // 迟到回调/旧任务收尾不得把状态改回去。
        try? await Task.sleep(for: .seconds(0.3))
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(coordinator.progress.files.isEmpty)
        XCTAssertTrue(coordinator.logs.isEmpty)
        XCTAssertEqual(ftp.uploadCalls, 1)
        cleanup(url)
    }

    @MainActor
    func testStartInstallationSynchronouslyOccupiesBusyState() async {
        let transport = IdleMockTransport()
        let coordinator = InstallationCoordinator(transport: transport)
        coordinator.transportMode = .dbiBackend
        let url = try! createTempFile(name: "sync_busy.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()
        // 同步占位：任务跑起来之前状态已是 busy，防双启动
        XCTAssertTrue(coordinator.state.isBusy)
        let busyState = coordinator.state
        // busy 期间第二次启动必须是 no-op（行为断言，
        // 不只是看 isBusy 标志）。
        coordinator.startInstallation()
        XCTAssertEqual(coordinator.state, busyState)
        // busy 期间队列不能变
        let other = try! createTempFile(name: "sync_busy2.nsp", content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([other])
        XCTAssertEqual(coordinator.progress.files.count, 1)
        await coordinator.waitForInstallToFinish()
        XCTAssertEqual(transport.connectCount, 1,
                       "双启动只许真正连接一次")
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
        let ftp = HangingFTPClient()
        let coordinator = InstallationCoordinator(
            transport: IdleMockTransport(), ftpClient: ftp)
        coordinator.transportMode = .network
        coordinator.ftpAddress = "192.168.1.100:5000"
        let url = try! createTempFile(name: "ftp_cancel_clear.nsp",
                                      content: Data(repeating: 0, count: 10))
        coordinator.queueFiles([url])
        coordinator.startInstallation()
        await waitUntil("FTP 上传已开始") {
            ftp.uploadCalls == 1 && coordinator.state == .transferring
        }
        coordinator.cancel()
        await waitUntil("上传任务观察到取消") { ftp.sawCancellation }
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

    // 重复请求同一区间（08-3）：100 字节文件连读两次
    // [0,50) 后 EXIT，累计发送 100 字节但实际覆盖只有
    // 50%。按累计字节判完成会误报 complete 并清队列；
    // 必须按区间并集报未完成 50%、保留队列、进度停 50。
    @MainActor
    func testDBIDuplicateRangeReadsDoNotCountAsFullCoverage() async {
        typealias Step = ScriptedSwitchTransport.Step
        let transport = ScriptedSwitchTransport(steps:
            Step.listExchange
            + Step.fileRange("dup_range.nsp", offset: 0, size: 50)
            + Step.fileRange("dup_range.nsp", offset: 0, size: 50)
            + [.exit])
        let coordinator = InstallationCoordinator(
            transport: transport, reconnectPolicy: .none)
        coordinator.transportMode = .dbiBackend
        let url = try! createTempFile(
            name: "dup_range.nsp", content: Data(repeating: 0xAB, count: 100))
        coordinator.queueFiles([url])
        coordinator.startInstallation()
        await coordinator.waitForInstallToFinish()

        if case .error(let message) = coordinator.state {
            XCTAssertTrue(message.contains("未完成"), message)
            XCTAssertTrue(message.contains("dup_range.nsp"), message)
            XCTAssertTrue(message.contains("50%"), message)
        } else {
            XCTFail("重复读同一半文件不得判完成，实际 \(coordinator.state)")
        }
        XCTAssertEqual(coordinator.progress.files.map(\.name),
                       ["dup_range.nsp"], "未完成保留队列供重试")
        // 进度回调走 MainActor 任务队列，等其排空再断言
        // 最终值（累计算法此时会涨到 100）。
        try? await Task.sleep(for: .seconds(0.3))
        XCTAssertEqual(coordinator.progress.files.first?.transferredBytes, 50,
                       "进度按区间并集，不按累计发送字节")
        XCTAssertEqual(coordinator.progress.files.first?.fraction, 0.5)
        XCTAssertTrue(transport.protocolViolations.isEmpty,
                      "\(transport.protocolViolations)")
        cleanup(url)
    }

    // 多文件部分未请求（08-4）：A 完整读完、B 完全没被
    // 请求就 EXIT。完成判定必须覆盖全部入队文件，不能只
    // 看被请求过的——B 报未安装、整单部分完成、队列保留，
    // A 标记完成、B 进度为 0。
    @MainActor
    func testDBIMultiFilePartiallyUnrequestedExitReportsPartial() async throws {
        typealias Step = ScriptedSwitchTransport.Step
        let transport = ScriptedSwitchTransport(steps:
            Step.listExchange
            + Step.fileRange("part_a.nsp", offset: 0, size: 64)
            + [.exit])
        let coordinator = InstallationCoordinator(
            transport: transport, reconnectPolicy: .none)
        coordinator.transportMode = .dbiBackend
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("part_a.nsp")
        let b = root.appendingPathComponent("part_b.nsp")
        try Data(repeating: 0xAA, count: 64).write(to: a)
        try Data(repeating: 0xBB, count: 64).write(to: b)
        coordinator.queueFiles([a, b])
        coordinator.startInstallation()
        await coordinator.waitForInstallToFinish()

        if case .error(let message) = coordinator.state {
            XCTAssertTrue(message.contains("部分完成"), message)
            XCTAssertTrue(message.contains("1/2"), message)
            XCTAssertTrue(message.contains("未安装"), message)
            XCTAssertTrue(message.contains("part_b.nsp"), message)
        } else {
            XCTFail("B 未被请求不得判整单完成，实际 \(coordinator.state)")
        }
        XCTAssertEqual(coordinator.progress.files.map(\.name),
                       ["part_a.nsp", "part_b.nsp"],
                       "部分完成保留队列，B 不得从待重试队列消失")
        let progressA = coordinator.progress.files.first {
            $0.name == "part_a.nsp"
        }
        let progressB = coordinator.progress.files.first {
            $0.name == "part_b.nsp"
        }
        XCTAssertEqual(progressA?.transferredBytes, 64)
        XCTAssertTrue(progressA?.isComplete ?? false)
        XCTAssertEqual(progressB?.transferredBytes, 0)
        XCTAssertFalse(progressB?.isComplete ?? true)
        XCTAssertTrue(transport.protocolViolations.isEmpty,
                      "\(transport.protocolViolations)")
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
    func testQueueFilesSameNameSkippedAndFolderRejected() async throws {
        // 真同名、内容不同（08-8）：界面保留第一个，DBI
        // 会话实际发出的也必须是第一个的字节，不能文件
        // 服务层悄悄注册了第二个。旧测试两文件内容相同
        // 且不跑会话，根本区分不了。
        typealias Step = ScriptedSwitchTransport.Step
        let transport = ScriptedSwitchTransport(steps:
            Step.listExchange
            + Step.fileRange("update.nsp", offset: 0, size: 64)
            + [.exit])
        let coordinator = InstallationCoordinator(
            transport: transport, reconnectPolicy: .none)
        coordinator.transportMode = .dbiBackend
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let a = root.appendingPathComponent("a")
        let b = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = a.appendingPathComponent("update.nsp")
        let second = b.appendingPathComponent("update.nsp")
        let firstContent = Data(repeating: 0xAA, count: 64)
        let secondContent = Data(repeating: 0xBB, count: 64)
        try firstContent.write(to: first)
        try secondContent.write(to: second)
        // 同名包第二个跳过并回报，队列只一行；文件夹不
        // 入队，非同名拒绝同样进 skippedNames 回报，
        // 不能无声丢弃。
        let result = coordinator.queueFiles([first, second, root])
        XCTAssertEqual(result.added, [first])
        XCTAssertEqual(result.skippedNames,
                       ["update.nsp", root.lastPathComponent])
        XCTAssertEqual(coordinator.progress.files.map(\.name), ["update.nsp"])

        coordinator.startInstallation()
        await coordinator.waitForInstallToFinish()

        XCTAssertEqual(coordinator.state, .complete)
        XCTAssertTrue(transport.writtenData.contains(firstContent),
                      "实际发送的必须是队列保留的第一个文件")
        XCTAssertFalse(transport.writtenData.contains(secondContent),
                       "被跳过的同名第二个文件不得被发送")
        XCTAssertTrue(transport.protocolViolations.isEmpty,
                      "\(transport.protocolViolations)")
    }

    @MainActor
    func testQueueFilesNonPackageAndMissingReportedSkipped() throws {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let readme = root.appendingPathComponent("readme.txt")
        try Data(repeating: 0, count: 10).write(to: readme)
        let missing = root.appendingPathComponent("missing.nsp")

        let result = coordinator.queueFiles([readme, missing])

        XCTAssertTrue(result.added.isEmpty)
        XCTAssertEqual(result.skippedNames, ["readme.txt", "missing.nsp"])
        XCTAssertTrue(coordinator.progress.files.isEmpty)
    }

    // 队列本体→更新→DLC：XCI 最前、无标记本体其次、
    // [UPD]/800 更新再后、DLC 最后；分批拖入也整队
    // 重排，后拖的本体排到先拖的 DLC 前面。只排序，
    // 疑似重复包不预跳、照样入队。
    @MainActor
    func testQueueFilesOrdersBaseUpdateDLC() throws {
        let coordinator = InstallationCoordinator(transport: IdleMockTransport())
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try Data(repeating: 0, count: 10).write(to: url)
            return url
        }
        let dlc = try make("Game [0100000000001001][DLC].nsp")
        let update = try make("Game [0100000000001800][UPD].nsz")
        let baseNSP = try make("Game [0100000000001000].nsp")
        let baseXCI = try make("Game.xci")

        let first = coordinator.queueFiles([dlc, update])
        XCTAssertEqual(first.added.map(\.lastPathComponent),
                       [update.lastPathComponent, dlc.lastPathComponent])
        let second = coordinator.queueFiles([baseNSP, baseXCI])
        XCTAssertEqual(second.added.map(\.lastPathComponent),
                       [baseXCI.lastPathComponent, baseNSP.lastPathComponent])
        XCTAssertEqual(coordinator.progress.files.map(\.name), [
            baseXCI.lastPathComponent,
            baseNSP.lastPathComponent,
            update.lastPathComponent,
            dlc.lastPathComponent,
        ])
    }

    func testInstallOrderRankByFileName() {
        XCTAssertEqual(
            InstallationCoordinator.installOrderRank(fileName: "Game.xci"), 0)
        XCTAssertEqual(
            InstallationCoordinator.installOrderRank(fileName: "Game.XCZ"), 0)
        XCTAssertEqual(
            InstallationCoordinator.installOrderRank(
                fileName: "Game [0100000000001000].nsp"), 1)
        XCTAssertEqual(
            InstallationCoordinator.installOrderRank(
                fileName: "Game [UPD].nsz"), 2)
        XCTAssertEqual(
            InstallationCoordinator.installOrderRank(
                fileName: "Game [0100000000001800].nsz"), 2)
        XCTAssertEqual(
            InstallationCoordinator.installOrderRank(
                fileName: "Game [DLC].nsp"), 3)
        XCTAssertEqual(
            InstallationCoordinator.installOrderRank(
                fileName: "Game [0100000000001002].nsp"), 3)
    }

    // MARK: - Helpers

    /// 轮询等条件成立，超时明确失败（不无限挂住测试套）。
    @MainActor
    private func waitUntil(
        _ label: String,
        timeout: Duration = .seconds(3),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else {
                XCTFail("等待超时：\(label)", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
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
