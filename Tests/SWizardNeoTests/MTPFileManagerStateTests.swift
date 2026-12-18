import XCTest
@testable import SWizardNeo
import NativeMTPTransport

@MainActor
final class MTPFileManagerStateTests: XCTestCase {

    private func makeState(devicePresent: Bool = true)
        -> (MTPFileManagerState, MockFileDaemon, InMemoryPreferencesStore) {
        let daemon = MockFileDaemon()
        let store = InMemoryPreferencesStore()
        let state = MTPFileManagerState(
            daemon: daemon, preferences: store,
            devicePresenceCheck: { devicePresent })
        return (state, daemon, store)
    }

    func testConnectSelectsSDCardAndListsRoot() async {
        let (state, _, _) = makeState()
        await state.connect()
        XCTAssertEqual(state.phase, .connected)
        XCTAssertEqual(state.currentStorage?.kind, .sdCard)
        XCTAssertEqual(state.storages.count, 4)
        XCTAssertTrue(state.items.contains { $0.name == "atmosphere" && $0.isDirectory })
        // 安装目标来自真实存储 ID
        XCTAssertEqual(state.installDestinations.map(\.storageID), [65541, 65542])
    }

    func testCheckboxMultiSelectAndSelectAll() async {
        let (state, _, _) = makeState()
        await state.connect()
        let visible = state.selectableVisibleItems
        XCTAssertGreaterThanOrEqual(visible.count, 2)
        XCTAssertEqual(state.visibleSelectionState, .none)

        state.toggleCheckboxSelection(visible[0])
        state.toggleCheckboxSelection(visible[1])
        XCTAssertEqual(state.selectedVisibleCount, 2)
        XCTAssertEqual(state.visibleSelectionState, .some)
        state.toggleCheckboxSelection(visible[0])
        XCTAssertEqual(state.selectedVisibleCount, 1)

        // 全选：SD 卡根目录默认不勾 switch/Nintendo/emuMMC
        state.toggleSelectAllVisible()
        XCTAssertEqual(state.selectedVisibleCount, visible.count - 3)
        XCTAssertEqual(state.visibleSelectionState, .all)
        XCTAssertFalse(state.selectedItems.contains {
            ["switch", "Nintendo", "emuMMC"].contains($0.name)
        })
        // 手动可勾保留文件夹
        let emuMMC = visible.first { $0.name == "emuMMC" }!
        state.toggleCheckboxSelection(emuMMC)
        XCTAssertEqual(state.selectedVisibleCount, visible.count - 2)
        state.toggleSelectAllVisible()
        XCTAssertEqual(state.selectedVisibleCount, 0)
        XCTAssertEqual(state.visibleSelectionState, .none)
    }

    func testNavigateIntoFolderBreadcrumbAndBack() async {
        let (state, _, _) = makeState()
        await state.connect()
        let atmosphere = state.items.first { $0.name == "atmosphere" }!
        await state.navigate(into: atmosphere)
        XCTAssertEqual(state.currentPathNames, ["atmosphere"])
        XCTAssertTrue(state.items.contains { $0.name == "contents" })

        let contents = state.items.first { $0.name == "contents" }!
        await state.navigate(into: contents)
        XCTAssertEqual(state.currentPathNames, ["atmosphere", "contents"])

        await state.goUp()
        XCTAssertEqual(state.currentPathNames, ["atmosphere"])
        await state.goBack()
        XCTAssertEqual(state.currentPathNames, ["atmosphere", "contents"])
        await state.navigateToBreadcrumb(index: nil)
        XCTAssertEqual(state.currentPathNames, [])
    }

    func testSelectStorageSwitchesListing() async {
        let (state, _, _) = makeState()
        await state.connect()
        let album = state.storages.first { $0.kind == .album }!
        await state.selectStorage(album)
        XCTAssertEqual(state.currentStorage?.kind, .album)
        XCTAssertTrue(state.items.contains { $0.name == "截图.jpg" })
        XCTAssertFalse(state.canUploadCurrent)
        XCTAssertFalse(state.canDeleteSelection)
    }

