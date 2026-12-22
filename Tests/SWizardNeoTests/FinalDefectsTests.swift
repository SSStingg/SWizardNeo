import XCTest
@testable import SWizardNeo
@testable import Installer
@testable import NetworkTransport
import NativeMTPTransport
import DBIProtocol
import USBTransport

/// 01-2/02-7/03-8/04-7/04-9/05-3/05-5/05-6/05-7/05-9/05-10/
/// 05-11/06-1 终局缺陷回归测试。自带 mock，不依赖其他测试文件。
@MainActor
final class FinalDefectsTests: XCTestCase {

    // MARK: - helpers

    private func waitUntil(timeout: Duration = .seconds(5),
                           _ condition: () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            if clock.now >= deadline {
                XCTFail("等待条件超时")
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("final-defects-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeTempFile(in dir: URL, name: String,
                              bytes: Int = 16) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(repeating: 0x41, count: bytes).write(to: url)
        return url
    }

    private func makeMTPState()
        -> (MTPFileManagerState, FinalDefectsMockDaemon) {
        let daemon = FinalDefectsMockDaemon()
        let state = MTPFileManagerState(
            daemon: daemon,
            preferences: FinalDefectsPreferences(),
            devicePresenceCheck: { true })
        return (state, daemon)
    }

    // MARK: - 01-2 会话重开

    func testSessionReopenedDiscardsQueuedBatchAndRestoresListing() async throws {
        let (state, daemon) = makeMTPState()
        await state.connect()
        XCTAssertEqual(state.phase, .connected)
        XCTAssertTrue(state.items.contains { $0.name == "atmosphere" })

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try makeTempFile(in: dir, name: "first.txt")
        let second = try makeTempFile(in: dir, name: "second.txt")

        daemon.hangUploads = true
        let firstTask = Task { await state.upload(urls: [first]) }
        await waitUntil { daemon.uploads.count == 1 }
        // 第二批排队（当前批未结束）
        await state.upload(urls: [second])
        XCTAssertEqual(state.uploadQueue.count, 2)

        let epochBefore = state.sessionEpoch
        // 守护重开会话：先通知状态层，再以 CANCELLED 结束当前请求
        daemon.onSessionReopened?()
        daemon.cancelCurrent()
        await firstTask.value
        await waitUntil {
            state.uploadQueue.allSatisfy {
                $0.status == .cancelled || $0.status == .failed
            } && state.items.contains { $0.name == "atmosphere" }
                && state.errorMessage != nil
        }

        XCTAssertEqual(state.sessionEpoch, epochBefore + 1)
        // 排队批作废标失败，绝不拿旧 parentID 续传
        XCTAssertEqual(daemon.uploads.map(\.name), ["first.txt"])
        XCTAssertEqual(
            state.uploadQueue.first { $0.name == "second.txt" }?.status,
            .failed)
        // 目录已按路径重新解析刷新，作废提示保留
        XCTAssertTrue(state.items.contains { $0.name == "atmosphere" })
        XCTAssertNotNil(state.errorMessage)
        XCTAssertEqual(state.phase, .connected)
    }

    func testUploadSnapshotRejectedAfterSessionReopen() async throws {
        let (state, daemon) = makeMTPState()
        await state.connect()
        let target = try XCTUnwrap(state.uploadTargetSnapshot())
        daemon.onSessionReopened?()
        await waitUntil { state.sessionEpoch > target.sessionEpoch }
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try makeTempFile(in: dir, name: "stale.txt")
        await state.upload(urls: [file], target: target)
        XCTAssertTrue(daemon.uploads.isEmpty)
        XCTAssertNotNil(state.errorMessage)
    }

    // MARK: - 06-1 落点快照

    func testUploadTargetSnapshotSurvivesNavigation() async throws {
        let (state, daemon) = makeMTPState()
        await state.connect()
        let atmosphere = try XCTUnwrap(
            state.items.first { $0.name == "atmosphere" })
        await state.navigate(into: atmosphere)
        XCTAssertEqual(state.currentPathNames, ["atmosphere"])
        let target = try XCTUnwrap(state.uploadTargetSnapshot())
        // 松手后导航回根目录，目标仍是 atmosphere
        await state.navigateToBreadcrumb(index: nil)
        XCTAssertEqual(state.currentPathNames, [])
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try makeTempFile(in: dir, name: "snap.txt")
        await state.upload(urls: [file], target: target)
        XCTAssertEqual(daemon.uploads.map(\.name), ["snap.txt"])
        XCTAssertEqual(daemon.uploads.first?.parentID, atmosphere.id)
    }

    func testHekateDropDestinationSnapshotSurvivesNavigation() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(
            at: sub, withIntermediateDirectories: true)
        let state = HekateUSBState(
            preferences: FinalDefectsPreferences())
        state.adoptVolume(url: root, name: "SWITCH SD")
        await waitUntil { state.items.contains { $0.name == "sub" } }
        let subItem = try XCTUnwrap(state.items.first { $0.name == "sub" })
        state.navigate(into: subItem)
        await waitUntil { state.currentURL?.lastPathComponent == "sub" }
        let destination = try XCTUnwrap(state.dropDestinationSnapshot())
        state.goUp()
        await waitUntil { state.currentURL?.lastPathComponent == root.lastPathComponent }

        let sourceDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let file = try makeTempFile(in: sourceDir, name: "drop.txt")
        await state.upload(urls: [file], toDestination: destination)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: sub.appendingPathComponent("drop.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("drop.txt").path))
    }

    // MARK: - 复查1 suspend 保留批 vs 会话重开

    /// suspend 打断取消当前批时守护进程重开会话：根目录排队批
    /// 必须保留待恢复复验续传（双空身份靠可信标记放行，
    /// 标记被撤销则恢复必作废），锁定子目录的批仍作废，
    /// 日志不许一边说保留一边说整批作废重拖。
    func testSuspendSessionReopenRetainsRootQueuedBatch() async throws {
        let daemon = FinalDefectsMockDaemon()
        // 双空身份：序列号/卷标/容量均未报告，恢复复验只认
        // 同守护进程 suspend 可信标记。
        daemon.serialNumber = ""
        daemon.volumeIdentifier = ""
        daemon.capacity = 0
        let logBox = FinalDefectsLogBox()
        let state = MTPFileManagerState(
            daemon: daemon,
            preferences: FinalDefectsPreferences(),
            devicePresenceCheck: { true },
            logHandler: { message, _ in logBox.lines.append(message) })
        await state.connect()
        XCTAssertEqual(state.phase, .connected)
        let atmosphere = try XCTUnwrap(
            state.items.first { $0.name == "atmosphere" })

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try makeTempFile(in: dir, name: "first.txt")
        let second = try makeTempFile(in: dir, name: "second.txt")
        let third = try makeTempFile(in: dir, name: "third.txt")

        daemon.hangUploads = true
        let firstTask = Task { await state.upload(urls: [first]) }
        await waitUntil { daemon.uploads.count == 1 }
        await state.upload(urls: [second]) // 根目录排队批
        await state.upload(urls: [third], toFolder: atmosphere) // 子目录批
        XCTAssertEqual(state.uploadQueue.count, 3)

        let epochBefore = state.sessionEpoch
        // 取消当前批时守护进程先重开会话再回 CANCELLED；
        // suspend 挂起在 daemon.suspend，期间断言保留状态。
        daemon.reopenSessionOnCancel = true
        daemon.hangSuspend = true
        let suspendTask = Task { await state.suspendForInstall() }
        await waitUntil { daemon.suspendEntered }
        await firstTask.value

        XCTAssertEqual(state.sessionEpoch, epochBefore + 1)
        XCTAssertEqual(
            state.uploadQueue.first { $0.name == "first.txt" }?.status,
            .cancelled)
        XCTAssertEqual(
            state.uploadQueue.first { $0.name == "second.txt" }?.status,
            .waiting, "suspend 保留的根目录批不许被会话重开作废")
        XCTAssertEqual(
            state.uploadQueue.first { $0.name == "third.txt" }?.status,
            .failed, "锁定子目录的批仍作废")
        XCTAssertTrue(logBox.lines.contains {
            $0.contains("根目录排队上传保留")
        }, "日志须明说根目录批保留：\(logBox.lines)")
        XCTAssertFalse(logBox.lines.contains {
            $0.contains("排队上传已作废，请确认目录刷新后重新拖放")
        }, "日志不许与保留承诺自相矛盾：\(logBox.lines)")

        daemon.releaseSuspend()
        await suspendTask.value
        XCTAssertEqual(state.phase, .suspended)
        XCTAssertEqual(
            state.uploadQueue.first { $0.name == "second.txt" }?.status,
            .waiting)

        // 恢复连接（同守护进程 resume）：复验通过自动续传
        daemon.hangUploads = false
        await state.connect()
        await waitUntil {
            state.uploadQueue.first { $0.name == "second.txt" }?.status
                == .done
        }
        XCTAssertEqual(daemon.uploads.map(\.name),
                       ["first.txt", "second.txt"])
        XCTAssertEqual(state.phase, .connected)
    }

    // MARK: - 复查2 DBI 收尾先断开再发布状态

    /// EXIT 全覆盖判 complete 前必须先 disconnect：断开未
    /// 完成时状态仍 busy，用户排队/重启被挡，尾随 disconnect
    /// 不可能迟到打断新连接。
    func testDBICompletePublishesAfterDisconnect() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try makeTempFile(in: dir, name: "game.nsp", bytes: 100)
        let transport = FinalDefectsTransport(
            reads: Self.dbiFileRangeReads(fileName: "game.nsp", size: 100))
        transport.hangDisconnect = true
        let coordinator = InstallationCoordinator(
            transport: transport,
            reconnectPolicy: ReconnectPolicy(maxAttempts: 3, baseDelay: 0))
        coordinator.transportMode = .dbiBackend
        coordinator.queueFiles([file])
        coordinator.startInstallation()
        await waitUntil { transport.disconnectEntered }
        XCTAssertTrue(coordinator.state.isBusy,
                      "disconnect 未完成不许先发布 complete")
        XCTAssertNotEqual(coordinator.state, .complete)
        XCTAssertTrue(coordinator.queueFiles([file]).busy,
                      "断开期间不许入队新装")
        transport.releaseDisconnect()
        await waitUntil { !coordinator.state.isBusy }
        XCTAssertEqual(coordinator.state, .complete)
        XCTAssertEqual(transport.disconnectCount, 1)
    }