    func testUploadToReadOnlyStorageIsBlocked() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let album = state.storages.first { $0.kind == .album }!
        await state.selectStorage(album)
        let file = try makeTempFile(name: "cheat.txt", contents: "x")
        defer { try? FileManager.default.removeItem(at: file) }
        await state.upload(urls: [file])
        XCTAssertTrue(daemon.uploads.isEmpty)
        XCTAssertNotNil(state.errorMessage)
    }

    func testUploadNewFileSucceeds() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let file = try makeTempFile(name: "金手指.txt", contents: "hello")
        defer { try? FileManager.default.removeItem(at: file) }
        await state.upload(urls: [file])
        XCTAssertEqual(daemon.uploads.map(\.name), ["金手指.txt"])
        XCTAssertEqual(daemon.uploads.first?.overwrite, .fail)
    }

    func testUploadConflictReplaceUsesDeleteThenSend() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        // 根目录已有 existing.txt
        let file = try makeTempFile(name: "existing.txt", contents: "new content")
        defer { try? FileManager.default.removeItem(at: file) }
        let uploadTask = Task { await state.upload(urls: [file]) }
        try await waitUntil { state.conflictPrompt != nil }
        XCTAssertEqual(state.conflictPrompt?.fileName, "existing.txt")
        state.resolveConflict(.replace)
        await uploadTask.value
        XCTAssertEqual(daemon.uploads.first?.overwrite, .replace)
    }

    func testUploadConflictSkipDoesNotUpload() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let file = try makeTempFile(name: "existing.txt", contents: "new")
        defer { try? FileManager.default.removeItem(at: file) }
        let uploadTask = Task { await state.upload(urls: [file]) }
        try await waitUntil { state.conflictPrompt != nil }
        state.resolveConflict(.skip)
        await uploadTask.value
        XCTAssertTrue(daemon.uploads.isEmpty)
    }

    func testUploadConflictKeepBothRenames() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let file = try makeTempFile(name: "existing.txt", contents: "new")
        defer { try? FileManager.default.removeItem(at: file) }
        let uploadTask = Task { await state.upload(urls: [file]) }
        try await waitUntil { state.conflictPrompt != nil }
        state.resolveConflict(.keepBoth)
        await uploadTask.value
        XCTAssertEqual(daemon.uploads.map(\.name), ["existing 2.txt"])
    }

    func testCreateFolderPromptValidationAndSuccess() async {
        let (state, daemon, _) = makeState()
        await state.connect()
        state.beginCreateFolder()
        state.namePrompt?.text = "bad/name"
        await state.submitNamePrompt()
        XCTAssertNotNil(state.namePrompt?.error)
        XCTAssertTrue(daemon.mkdirs.isEmpty)

        state.namePrompt?.text = "新文件夹"
        await state.submitNamePrompt()
        XCTAssertNil(state.namePrompt)
        XCTAssertEqual(daemon.mkdirs, ["新文件夹"])
    }

    func testDeleteScanAndConfirm() async {
        let (state, daemon, _) = makeState()
        await state.connect()
        let atmosphere = state.items.first { $0.name == "atmosphere" }!
        await state.requestDelete(items: [atmosphere])
        XCTAssertEqual(state.deletePrompt?.phase, .confirm)
        XCTAssertEqual(state.deletePrompt?.folderCount, 2)
        XCTAssertEqual(state.deletePrompt?.fileCount, 1)
        await state.confirmDelete()
        XCTAssertNil(state.deletePrompt)
        XCTAssertEqual(daemon.deletes, [atmosphere.id])
    }

    func testSuspendAndResumeKeepsLocation() async {
        let (state, daemon, _) = makeState()
        await state.connect()
        let atmosphere = state.items.first { $0.name == "atmosphere" }!
        await state.navigate(into: atmosphere)
        await state.suspendForInstall()
        XCTAssertEqual(state.phase, .suspended)
        XCTAssertTrue(daemon.suspended)
        await state.resumeIfSuspended()
        XCTAssertEqual(state.phase, .connected)
        XCTAssertEqual(state.currentPathNames, ["atmosphere"])
    }

    func testUniqueName() {
        XCTAssertEqual(
            MTPFileManagerState.uniqueName("a.txt", existing: ["a.txt"]), "a 2.txt")
        XCTAssertEqual(
            MTPFileManagerState.uniqueName("a.txt", existing: ["a.txt", "a 2.txt"]),
            "a 3.txt")
        XCTAssertEqual(
            MTPFileManagerState.uniqueName("README", existing: ["readme"]), "README 2")
        XCTAssertEqual(
            MTPFileManagerState.uniqueName("b.txt", existing: ["a.txt"]), "b.txt")
    }

    func testConnectWithoutDeviceDoesNotStartDaemon() async {
        let (state, daemon, _) = makeState(devicePresent: false)
        await state.connect()
        XCTAssertEqual(state.phase, .disconnected)
        XCTAssertEqual(daemon.startCount, 0, "设备不在不应启动守护进程/弹密码")
        XCTAssertTrue(state.errorMessage?.contains("启动 MTP 连接") == true)
    }

    func testResumeNoDeviceDoesNotRestartDaemon() async {
        let (state, daemon, _) = makeState()
        await state.connect()
        await state.suspendForInstall()
        daemon.resumeError = MTPDaemonError(code: "NO_DEVICE", message: "未找到设备")
        await state.resumeIfSuspended()
        XCTAssertEqual(state.phase, .disconnected)
        XCTAssertEqual(daemon.startCount, 1, "设备不在不应重启守护进程重复弹密码")
        XCTAssertTrue(daemon.isRunning, "守护进程应保留")
    }

    func testDeviceGoneClearsListing() async {
        let (state, daemon, _) = makeState()
        await state.connect()
        XCTAssertFalse(state.items.isEmpty)
        daemon.onDeviceGone?("Switch 已断开 MTP 连接。")
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(state.phase, .disconnected)
        XCTAssertTrue(state.items.isEmpty)
        XCTAssertTrue(state.storages.isEmpty)
        XCTAssertNil(state.deviceInfo, "断开后顶部信息栏数据应清除")
    }

    func testConnectFetchesDeviceInfoForTopBar() async {
        let (state, _, _) = makeState()
        XCTAssertNil(state.deviceInfo)
        await state.connect()
        XCTAssertEqual(state.deviceInfo?.model, "Nintendo Switch Lite")
        XCTAssertEqual(state.deviceInfo?.deviceVersion, "23.6.0")
        XCTAssertEqual(state.deviceInfo?.serialNumber, "TESTSERIAL0001")
        XCTAssertEqual(state.sdCardStorage?.kind, .sdCard)
    }

    func testConnectFetchesGamesAndSaveCount() async throws {
        let (state, _, _) = makeState()
        await state.connect()
        try await waitUntil { state.installedGames != nil && state.saveCount != nil }
        XCTAssertEqual(state.installedGames?.count, 1, "Mods & Cheats 不算游戏")
        XCTAssertEqual(state.installedGames?.first?.size, 1500, "游戏大小为文件夹内文件求和")
        XCTAssertFalse(state.installedGamesStorageMissing)
        XCTAssertEqual(state.saveCount, 2)
    }

    func testCancelTransferConfirmClearsTransferState() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        daemon.uploadHangsUntilCancel = true
        let file = try makeTempFile(name: "big.nsp", contents: "x")
        defer { try? FileManager.default.removeItem(at: file) }
        let uploadTask = Task { await state.upload(urls: [file]) }
        try await waitUntil { state.transfer != nil }

        // 点取消先弹窗，确认前传输还在
        state.requestCancelTransfer()
        XCTAssertTrue(state.cancelTransferPrompt)
        XCTAssertNotNil(state.transfer)
        state.dismissCancelTransferPrompt()
        XCTAssertFalse(state.cancelTransferPrompt)
        XCTAssertNotNil(state.transfer)

        state.requestCancelTransfer()
        state.confirmCancelTransfer()
        XCTAssertTrue(state.isCancellingTransfer)
        await uploadTask.value

        // 取消后状态闭环：徽标/底部进度随 transfer 清掉
        XCTAssertNil(state.transfer)
        XCTAssertFalse(state.isBusyOperation)
        XCTAssertFalse(state.isCancellingTransfer)
        XCTAssertFalse(state.isTransferring)
        XCTAssertEqual(state.phase, .connected)
    }

    func testCancelLogsDaemonDetailAndSummary() async throws {
        // 守护进程取消详情原样进日志，汇总报已完成保留数
        let daemon = MockFileDaemon()
        daemon.cancelMessage = "上传已取消。远端可能留有半成品文件，请刷新后手动删除。"
        var logs: [String] = []
        let state = MTPFileManagerState(
            daemon: daemon, preferences: InMemoryPreferencesStore(),
            devicePresenceCheck: { true },
            logHandler: { message, _ in logs.append(message) })
        await state.connect()
        daemon.uploadHangsUntilCancel = true
        let file = try makeTempFile(name: "big.nsp", contents: "x")
        defer { try? FileManager.default.removeItem(at: file) }
        let uploadTask = Task { await state.upload(urls: [file]) }
        try await waitUntil { state.transfer != nil }
        state.requestCancelTransfer()
        state.confirmCancelTransfer()
        await uploadTask.value
        XCTAssertTrue(logs.contains {
            $0.contains("远端可能留有半成品文件")
        }, logs.joined(separator: "\n"))
        XCTAssertTrue(logs.contains {
            $0.contains("已取消：已完成 0 个（已保留），其余未传")
        }, logs.joined(separator: "\n"))
    }

    func testCancelTransferSessionRecoveryFailureAutoReconnects() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        daemon.uploadHangsUntilCancel = true
        daemon.cancelErrorCode = "DEVICE_GONE"
        let file = try makeTempFile(name: "big.nsp", contents: "x")
        defer { try? FileManager.default.removeItem(at: file) }
        let uploadTask = Task { await state.upload(urls: [file]) }
        try await waitUntil { state.transfer != nil }

        state.requestCancelTransfer()
        state.confirmCancelTransfer()
        await uploadTask.value

        // 会话恢复失败（DEVICE_GONE）但守护进程还在：自动重连恢复
        // 浏览，不重启守护进程、不再输管理员密码
        XCTAssertNil(state.transfer)
        XCTAssertFalse(state.isTransferring)
        XCTAssertEqual(state.phase, .connected)
        XCTAssertFalse(state.items.isEmpty)
        XCTAssertEqual(daemon.startCount, 1)
    }

    func testDeviceGoneDuringTransferClearsTransferState() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        daemon.uploadHangsUntilCancel = true
        let file = try makeTempFile(name: "big.nsp", contents: "x")
        defer { try? FileManager.default.removeItem(at: file) }
        let uploadTask = Task { await state.upload(urls: [file]) }
        try await waitUntil { state.transfer != nil }

        daemon.onDeviceGone?("Switch 已断开 MTP 连接。")
        try? await Task.sleep(for: .milliseconds(50))
        // 不提前清 busy：旧操作还在收尾，提前解锁会并发
        XCTAssertTrue(state.isBusyOperation)
        XCTAssertEqual(state.phase, .disconnected)
        XCTAssertNil(state.deviceInfo)

        state.cancelCurrentOperation()
        await uploadTask.value
        XCTAssertNil(state.transfer)
        XCTAssertFalse(state.isBusyOperation)
    }

    func testSuspendWaitsForCancelledTransferToFinish() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        daemon.uploadHangsUntilCancel = true
        let file = try makeTempFile(name: "big.nsp", contents: "x")
        defer { try? FileManager.default.removeItem(at: file) }
        let uploadTask = Task { await state.upload(urls: [file]) }
        try await waitUntil { state.transfer != nil }

        // 切换确认路径：先取消，再 suspend；suspend 不能排在上传后面卡死
        state.cancelCurrentOperation()
        await state.suspendForInstall()
        await uploadTask.value
        XCTAssertNil(state.transfer)
        XCTAssertEqual(state.phase, .suspended)
        XCTAssertTrue(daemon.suspended)
    }

    func testDeletePromptHoldsBusyPlaceholder() async {
        let (state, daemon, _) = makeState()
        await state.connect()
        let atmosphere = state.items.first { $0.name == "atmosphere" }!
        await state.requestDelete(items: [atmosphere])
        XCTAssertEqual(state.deletePrompt?.phase, .confirm)
        XCTAssertTrue(state.isBusyOperation, "删除确认阶段占位 busy")
        state.cancelDeletePrompt()
        XCTAssertNil(state.deletePrompt)
        XCTAssertFalse(state.isBusyOperation, "取消后释放占位")
        XCTAssertTrue(daemon.deletes.isEmpty)
    }

    func testQuitDaemonSuppressesAutoReconnect() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        await state.quitDaemon()
        XCTAssertEqual(state.phase, .disconnected)
        await state.resumeIfSuspended()
        XCTAssertEqual(state.phase, .disconnected, "quit 后不自动重连")
        XCTAssertEqual(daemon.startCount, 1)
    }

    func testHiddenFilesHiddenByDefaultAndTogglePersists() async {
        let (state, _, store) = makeState()
        await state.connect()
        XCTAssertFalse(state.showHiddenFiles)
        XCTAssertFalse(state.visibleItems.contains { $0.name.hasPrefix(".") })
        XCTAssertEqual(state.hiddenItemCount, 1)
        state.showHiddenFiles = true
        XCTAssertTrue(state.visibleItems.contains { $0.name == ".Spotlight-V100" })
        XCTAssertTrue(store.bool(forKey: "swizard.fileManager.showHiddenFiles"))
    }

    // MARK: - Helpers

    private func makeTempFile(name: String, contents: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func waitUntil(timeout: Duration = .seconds(3),
                           _ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else {
                XCTFail("等待条件超时")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// 内存版守护进程：SD 卡根有 atmosphere/contents/cheat.txt 与 existing.txt。
final class MockFileDaemon: MTPFileDaemonProtocol, @unchecked Sendable {
    struct UploadRecord: Equatable {
        let name: String
        let overwrite: MTPOverwriteMode
    }

    private(set) var uploads: [UploadRecord] = []
    private(set) var mkdirs: [String] = []
    private(set) var deletes: [UInt32] = []
    private(set) var suspended = false
    private(set) var startCount = 0
    var resumeError: MTPDaemonError?
    /// 上传挂起直到 cancelCurrent（模拟大文件传输中取消）。
    var uploadHangsUntilCancel = false
    var cancelErrorCode = "CANCELLED"
    var cancelMessage = "已取消"
    private var uploadContinuation: CheckedContinuation<Void, Error>?
    var onDeviceGone: (@Sendable (String) -> Void)?
    private var running = false
    private var nextID: UInt32 = 1000

    let staging: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mock-staging-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url,
                                                 withIntermediateDirectories: true)
        return url
    }()

    var isRunning: Bool { running }
    var stagingDirectory: URL? { staging }

    private let storages: [MTPDaemonStorage] = [
        MTPDaemonStorage(id: 65537, accessCapability: 0, capacity: 100_000,
                         freeSpace: 40_000, rawDescription: "1: SD Card",
                         volumeIdentifier: ""),
        MTPDaemonStorage(id: 65540, accessCapability: 1, capacity: 0,
                         freeSpace: 0, rawDescription: "4: Installed games",
                         volumeIdentifier: ""),
        MTPDaemonStorage(id: 65541, accessCapability: 0, capacity: 0,
                         freeSpace: 0, rawDescription: "5: SD Card install",
                         volumeIdentifier: ""),
        MTPDaemonStorage(id: 65542, accessCapability: 0, capacity: 0,
                         freeSpace: 0, rawDescription: "6: NAND install",
                         volumeIdentifier: ""),
        MTPDaemonStorage(id: 65543, accessCapability: 0, capacity: 0,
                         freeSpace: 0, rawDescription: "7: Saves",
                         volumeIdentifier: ""),
        MTPDaemonStorage(id: 65544, accessCapability: 2, capacity: 0,
                         freeSpace: 0, rawDescription: "8: Album",
                         volumeIdentifier: ""),
    ]

    /// parentID -> 子条目
    private var children: [UInt32: [MTPDaemonItem]] = [
        MTPDaemonCodec.rootParentID: [
            MTPDaemonItem(id: 10, parentID: MTPDaemonCodec.rootParentID,
                          storageID: 65537, isDirectory: true, size: 0,
                          modificationDate: 0, fileType: 0, name: "atmosphere"),
            MTPDaemonItem(id: 11, parentID: MTPDaemonCodec.rootParentID,
                          storageID: 65537, isDirectory: false, size: 5,
                          modificationDate: 0, fileType: 0, name: "existing.txt"),
            MTPDaemonItem(id: 12, parentID: MTPDaemonCodec.rootParentID,
                          storageID: 65537, isDirectory: true, size: 0,
                          modificationDate: 0, fileType: 0, name: ".Spotlight-V100"),
            MTPDaemonItem(id: 13, parentID: MTPDaemonCodec.rootParentID,
                          storageID: 65537, isDirectory: true, size: 0,
                          modificationDate: 0, fileType: 0, name: "switch"),
            MTPDaemonItem(id: 14, parentID: MTPDaemonCodec.rootParentID,
                          storageID: 65537, isDirectory: true, size: 0,
                          modificationDate: 0, fileType: 0, name: "Nintendo"),
            MTPDaemonItem(id: 15, parentID: MTPDaemonCodec.rootParentID,
                          storageID: 65537, isDirectory: true, size: 0,
                          modificationDate: 0, fileType: 0, name: "emuMMC"),
        ],
        10: [
            MTPDaemonItem(id: 20, parentID: 10, storageID: 65537,
                          isDirectory: true, size: 0, modificationDate: 0,
                          fileType: 0, name: "contents"),
        ],
        20: [
            MTPDaemonItem(id: 30, parentID: 20, storageID: 65537,
                          isDirectory: false, size: 3, modificationDate: 0,
                          fileType: 0, name: "cheat.txt"),
        ],
    ]
    private var gameChildren: [MTPDaemonItem] = [
        MTPDaemonItem(id: 50, parentID: MTPDaemonCodec.rootParentID,
                      storageID: 65540, isDirectory: true, size: 0,
                      modificationDate: 0, fileType: 0, name: "游戏甲 [0100000000001000]"),
        MTPDaemonItem(id: 51, parentID: MTPDaemonCodec.rootParentID,
                      storageID: 65540, isDirectory: true, size: 0,
                      modificationDate: 0, fileType: 0, name: "Mods & Cheats"),
    ]
    private var gameFiles: [MTPDaemonItem] = [
        MTPDaemonItem(id: 52, parentID: 50, storageID: 65540,
                      isDirectory: false, size: 1000,
                      modificationDate: 0, fileType: 0, name: "base.nsp"),
        MTPDaemonItem(id: 53, parentID: 50, storageID: 65540,
                      isDirectory: false, size: 500,
                      modificationDate: 0, fileType: 0, name: "update.nsp"),
    ]
    private var saveChildren: [MTPDaemonItem] = [
        MTPDaemonItem(id: 60, parentID: MTPDaemonCodec.rootParentID,
                      storageID: 65543, isDirectory: true, size: 0,
                      modificationDate: 0, fileType: 0, name: "存档甲"),
        MTPDaemonItem(id: 61, parentID: MTPDaemonCodec.rootParentID,
                      storageID: 65543, isDirectory: true, size: 0,
                      modificationDate: 0, fileType: 0, name: "存档乙"),
    ]
    private var albumChildren: [MTPDaemonItem] = [
        MTPDaemonItem(id: 40, parentID: MTPDaemonCodec.rootParentID,
                      storageID: 65544, isDirectory: false, size: 100,
                      modificationDate: 0, fileType: 0, name: "截图.jpg"),
    ]

    func start(onLog: @escaping @Sendable (String) -> Void) async throws {
        startCount += 1
        running = true
    }

    func openDevice() async throws { suspended = false }
    func suspend() async throws { suspended = true }
    func resume() async throws {
        if let resumeError { throw resumeError }
        suspended = false
    }

    func listStorages() async throws -> [MTPDaemonStorage] { storages }

    var mockDeviceInfo = MTPDeviceInfo(
        manufacturer: "Nintendo", model: "Nintendo Switch Lite",
        deviceVersion: "23.6.0", serialNumber: "TESTSERIAL0001",
        friendlyName: "")

    func deviceInfo() async throws -> MTPDeviceInfo { mockDeviceInfo }

    func list(storageID: UInt32, parentID: UInt32,
              onItem: @escaping @Sendable (MTPDaemonItem) -> Void) async throws -> (count: Int, skipped: Int) {
        let items: [MTPDaemonItem]
        switch storageID {
        case 65544: items = albumChildren
        case 65540: items = parentID == 50 ? gameFiles : gameChildren
        case 65543: items = saveChildren
        default: items = children[parentID] ?? []
        }
        for item in items { onItem(item) }
        return (items.count, 0)
    }

    func stat(itemID: UInt32) async throws -> MTPDaemonItem {
        for items in children.values {
            if let found = items.first(where: { $0.id == itemID }) { return found }
        }
        throw MTPDaemonError(code: "NOT_FOUND", message: "不存在")
    }

    func resolve(storageID: UInt32, path: String) async throws -> (itemID: UInt32, isDirectory: Bool) {
        var parent = MTPDaemonCodec.rootParentID
        var isDirectory = true
        for component in path.split(separator: "/") {
            guard let found = (children[parent] ?? [])
                .first(where: { $0.name == component }) else {
                throw MTPDaemonError(code: "NOT_FOUND", message: "路径不存在")
            }
            parent = found.id
            isDirectory = found.isDirectory
        }
        return (parent, isDirectory)
    }

    func mkdir(storageID: UInt32, parentID: UInt32, name: String) async throws -> (itemID: UInt32, existed: Bool) {
        mkdirs.append(name)
        if let existing = (children[parentID] ?? []).first(where: { $0.name == name }) {
            return (existing.id, true)
        }
        nextID += 1
        children[parentID, default: []].append(
            MTPDaemonItem(id: nextID, parentID: parentID, storageID: storageID,
                          isDirectory: true, size: 0, modificationDate: 0,
                          fileType: 0, name: name))
        return (nextID, false)
    }

    func upload(storageID: UInt32, parentID: UInt32, name: String, stagingName: String,
                size: UInt64, overwrite: MTPOverwriteMode,
                onProgress: @escaping @Sendable (UInt64, UInt64) -> Void) async throws -> (itemID: UInt32, replaced: Bool, skipped: Bool) {
        uploads.append(UploadRecord(name: name, overwrite: overwrite))
        if uploadHangsUntilCancel {
            onProgress(size / 2, size)
            try await withCheckedThrowingContinuation { continuation in
                uploadContinuation = continuation
            }
        }
        onProgress(size, size)
        nextID += 1
        return (nextID, overwrite == .replace, false)
    }

    func download(itemID: UInt32, stagingName: String,
                  onProgress: @escaping @Sendable (UInt64, UInt64) -> Void) async throws -> UInt64 {
        let url = staging.appendingPathComponent(stagingName)
        try Data("mock".utf8).write(to: url)
        onProgress(4, 4)
        return 4
    }

    func delete(itemID: UInt32, recursive: Bool,
                onProgressCount: @escaping @Sendable (Int) -> Void) async throws -> Int {
        deletes.append(itemID)
        onProgressCount(1)
        return 1
    }

    func rename(itemID: UInt32, newName: String) async throws {}

    func cancelCurrent() {
        uploadContinuation?.resume(throwing: MTPDaemonError(
            code: cancelErrorCode, message: cancelMessage))
        uploadContinuation = nil
    }

    func quit() async { running = false }
}