    /// 会话协议错误判 error 前同样先 disconnect：断开未完成
    /// 时不许先发布 error 让用户重试、尾随断开打新连接。
    func testDBIErrorPublishesAfterDisconnect() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try makeTempFile(in: dir, name: "game.nsp", bytes: 100)
        let transport = FinalDefectsTransport(
            reads: [Data(repeating: 0x58, count: 16)]) // 坏 magic
        transport.hangDisconnect = true
        let coordinator = InstallationCoordinator(
            transport: transport,
            reconnectPolicy: ReconnectPolicy(maxAttempts: 3, baseDelay: 0))
        coordinator.transportMode = .dbiBackend
        coordinator.queueFiles([file])
        coordinator.startInstallation()
        await waitUntil { transport.disconnectEntered }
        XCTAssertTrue(coordinator.state.isBusy,
                      "disconnect 未完成不许先发布 error")
        transport.releaseDisconnect()
        await waitUntil { !coordinator.state.isBusy }
        if case .error = coordinator.state {} else {
            XCTFail("应以 error 收尾，实际 \(coordinator.state)")
        }
        XCTAssertEqual(transport.disconnectCount, 1)
    }

    /// FILE_RANGE 全文件请求 + EXIT 的读序列（载荷小端手工拼，
    /// appendLittleEndian 是 DBIProtocol 内部方法）。
    private static func dbiFileRangeReads(fileName: String,
                                          size: UInt32) -> [Data] {
        var payload = Data()
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { payload.append(contentsOf: $0) }
        }
        let nameData = Data(fileName.utf8)
        appendLE(size)
        appendLE(UInt64(0))
        appendLE(UInt32(nameData.count))
        payload.append(nameData)
        return [
            DBIHeader(commandType: .request, commandID: .fileRange,
                      dataSize: UInt32(payload.count)).encoded(),
            payload,
            DBIHeader(commandType: .ack, commandID: .fileRange,
                      dataSize: 0).encoded(),
            DBIHeader(commandType: .request, commandID: .exit,
                      dataSize: 0).encoded(),
        ]
    }

    // MARK: - 02-7 suspend 守卫

    func testSuspendGuardsNavigationAndDelete() async throws {
        let (state, daemon) = makeMTPState()
        await state.connect()
        daemon.hangSuspend = true
        let suspendTask = Task { await state.suspendForInstall() }
        await waitUntil { daemon.suspendEntered }

        let atmosphere = try XCTUnwrap(
            state.items.first { $0.name == "atmosphere" })
        await state.navigate(into: atmosphere)
        XCTAssertEqual(state.currentPathNames, [],
                       "suspend 进行中导航必须被挡")
        await state.requestDelete(items: [atmosphere])
        XCTAssertNil(state.deletePrompt,
                     "suspend 进行中删除必须被挡")
        XCTAssertFalse(state.canDeleteSelection)

        daemon.releaseSuspend()
        await suspendTask.value
        XCTAssertEqual(state.phase, .suspended)
    }

    // MARK: - 04-7 FTP 符号链接分母

    func testResolvedFileSizeFollowsSymlink() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = try makeTempFile(in: dir, name: "real.nsp",
                                      bytes: 100_000)
        let link = dir.appendingPathComponent("link.nsp")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: target)
        XCTAssertEqual(InstallationCoordinator.resolvedFileSize(link),
                       100_000)
    }

    func testFTPProgressDenominatorUsesResolvedTargetSize() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = try makeTempFile(in: dir, name: "real.nsp",
                                      bytes: 100_000)
        let link = dir.appendingPathComponent("link.nsp")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: target)
        let coordinator = InstallationCoordinator(
            transport: FinalDefectsTransport(),
            ftpClient: FinalDefectsFTPClient(),
            reconnectPolicy: ReconnectPolicy(maxAttempts: 3, baseDelay: 0))
        coordinator.transportMode = .network
        coordinator.ftpAddress = "192.168.1.2:5000"
        coordinator.queueFiles([link])
        coordinator.startInstallation()
        // 启动当刻同步校准分母：必须是目标大小，不是链接大小
        XCTAssertEqual(coordinator.progress.files.first?.totalBytes,
                       100_000)
        await waitUntil { !coordinator.state.isBusy }
    }

    // MARK: - 03-8 DBI 首次 connect 重连

    func testFirstConnectFailureRetriesWithinBudget() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try makeTempFile(in: dir, name: "game.nsp", bytes: 100)
        let transport = FinalDefectsTransport(
            connectFailures: 2,
            reads: [DBIHeader(commandType: .request, commandID: .exit,
                              dataSize: 0).encoded()])
        let coordinator = InstallationCoordinator(
            transport: transport,
            reconnectPolicy: ReconnectPolicy(maxAttempts: 3, baseDelay: 0))
        coordinator.transportMode = .dbiBackend
        coordinator.queueFiles([file])
        coordinator.startInstallation()
        await waitUntil { !coordinator.state.isBusy }
        XCTAssertEqual(transport.connectCount, 3,
                       "首次失败两次后第三次连上")
    }

    func testFirstConnectExhaustsThreeRetries() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try makeTempFile(in: dir, name: "game.nsp", bytes: 100)
        let transport = FinalDefectsTransport(connectFailures: 99)
        let coordinator = InstallationCoordinator(
            transport: transport,
            reconnectPolicy: ReconnectPolicy(maxAttempts: 3, baseDelay: 0))
        coordinator.transportMode = .dbiBackend
        coordinator.queueFiles([file])
        coordinator.startInstallation()
        await waitUntil { !coordinator.state.isBusy }
        XCTAssertEqual(transport.connectCount, 4, "首次 + 三次重连")
        if case .error = coordinator.state {} else {
            XCTFail("应以 error 收尾，实际 \(coordinator.state)")
        }
    }

    // MARK: - 04-9 探针取消竞态

    func testProbeGateCancelBeforeClaim() {
        let gate = ProbeGate()
        gate.requestCancel()
        XCTAssertTrue(gate.isCancelRequested)
        XCTAssertTrue(gate.claim())
        XCTAssertFalse(gate.claim(), "continuation 只 resume 一次")
    }

    // MARK: - 05-5 FAT32 预检 / 残留清扫

    func testFAT32LimitPureLogic() {
        XCTAssertFalse(HekateUSBState.exceedsFAT32Limit(
            size: HekateUSBState.fat32MaxFileSize,
            fileSystemType: "msdos"))
        XCTAssertTrue(HekateUSBState.exceedsFAT32Limit(
            size: HekateUSBState.fat32MaxFileSize + 1,
            fileSystemType: "msdos"))
        XCTAssertFalse(HekateUSBState.exceedsFAT32Limit(
            size: HekateUSBState.fat32MaxFileSize + 1,
            fileSystemType: "exfat"))
        XCTAssertFalse(HekateUSBState.exceedsFAT32Limit(
            size: HekateUSBState.fat32MaxFileSize + 1,
            fileSystemType: nil))
    }

    func testBackupResidueNameRoundtrip() {
        let name = HekateUSBState.backupResidueName(
            forDestinationName: "金手指目录")
        let parsed = HekateUSBState.parseBackupResidueName(name)
        XCTAssertTrue(parsed.isResidue)
        XCTAssertEqual(parsed.originalName, "金手指目录")
        let legacy = HekateUSBState.parseBackupResidueName(
            ".swz-backup-\(UUID().uuidString)")
        XCTAssertTrue(legacy.isResidue)
        XCTAssertNil(legacy.originalName)
        XCTAssertFalse(HekateUSBState.parseBackupResidueName(
            ".swz-backup-not-a-uuid").isResidue)
        XCTAssertFalse(HekateUSBState.parseBackupResidueName(
            "atmosphere").isResidue)
    }

    func testSweepResiduesRestoresOrDeletesBackup() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        // 半成品
        let partial = dir.appendingPathComponent(
            ".swz-partial-\(UUID().uuidString)")
        try Data([1]).write(to: partial)
        // 备份残留：原位置缺失 -> 恢复
        let backupName = HekateUSBState.backupResidueName(
            forDestinationName: "old-dir")
        let backup = dir.appendingPathComponent(backupName)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        try Data([2]).write(
            to: backup.appendingPathComponent("keep.txt"))
        // 备份残留：原位已有同名条目 -> 无法证明新目录落位
        // （也可能是手动新建），保守保留备份并报告，不盲删
        let landed = dir.appendingPathComponent("landed")
        try fm.createDirectory(at: landed, withIntermediateDirectories: true)
        let backup2 = dir.appendingPathComponent(
            HekateUSBState.backupResidueName(
                forDestinationName: "landed"))
        try fm.createDirectory(at: backup2, withIntermediateDirectories: true)
        try Data([3]).write(
            to: backup2.appendingPathComponent("sole-copy.txt"))
        // 旧格式残留：保留并报告
        let legacy = dir.appendingPathComponent(
            ".swz-backup-\(UUID().uuidString)")
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)

        var logs: [String] = []
        let reported = HekateUSBState.sweepResidues(
            in: dir, isWriteActive: { false },
            alreadyReported: []) { message, _ in logs.append(message) }
        XCTAssertFalse(fm.fileExists(atPath: partial.path))
        XCTAssertTrue(fm.fileExists(
            atPath: dir.appendingPathComponent("old-dir/keep.txt").path),
            "唯一副本必须恢复回原名")
        XCTAssertTrue(fm.fileExists(
            atPath: backup2.appendingPathComponent(
                "sole-copy.txt").path),
            "原位已有同名条目也不能盲删备份唯一副本")
        XCTAssertTrue(fm.fileExists(atPath: legacy.path),
                      "旧格式无法确认归属，绝不盲删")
        XCTAssertEqual(reported, [backup2.path, legacy.path])
        // 去重：已报告过的保留残留再次清扫不刷屏、不删
        logs = []
        let reportedAgain = HekateUSBState.sweepResidues(
            in: dir, isWriteActive: { false },
            alreadyReported: reported) { message, _ in
            logs.append(message)
        }
        XCTAssertTrue(reportedAgain.isEmpty)
        XCTAssertTrue(logs.isEmpty, "已报告残留不得每次刷新刷屏：\(logs)")
        XCTAssertTrue(fm.fileExists(atPath: backup2.path))
    }

    func testSweepResiduesKeepsBackupWhenDestinationIsFileOrLink()
        throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        // 原位是手动新建的文件
        try Data([1]).write(to: dir.appendingPathComponent("manual"))
        let backup = dir.appendingPathComponent(
            HekateUSBState.backupResidueName(
                forDestinationName: "manual"))
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        try Data([2]).write(
            to: backup.appendingPathComponent("sole-copy.txt"))
        // 原位是断链符号链接（fileExists 为假也不能当缺失恢复覆盖）
        try fm.createSymbolicLink(
            at: dir.appendingPathComponent("linked"),
            withDestinationURL: dir.appendingPathComponent("gone"))
        let backup2 = dir.appendingPathComponent(
            HekateUSBState.backupResidueName(
                forDestinationName: "linked"))
        try fm.createDirectory(at: backup2, withIntermediateDirectories: true)
        // 原位只有大小写变体条目
        try fm.createDirectory(
            at: dir.appendingPathComponent("CASED"),
            withIntermediateDirectories: true)
        let backup3 = dir.appendingPathComponent(
            HekateUSBState.backupResidueName(
                forDestinationName: "cased"))
        try fm.createDirectory(at: backup3, withIntermediateDirectories: true)

        let reported = HekateUSBState.sweepResidues(
            in: dir, isWriteActive: { false },
            alreadyReported: []) { _, _ in }
        XCTAssertTrue(fm.fileExists(
            atPath: backup.appendingPathComponent(
                "sole-copy.txt").path))
        XCTAssertTrue(fm.fileExists(atPath: backup2.path))
        XCTAssertTrue(fm.fileExists(atPath: backup3.path))
        XCTAssertEqual(reported,
                       [backup.path, backup2.path, backup3.path])
    }

    func testSweepResiduesSkipsWhileWriteActive() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let partial = dir.appendingPathComponent(
            ".swz-partial-\(UUID().uuidString)")
        try Data([1]).write(to: partial)
        _ = HekateUSBState.sweepResidues(
            in: dir, isWriteActive: { true },
            alreadyReported: []) { _, _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path),
                      "当前操作进行中绝不扫")
    }

    // MARK: - 05-7 大小写查重覆盖 contents

    func testCaseInsensitiveCollisionCoversContents() {
        XCTAssertNotNil(HekateUSBState.caseInsensitiveCollision(paths: [
            "/card/atmosphere/contents/ABC/cheats/a.txt",
            "/card/Atmosphere/Contents/abc/cheats/a.txt",
        ]))
        XCTAssertNil(HekateUSBState.caseInsensitiveCollision(paths: [
            "/card/atmosphere/contents/ABC/cheats/a.txt",
            "/card/atmosphere/contents/DEF/cheats/a.txt",
        ]))
    }

    // MARK: - 05-10 看门狗

    func testStallWatchdogProgressNeverAbandons() {
        var watchdog = StallWatchdog(
            now: Date(timeIntervalSince1970: 0),
            warnAfter: 10, stallAfter: 60, graceAfterCancel: 30)
        var progress: UInt64 = 0
        // 大文件慢速拷贝：每 30 秒推进一次，永不误杀
        for step in 1...20 {
            progress += 262_144
            let decision = watchdog.evaluate(
                now: Date(timeIntervalSince1970: Double(step * 30)),
                progress: progress, isCancelled: false)
            XCTAssertEqual(decision, .waiting)
        }
    }

    func testStallWatchdogWarnCancelAbandonTimeline() {
        var watchdog = StallWatchdog(
            now: Date(timeIntervalSince1970: 0),
            warnAfter: 10, stallAfter: 60, graceAfterCancel: 30)
        XCTAssertEqual(watchdog.evaluate(
            now: Date(timeIntervalSince1970: 11),
            progress: 0, isCancelled: false), .warn)
        XCTAssertEqual(watchdog.evaluate(
            now: Date(timeIntervalSince1970: 61),
            progress: 0, isCancelled: false), .requestCancel)
        XCTAssertEqual(watchdog.evaluate(
            now: Date(timeIntervalSince1970: 80),
            progress: 0, isCancelled: true), .waiting)
        XCTAssertEqual(watchdog.evaluate(
            now: Date(timeIntervalSince1970: 92),
            progress: 0, isCancelled: true), .abandon)
    }

    func testStallWatchdogUserCancelGrace() {
        var watchdog = StallWatchdog(
            now: Date(timeIntervalSince1970: 0),
            warnAfter: 10, stallAfter: 60, graceAfterCancel: 30)
        XCTAssertEqual(watchdog.evaluate(
            now: Date(timeIntervalSince1970: 5),
            progress: 100, isCancelled: false), .waiting)
        // 用户取消后 worker 堵死：宽限到放弃等待
        XCTAssertEqual(watchdog.evaluate(
            now: Date(timeIntervalSince1970: 6),
            progress: 100, isCancelled: true), .waiting)
        XCTAssertEqual(watchdog.evaluate(
            now: Date(timeIntervalSince1970: 37),
            progress: 100, isCancelled: true), .abandon)
    }

    // MARK: - 05-3/05-9 回滚金手指入口失败

    func testRollbackPruneEntryFailureIsReported() throws {
        let fm = FileManager.default
        let volume = try makeTempDir()
        defer { try? fm.removeItem(at: volume) }
        let backupRoot = try makeTempDir()
        defer { try? fm.removeItem(at: backupRoot) }
        // 备份：card-root/old.txt
        let backupDir = backupRoot.appendingPathComponent("Backup-test")
        let cardRoot = backupDir.appendingPathComponent("card-root")
        try fm.createDirectory(at: cardRoot, withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 8).write(
            to: cardRoot.appendingPathComponent("old.txt"))
        // 卡上：atmosphere 是文件（contents 入口枚举必失败）
        try Data([1]).write(to: volume.appendingPathComponent("atmosphere"))
        try Data([1]).write(to: volume.appendingPathComponent("new.txt"))
        var snapshot = UpgradeBackupEngine.ContentsSnapshot()
        snapshot.files = ["ABC/cheats/a.txt"]
        let info = UpgradeBackupInfo(
            directory: backupDir, fileCount: 1, bytes: 8)
        XCTAssertThrowsError(try UpgradeBackupEngine.performRollback(
            backup: info, volumeURL: volume,
            installNames: ["new.txt"], deleteNames: ["old.txt"],
            mergeContents: true, contentsSnapshot: snapshot) { _ in }
        ) { error in
            let text = (error as? UpgradeBackupEngine.BackupError)?.text
                ?? error.localizedDescription
            XCTAssertTrue(text.contains("contents"),
                          "入口失败必须记入 problems：\(text)")
        }
    }

    func testRollbackContentsDirectoryTurnedFileIsReported() throws {
        let fm = FileManager.default
        let volume = try makeTempDir()
        defer { try? fm.removeItem(at: volume) }
        let backupRoot = try makeTempDir()
        defer { try? fm.removeItem(at: backupRoot) }
        let backupDir = backupRoot.appendingPathComponent("Backup-test")
        let cardRoot = backupDir.appendingPathComponent("card-root")
        try fm.createDirectory(at: cardRoot, withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 8).write(
            to: cardRoot.appendingPathComponent("old.txt"))
        // 快照里 ABC 是金手指目录，现已变成文件
        let contents = volume.appendingPathComponent(
            "atmosphere/contents", isDirectory: true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data([9]).write(to: contents.appendingPathComponent("ABC"))
        try Data([1]).write(to: volume.appendingPathComponent("new.txt"))
        var snapshot = UpgradeBackupEngine.ContentsSnapshot()
        snapshot.directories = ["ABC", "ABC/cheats"]
        snapshot.files = ["ABC/cheats/a.txt"]
        let info = UpgradeBackupInfo(
            directory: backupDir, fileCount: 1, bytes: 8)
        XCTAssertThrowsError(try UpgradeBackupEngine.performRollback(
            backup: info, volumeURL: volume,
            installNames: ["new.txt"], deleteNames: ["old.txt"],
            mergeContents: true, contentsSnapshot: snapshot) { _ in }
        ) { error in
            let text = (error as? UpgradeBackupEngine.BackupError)?.text
                ?? error.localizedDescription
            XCTAssertTrue(text.contains("atmosphere/contents/ABC"),
                          "目录变文件必须记入 problems 明说残留：\(text)")
            XCTAssertFalse(text.contains("ABC/cheats"),
                           "子条目不得逐个刷屏：\(text)")
        }
        // 新文件保留未删（安全处理），其余回滚照常完成
        XCTAssertTrue(fm.fileExists(
            atPath: contents.appendingPathComponent("ABC").path))
        XCTAssertTrue(fm.fileExists(
            atPath: volume.appendingPathComponent("old.txt").path))
        XCTAssertFalse(fm.fileExists(
            atPath: volume.appendingPathComponent("new.txt").path))
    }

    func testRollbackContentsFileTurnedDirectoryIsReported() throws {
        let fm = FileManager.default
        let volume = try makeTempDir()
        defer { try? fm.removeItem(at: volume) }
        let backupRoot = try makeTempDir()
        defer { try? fm.removeItem(at: backupRoot) }
        let backupDir = backupRoot.appendingPathComponent("Backup-test")
        let cardRoot = backupDir.appendingPathComponent("card-root")
        try fm.createDirectory(at: cardRoot, withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 8).write(
            to: cardRoot.appendingPathComponent("old.txt"))
        // 快照里 ABC 是金手指文件，现已变成目录
        let abc = volume.appendingPathComponent(
            "atmosphere/contents/ABC", isDirectory: true)
        try fm.createDirectory(at: abc, withIntermediateDirectories: true)
        try Data([9]).write(to: abc.appendingPathComponent("keep.txt"))
        var snapshot = UpgradeBackupEngine.ContentsSnapshot()
        snapshot.files = ["ABC"]
        let info = UpgradeBackupInfo(
            directory: backupDir, fileCount: 1, bytes: 8)
        XCTAssertThrowsError(try UpgradeBackupEngine.performRollback(
            backup: info, volumeURL: volume,
            installNames: [], deleteNames: ["old.txt"],
            mergeContents: true, contentsSnapshot: snapshot) { _ in }
        ) { error in
            let text = (error as? UpgradeBackupEngine.BackupError)?.text
                ?? error.localizedDescription
            XCTAssertTrue(text.contains("atmosphere/contents/ABC"),
                          "文件变目录必须记入 problems：\(text)")
        }
        XCTAssertTrue(fm.fileExists(
            atPath: abc.appendingPathComponent("keep.txt").path),
            "类型已变的文件夹保留未删")
    }

    func testRollbackWithoutContentsAndEmptySnapshotSucceeds() throws {
        let fm = FileManager.default
        let volume = try makeTempDir()
        defer { try? fm.removeItem(at: volume) }
        let backupRoot = try makeTempDir()
        defer { try? fm.removeItem(at: backupRoot) }
        let backupDir = backupRoot.appendingPathComponent("Backup-test")
        let cardRoot = backupDir.appendingPathComponent("card-root")
        try fm.createDirectory(at: cardRoot, withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 8).write(
            to: cardRoot.appendingPathComponent("old.txt"))
        try Data([1]).write(to: volume.appendingPathComponent("new.txt"))
        let info = UpgradeBackupInfo(
            directory: backupDir, fileCount: 1, bytes: 8)
        try UpgradeBackupEngine.performRollback(
            backup: info, volumeURL: volume,
            installNames: ["new.txt"], deleteNames: ["old.txt"],
            mergeContents: true,
            contentsSnapshot: UpgradeBackupEngine.ContentsSnapshot()) { _ in }
        XCTAssertTrue(fm.fileExists(
            atPath: volume.appendingPathComponent("old.txt").path))
        XCTAssertFalse(fm.fileExists(
            atPath: volume.appendingPathComponent("new.txt").path))
    }

    // MARK: - 05-11 备份校验期取消 / 心跳

    func testPerformBackupCancelDuringVerifyThrows() throws {
        let backupRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: backupRoot) }
        let flag = TransferCancelFlag()
        flag.cancel()
        XCTAssertThrowsError(try UpgradeBackupEngine.performBackup(
            scan: UpgradeBackupEngine.ScanResult(),
            backupRoot: backupRoot, volumeName: "SWITCH SD",
            cancelFlag: flag, onChunk: { _ in })) { error in
            XCTAssertTrue(error is CancellationError)
        }
        // 半成品备份不留
        let leftovers = (try? FileManager.default.contentsOfDirectory(
            atPath: backupRoot.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testEnumerateTreeHeartbeat() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for index in 0..<5 {
            _ = try makeTempFile(in: dir, name: "f\(index).txt")
        }
        var heartbeats = 0
        let tree = UpgradeBackupEngine.enumerateTree(dir) {
            heartbeats += 1
        }
        XCTAssertEqual(tree.count, 5)
        XCTAssertGreaterThan(heartbeats, 0)
    }
}

// MARK: - Mocks

private final class FinalDefectsLogBox {
    var lines: [String] = []
}

private final class FinalDefectsPreferences: PreferencesStore {
    private var bools: [String: Bool] = [:]
    private var strings: [String: String] = [:]
    private var datas: [String: Data] = [:]
    func bool(forKey defaultName: String) -> Bool { bools[defaultName] ?? false }
    func set(_ value: Bool, forKey defaultName: String) { bools[defaultName] = value }
    func string(forKey defaultName: String) -> String? { strings[defaultName] }
    func setString(_ value: String, forKey defaultName: String) {
        strings[defaultName] = value
    }
    func data(forKey defaultName: String) -> Data? { datas[defaultName] }
    func setData(_ value: Data, forKey defaultName: String) {
        datas[defaultName] = value
    }
}

private final class FinalDefectsMockDaemon: MTPFileDaemonProtocol,
    @unchecked Sendable {
    struct UploadRecord {
        let name: String
        let parentID: UInt32
    }

    var onDeviceGone: (@Sendable (String) -> Void)?
    var onSessionReopened: (@Sendable () -> Void)?
    private(set) var uploads: [UploadRecord] = []
    private(set) var suspendEntered = false
    var hangUploads = false
    var hangSuspend = false
    /// cancelCurrent 时先发会话重开通知再回 CANCELLED
    /// （真守护进程取消恢复的顺序）。
    var reopenSessionOnCancel = false
    var serialNumber = "SERIAL1"
    var volumeIdentifier = "VOL1"
    var capacity: UInt64 = 100_000
    private var running = false
    private var uploadContinuation: CheckedContinuation<Void, Error>?
    private var suspendContinuation: CheckedContinuation<Void, Never>?
    private var nextID: UInt32 = 1000

    let staging: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("final-defects-staging-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }()

    var isRunning: Bool { running }
    var stagingDirectory: URL? { staging }

    private var storage: MTPDaemonStorage {
        MTPDaemonStorage(
            id: 65537, accessCapability: 0, capacity: capacity,
            freeSpace: 40_000, rawDescription: "1: SD Card",
            volumeIdentifier: volumeIdentifier)
    }

    private var children: [UInt32: [MTPDaemonItem]] {
        [
            MTPDaemonCodec.rootParentID: [
                MTPDaemonItem(
                    id: 10, parentID: MTPDaemonCodec.rootParentID,
                    storageID: 65537, isDirectory: true, size: 0,
                    modificationDate: 0, fileType: 0, name: "atmosphere"),
                MTPDaemonItem(
                    id: 11, parentID: MTPDaemonCodec.rootParentID,
                    storageID: 65537, isDirectory: false, size: 5,
                    modificationDate: 0, fileType: 0, name: "existing.txt"),
            ],
            10: [
                MTPDaemonItem(
                    id: 20, parentID: 10, storageID: 65537,
                    isDirectory: true, size: 0, modificationDate: 0,
                    fileType: 0, name: "contents"),
            ],
            20: [],
        ]
    }

    func start(onLog: @escaping @Sendable (String) -> Void) async throws {
        running = true
    }
    func openDevice() async throws {}
    func suspend() async throws {
        suspendEntered = true
        if hangSuspend {
            await withCheckedContinuation { continuation in
                suspendContinuation = continuation
            }
        }
    }
    func releaseSuspend() {
        suspendContinuation?.resume()
        suspendContinuation = nil
    }
    func resume() async throws {}
    func listStorages() async throws -> [MTPDaemonStorage] { [storage] }
    func deviceInfo() async throws -> MTPDeviceInfo {
        MTPDeviceInfo(manufacturer: "", model: "", deviceVersion: "",
                      serialNumber: serialNumber, friendlyName: "")
    }
    func list(storageID: UInt32, parentID: UInt32,
              onItem: @escaping @Sendable (MTPDaemonItem) -> Void)
        async throws -> (count: Int, skipped: Int) {
        let items = children[parentID] ?? []
        items.forEach(onItem)
        return (items.count, 0)
    }
    func stat(itemID: UInt32) async throws -> MTPDaemonItem {
        throw MTPDaemonError(code: "NOT_FOUND", message: "not found")
    }
    func resolve(storageID: UInt32, path: String)
        async throws -> (itemID: UInt32, isDirectory: Bool) {
        switch path {
        case "atmosphere": return (10, true)
        case "atmosphere/contents": return (20, true)
        default:
            throw MTPDaemonError(code: "NOT_FOUND", message: "not found")
        }
    }
    func mkdir(storageID: UInt32, parentID: UInt32, name: String)
        async throws -> (itemID: UInt32, existed: Bool) {
        nextID += 1
        return (nextID, false)
    }
    func upload(storageID: UInt32, parentID: UInt32, name: String,
                stagingName: String, size: UInt64,
                overwrite: MTPOverwriteMode,
                onProgress: @escaping @Sendable (UInt64, UInt64) -> Void)
        async throws -> (itemID: UInt32, replaced: Bool, skipped: Bool) {
        uploads.append(UploadRecord(name: name, parentID: parentID))
        if hangUploads {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                uploadContinuation = continuation
            }
        }
        nextID += 1
        return (nextID, false, false)
    }
    func download(itemID: UInt32, stagingName: String,
                  onProgress: @escaping @Sendable (UInt64, UInt64) -> Void)
        async throws -> UInt64 {
        throw MTPDaemonError(code: "NOT_FOUND", message: "not found")
    }
    func delete(itemID: UInt32, recursive: Bool,
                onProgressCount: @escaping @Sendable (Int) -> Void)
        async throws -> Int { 1 }
    func rename(itemID: UInt32, newName: String) async throws {}
    func cancelCurrent() {
        if reopenSessionOnCancel { onSessionReopened?() }
        uploadContinuation?.resume(throwing: MTPDaemonError(
            code: "CANCELLED", message: "已取消"))
        uploadContinuation = nil
    }
    func quit() async { running = false }
}

private final class FinalDefectsTransport: TransportProtocol,
    @unchecked Sendable {
    private let lock = NSLock()
    private var connectFailures: Int
    private var reads: [Data]
    private(set) var connectCount = 0
    private(set) var disconnectCount = 0
    private(set) var disconnectEntered = false
    var hangDisconnect = false
    private var disconnectContinuation: CheckedContinuation<Void, Never>?

    init(connectFailures: Int = 0, reads: [Data] = []) {
        self.connectFailures = connectFailures
        self.reads = reads
    }

    func connect() async throws {
        let shouldFail = lock.withLock { () -> Bool in
            connectCount += 1
            guard connectFailures > 0 else { return false }
            connectFailures -= 1
            return true
        }
        if shouldFail { throw USBError.deviceNotFound }
    }
    func disconnect() async throws {
        let hang = lock.withLock { () -> Bool in
            disconnectCount += 1
            disconnectEntered = true
            return hangDisconnect
        }
        if hang {
            await withCheckedContinuation { continuation in
                lock.withLock { disconnectContinuation = continuation }
            }
        }
    }
    func releaseDisconnect() {
        let continuation = lock.withLock {
            () -> CheckedContinuation<Void, Never>? in
            let stored = disconnectContinuation
            disconnectContinuation = nil
            return stored
        }
        continuation?.resume()
    }
    func forceDisconnect() async -> Bool { true }
    func read(maxLength: Int) async throws -> Data {
        let data = lock.withLock { reads.isEmpty ? nil : reads.removeFirst() }
        guard let data else { throw USBError.disconnected }
        return data
    }
    func write(_ data: Data) async throws {}
}

private struct FinalDefectsFTPClient: FTPUploadClientProtocol {
    func upload(file: URL, to connection: FTPConnectionInfo,
                onProgress: @escaping @Sendable (UInt64) -> Void,
                onLog: @escaping @Sendable (String) -> Void) async throws {
        onProgress(100_000)
    }
}
