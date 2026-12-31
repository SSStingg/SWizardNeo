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
        // DBI MTP 共 8 个分区（1 SD 卡～8 相册；9 卡带无卡不出现）
        XCTAssertEqual(state.storages.count, 8)
        XCTAssertEqual(state.storages.map(\.kind),
                       [.sdCard, .nandUser, .nandSystem, .installedGames,
                        .sdInstall, .nandInstall, .saves, .album])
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
        // 分区限制走 warning 通道，不再红色 errorMessage
        XCTAssertNotNil(state.uploadNotice)
        XCTAssertEqual(state.uploadNotice?.level, .warning)
        XCTAssertNil(state.errorMessage)
    }

    func testUploadNewFileSucceeds() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let file = try makeTempFile(name: "金手指.txt", contents: "hello")
        defer { try? FileManager.default.removeItem(at: file) }
        await state.upload(urls: [file])
        XCTAssertEqual(daemon.uploads.map(\.name), ["金手指.txt"])
        XCTAssertEqual(daemon.uploads.first?.overwrite, .fail)
        // 单文件成功不弹汇总
        XCTAssertNil(state.uploadSummaryPrompt)
    }

    /// 回归：MTP 5·SD 卡安装入口拖文件夹。识别提取出的游戏包
    /// 必须拍平原文件夹层级直传入口根目录，绝不能先在入口里
    /// 建目录——守护进程会拒绝 mkdir，游戏包全失败
    /// （真机：upd + xci本体 两个文件夹拖入，2 包全报
    /// 「安装入口只能上传游戏包，不能删除、改名或建目录」）。
    func testUploadFoldersToSDInstallFlattensPackagesToRoot() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let sdInstall = state.storages.first { $0.kind == .sdInstall }!
        await state.selectStorage(sdInstall)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let upd = root.appendingPathComponent("upd-v1.0.2")
        let body = root.appendingPathComponent("xci本体")
        try FileManager.default.createDirectory(at: upd,
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: body,
                                                withIntermediateDirectories: true)
        try "upd".write(to: upd.appendingPathComponent("[UPD][v1.0.2].nsz"),
                        atomically: true, encoding: .utf8)
        try "note".write(to: upd.appendingPathComponent("说明.txt"),
                         atomically: true, encoding: .utf8)
        try "body".write(to: body.appendingPathComponent("[010061701DB38800][v0].xci"),
                         atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: root) }
        await state.upload(urls: [upd, body])
        // 零建目录，两个游戏包直传安装入口根目录，无关文件忽略
        XCTAssertTrue(daemon.mkdirs.isEmpty)
        // 多重集比较（排序数组 + 计数）：同一包重复提交
        // 两次时集合比较会把重复项吞掉，必须挂。
        XCTAssertEqual(daemon.uploads.count, 2)
        XCTAssertEqual(daemon.uploads.map(\.name).sorted(),
                       ["[010061701DB38800][v0].xci", "[UPD][v1.0.2].nsz"])
        XCTAssertTrue(daemon.uploads.allSatisfy {
            $0.storageID == sdInstall.id
                && $0.parentID == MTPDaemonCodec.rootParentID
        })
        XCTAssertEqual(state.uploadQueue.count, 2)
        XCTAssertEqual(state.uploadQueue.map(\.name).sorted(),
                       ["[010061701DB38800][v0].xci", "[UPD][v1.0.2].nsz"])
        XCTAssertEqual(state.uploadQueue.map(\.status), [.done, .done])
        XCTAssertEqual(state.uploadSummaryPrompt?.succeeded, 2)
        XCTAssertEqual(state.uploadSummaryPrompt?.failed, 0)
    }

    /// 回归：拖上一级文件夹（里面再套 xci本体/upd/汉化 zip）
    /// 到安装入口，上传队列只显 2 个游戏包，不显顶层文件夹名
    /// （真机：队列显示「岩仓亚里亚」224 字节，看不出几个包）。
    func testUploadParentFolderToSDInstallQueueShowsOnlyPackages() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let sdInstall = state.storages.first { $0.kind == .sdInstall }!
        await state.selectStorage(sdInstall)
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("岩仓亚里亚")
        let body = parent.appendingPathComponent("xci本体")
        let upd = parent.appendingPathComponent("upd-v1.0.2")
        let mod = parent.appendingPathComponent("010061701DB38000")
        for dir in [body, upd, mod] {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
        }
        try "body".write(to: body.appendingPathComponent("[010061701DB38800][v0].xci"),
                         atomically: true, encoding: .utf8)
        try "upd".write(to: upd.appendingPathComponent("[UPD][v1.0.2].nsz"),
                        atomically: true, encoding: .utf8)
        try "zip".write(to: parent.appendingPathComponent("1.0.2汉化补丁.zip"),
                        atomically: true, encoding: .utf8)
        try "mod".write(to: mod.appendingPathComponent("system.mpk"),
                        atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(
            at: parent.deletingLastPathComponent()) }
        await state.upload(urls: [parent])
        XCTAssertEqual(state.uploadQueue.count, 2)
        XCTAssertEqual(state.uploadQueue.map(\.name).sorted(),
                       ["[010061701DB38800][v0].xci", "[UPD][v1.0.2].nsz"])
        XCTAssertFalse(state.uploadQueue.contains { $0.name == "岩仓亚里亚" })
        XCTAssertEqual(state.uploadQueue.map(\.status), [.done, .done])
        XCTAssertTrue(daemon.mkdirs.isEmpty)
        // 多重集：重复提交同一包必须被计数抓到。
        XCTAssertEqual(daemon.uploads.count, 2)
        XCTAssertEqual(daemon.uploads.map(\.name).sorted(),
                       ["[010061701DB38800][v0].xci", "[UPD][v1.0.2].nsz"])
        XCTAssertTrue(daemon.uploads.allSatisfy {
            $0.storageID == sdInstall.id
                && $0.parentID == MTPDaemonCodec.rootParentID
        })
        XCTAssertEqual(state.uploadSummaryPrompt?.succeeded, 2)
        XCTAssertEqual(state.uploadSummaryPrompt?.skipped, 0)
    }

    func testInstallEntranceFailureSummaryShowsTitleModeHint() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let sdInstall = state.storages.first { $0.kind == .sdInstall }!
        await state.selectStorage(sdInstall)
        daemon.failUploadNames = ["game.nsz"]
        let file = try makeTempFile(name: "game.nsz", contents: "game")
        defer { try? FileManager.default.removeItem(at: file) }
        await state.upload(urls: [file])
        XCTAssertEqual(state.uploadSummaryPrompt?.failed, 1)
        XCTAssertEqual(state.uploadSummaryPrompt?.showTitleModeHint, true)
        XCTAssertTrue(state.errorMessage?.contains("完整高内存模式（Title Mode）") == true)
        XCTAssertTrue(state.errorMessage?.contains("按住 R") == true)
    }

    func testUploadMultipleFilesQueueSequentiallyAndFailureContinues() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        daemon.failUploadNames = ["b.txt"]
        let a = try makeTempFile(name: "a.txt", contents: "a")
        let b = try makeTempFile(name: "b.txt", contents: "b")
        let c = try makeTempFile(name: "c.nsp", contents: "c")
        defer { [a, b, c].forEach { try? FileManager.default.removeItem(at: $0) } }
        await state.upload(urls: [a, b, c])
        XCTAssertEqual(daemon.uploads.map(\.name), ["a.txt", "b.txt", "c.nsp"])
        XCTAssertEqual(state.uploadQueue.map(\.status),
                       [.done, .failed, .done])
        // 队列结束汇总弹窗：数量对、失败文件名逐个列出
        XCTAssertEqual(state.uploadSummaryPrompt?.succeeded, 2)
        XCTAssertEqual(state.uploadSummaryPrompt?.failed, 1)
        XCTAssertEqual(state.uploadSummaryPrompt?.skipped, 0)
        XCTAssertEqual(state.uploadSummaryPrompt?.failedNames, ["b.txt"])
        XCTAssertEqual(state.uploadSummaryPrompt?.showTitleModeHint, false)
        state.dismissUploadSummary()
        XCTAssertNil(state.uploadSummaryPrompt)
    }

    func testUploadWhileTransferringQueuesAndCancelCancelsQueue() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        daemon.uploadHangsUntilCancel = true
        let a = try makeTempFile(name: "a.nsp", contents: "a")
        let b = try makeTempFile(name: "b.nsp", contents: "b")
        defer { [a, b].forEach { try? FileManager.default.removeItem(at: $0) } }
        let first = Task { await state.upload(urls: [a]) }
        try await waitUntil { state.transfer != nil }
        // 传输中再拖：排队不拒绝
        await state.upload(urls: [b])
        XCTAssertEqual(state.uploadQueue.map(\.status),
                       [.transferring, .waiting])
        state.cancelCurrentOperation()
        await awaitTaskCompletes(first)
        XCTAssertEqual(daemon.uploads.map(\.name), ["a.nsp"])
        XCTAssertEqual(state.uploadQueue.map(\.status),
                       [.cancelled, .cancelled])
        XCTAssertEqual(state.uploadSummaryPrompt?.cancelled, 2)
        XCTAssertEqual(state.uploadSummaryPrompt?.failedNames, [])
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
        await awaitTaskCompletes(uploadTask)
        XCTAssertEqual(daemon.uploads.map(\.name), ["existing.txt"])
        XCTAssertEqual(daemon.uploads.first?.overwrite, .replace)
        XCTAssertTrue(daemon.deletes.isEmpty,
                      "覆盖走守护进程 replace，不许先删旧文件：\(daemon.deletes)")
    }

    func testUploadConflictSkipDoesNotUpload() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let file = try makeTempFile(name: "existing.txt", contents: "new")
        defer { try? FileManager.default.removeItem(at: file) }
        let uploadTask = Task { await state.upload(urls: [file]) }
        try await waitUntil { state.conflictPrompt != nil }
        state.resolveConflict(.skip)
        await awaitTaskCompletes(uploadTask)
        XCTAssertTrue(daemon.uploads.isEmpty)
        XCTAssertTrue(daemon.deletes.isEmpty,
                      "跳过必须原样保留旧文件，不许删：\(daemon.deletes)")
        XCTAssertEqual(state.uploadQueue.map(\.status), [.skipped])
    }

    func testUploadConflictKeepBothRenames() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let file = try makeTempFile(name: "existing.txt", contents: "new")
        defer { try? FileManager.default.removeItem(at: file) }
        let uploadTask = Task { await state.upload(urls: [file]) }
        try await waitUntil { state.conflictPrompt != nil }
        state.resolveConflict(.keepBoth)
        await awaitTaskCompletes(uploadTask)
        XCTAssertEqual(daemon.uploads.map(\.name), ["existing 2.txt"])
        XCTAssertTrue(daemon.deletes.isEmpty,
                      "保留两者不许删原文件：\(daemon.deletes)")
        XCTAssertEqual(state.uploadQueue.map(\.status), [.done])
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
        await awaitTaskCompletes(uploadTask)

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
        await awaitTaskCompletes(uploadTask)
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
        // 首次连接走 start + openDevice，尚未 resume。
        XCTAssertEqual(daemon.openDeviceCount, 1)
        XCTAssertEqual(daemon.resumeCount, 0)
        let listStoragesBefore = daemon.listStoragesCount
        let listBefore = daemon.listCount
        daemon.uploadHangsUntilCancel = true
        daemon.cancelErrorCode = "DEVICE_GONE"
        let file = try makeTempFile(name: "big.nsp", contents: "x")
        defer { try? FileManager.default.removeItem(at: file) }
        let uploadTask = Task { await state.upload(urls: [file]) }
        try await waitUntil { state.transfer != nil }

        state.requestCancelTransfer()
        state.confirmCancelTransfer()
        await awaitTaskCompletes(uploadTask)

        // 会话恢复失败（DEVICE_GONE）但守护进程还在：自动重连恢复
        // 浏览，不重启守护进程、不再输管理员密码。Mock 在
        // DEVICE_GONE 时已把会话置失效，只有真 resume +
        // 重新列存储/目录才能回到已连接——只保留旧状态
        // 不重连必挂（resume/list 计数不涨、会话仍失效）。
        XCTAssertNil(state.transfer)
        XCTAssertFalse(state.isTransferring)
        XCTAssertEqual(state.phase, .connected)
        XCTAssertFalse(state.items.isEmpty)
        XCTAssertEqual(daemon.startCount, 1)
        XCTAssertEqual(daemon.resumeCount, 1,
                       "DEVICE_GONE 后必须真调用 resume 重连")
        XCTAssertEqual(daemon.openDeviceCount, 1,
                       "重连走 resume，不重启守护进程重新 openDevice")
        XCTAssertGreaterThan(daemon.listStoragesCount, listStoragesBefore,
                             "重连必须重新列存储，不是保留旧列表")
        XCTAssertGreaterThan(daemon.listCount, listBefore,
                             "重连必须重新列目录，不是保留旧列表")
        XCTAssertTrue(daemon.sessionValid, "重连后会话必须恢复有效")
        XCTAssertFalse(daemon.suspended)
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
        await awaitTaskCompletes(uploadTask)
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
        await awaitTaskCompletes(uploadTask)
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

    func testTransferStateInstantSpeedStartsFromSentBaseline() {
        // 每文件新建 TransferState 时 sent 已是整批已完成字节，
        // 首个采样只能算增量，不能把已完成量除以采样间隔爆尖峰
        let t0 = Date()
        var transfer = MTPFileManagerState.TransferState(
            title: "上传 b.bin", sent: 1_000_000, total: 2_000_000,
            startedAt: t0.addingTimeInterval(-10), sampleAt: t0)
        transfer.noteSent(1_100_000, at: t0.addingTimeInterval(1))
        XCTAssertEqual(transfer.instantBytesPerSecond, 100_000, accuracy: 1)
    }

    func testValidatedDownloadURLRejectsTraversalNames() throws {
        let directory = URL(fileURLWithPath: "/tmp/download-target")
        for bad in ["../evil.txt", "..", ".", "a/b.txt", "/abs.txt",
                    "a\\b.txt", ""] {
            XCTAssertThrowsError(
                try MTPFileManagerState.validatedDownloadURL(
                    directory: directory, deviceName: bad),
                "应拒绝设备端文件名：\(bad)")
        }
        let ok = try MTPFileManagerState.validatedDownloadURL(
            directory: directory, deviceName: "金手指.txt")
        XCTAssertEqual(ok.path, "/tmp/download-target/金手指.txt")
    }

    func testDownloadTraversalNameDoesNotWriteOutside() async throws {
        let (state, _, _) = makeState()
        await state.connect()
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let destination = parent.appendingPathComponent("dest")
        try FileManager.default.createDirectory(
            at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let evil = MTPDaemonItem(
            id: 900, parentID: MTPDaemonCodec.rootParentID,
            storageID: 65537, isDirectory: false, size: 4,
            modificationDate: 0, fileType: 0, name: "../evil.txt")
        let evilDir = MTPDaemonItem(
            id: 901, parentID: MTPDaemonCodec.rootParentID,
            storageID: 65537, isDirectory: true, size: 0,
            modificationDate: 0, fileType: 0, name: "../../evil-dir")
        await state.download(items: [evil, evilDir], to: destination)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: parent.appendingPathComponent("evil.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: parent.appendingPathComponent("evil-dir").path))
        XCTAssertTrue((try FileManager.default.contentsOfDirectory(
            atPath: destination.path)).isEmpty)
        XCTAssertFalse(state.isBusyOperation)
    }

    func testCancelDuringMkdirDoesNotUploadQueuedFile() async throws {
        // 建目录 await 期间取消：目录建完返回后排队文件不许再传
        let (state, daemon, _) = makeState()
        await state.connect()
        daemon.mkdirHangsUntilCancel = true
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("mods")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(
            at: folder.deletingLastPathComponent()) }
        try "x".write(to: folder.appendingPathComponent("cheat.txt"),
                      atomically: true, encoding: .utf8)
        let uploadTask = Task { await state.upload(urls: [folder]) }
        try await waitUntil { !daemon.mkdirs.isEmpty }
        state.cancelCurrentOperation()
        await awaitTaskCompletes(uploadTask)
        XCTAssertTrue(daemon.uploads.isEmpty, "取消后排队上传不执行")
        XCTAssertFalse(state.isBusyOperation)
        XCTAssertNil(state.transfer)
    }

    func testStaleDeleteScanDoesNotOverwriteNewPrompt() async throws {
        // 旧删除扫描被取消后又开新删除，旧扫描迟到返回不许
        // 覆盖新弹窗
        let (state, daemon, _) = makeState()
        await state.connect()
        let atmosphere = state.items.first { $0.name == "atmosphere" }!
        let existing = state.items.first { $0.name == "existing.txt" }!
        daemon.listHangsForParentID = atmosphere.id
        let scanTask = Task { await state.requestDelete(items: [atmosphere]) }
        try await waitUntil { state.deletePrompt?.phase == .scanning }
        state.cancelDeletePrompt()
        XCTAssertNil(state.deletePrompt)
        XCTAssertFalse(state.isBusyOperation)

        await state.requestDelete(items: [existing])
        XCTAssertEqual(state.deletePrompt?.phase, .confirm)
        XCTAssertEqual(state.deletePrompt?.fileCount, 1)

        daemon.releaseListGate()
        await scanTask.value
        XCTAssertEqual(state.deletePrompt?.phase, .confirm)
        XCTAssertEqual(state.deletePrompt?.items.map(\.id), [existing.id])
        XCTAssertEqual(state.deletePrompt?.fileCount, 1)
        state.cancelDeletePrompt()
    }

    func testQuitDuringConnectDoesNotResurrect() async throws {
        // connect 在途时 quit，启动迟到完成不许复活成已连接
        let (state, daemon, _) = makeState()
        daemon.startHangs = true
        let connectTask = Task { await state.connect() }
        try await waitUntil { daemon.startCount == 1 }
        await state.quitDaemon()
        XCTAssertEqual(state.phase, .disconnected)
        daemon.releaseStartGate()
        await connectTask.value
        XCTAssertEqual(state.phase, .disconnected)
        XCTAssertTrue(state.storages.isEmpty)
    }

    /// 存档区拖入只有游戏包/压缩包的文件夹：文件全被拒后
    /// 目录 job 必须剪掉，不在设备上建空文件夹、队列不报
    /// 完成，也不弹恢复存档确认。
    func testUploadFolderAllRejectedToSavesPrunesDirectoryJobs() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let saves = state.storages.first { $0.kind == .saves }!
        await state.selectStorage(saves)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("错放的包")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(
            at: folder.deletingLastPathComponent()) }
        try "game".write(to: folder.appendingPathComponent("game.nsp"),
                         atomically: true, encoding: .utf8)
        try "zip".write(to: folder.appendingPathComponent("patch.zip"),
                        atomically: true, encoding: .utf8)
        await state.upload(urls: [folder])
        XCTAssertTrue(daemon.mkdirs.isEmpty, "全被拒不建空文件夹")
        XCTAssertTrue(daemon.uploads.isEmpty)
        XCTAssertEqual(state.uploadQueue.map(\.status), [.skipped])
        XCTAssertNil(state.confirmPrompt)
        // 全被拒的指路是 warning 上传提示，不借红色错误横幅
        XCTAssertNil(state.errorMessage)
        XCTAssertEqual(state.uploadNotice?.level, .warning)
        XCTAssertNotNil(state.uploadNotice?.message)
    }

    /// Mods & Cheats 同口径：只有压缩包的文件夹全被拒，
    /// 目录 job 剪掉不建空文件夹。
    func testUploadFolderAllRejectedToModsPrunesDirectoryJobs() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let games = state.storages.first { $0.kind == .installedGames }!
        await state.selectStorage(games)
        let mods = state.items.first { $0.name == "Mods & Cheats" }!
        await state.navigate(into: mods)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("mod包")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(
            at: folder.deletingLastPathComponent()) }
        try "zip".write(to: folder.appendingPathComponent("mod.zip"),
                        atomically: true, encoding: .utf8)
        await state.upload(urls: [folder])
        XCTAssertTrue(daemon.mkdirs.isEmpty, "全被拒不建空文件夹")
        XCTAssertTrue(daemon.uploads.isEmpty)
        XCTAssertEqual(state.uploadQueue.map(\.status), [.skipped])
    }

    /// 混合文件夹：保留文件所在目录照建，被拒文件所在子
    /// 目录与嵌套空子目录剪掉；明确拖的空文件夹保留建。
    func testUploadFolderToSavesPrunesOnlyDirectoriesWithoutKeptFiles() async throws {
        let (state, daemon, _) = makeState()
        await state.connect()
        let saves = state.storages.first { $0.kind == .saves }!
        await state.selectStorage(saves)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("存档包")
        let keep = folder.appendingPathComponent("keep")
        let reject = folder.appendingPathComponent("reject")
        let emptySub = folder.appendingPathComponent("emptySub")
        let emptyDragged = root.appendingPathComponent("明确拖的空文件夹")
        for dir in [keep, reject, emptySub, emptyDragged] {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        try "save".write(to: keep.appendingPathComponent("save.dat"),
                         atomically: true, encoding: .utf8)
        try "game".write(to: reject.appendingPathComponent("game.nsp"),
                         atomically: true, encoding: .utf8)

        let uploadTask = Task { await state.upload(urls: [folder, emptyDragged]) }
        try await waitUntil { state.confirmPrompt != nil }
        state.resolveConfirm(true)
        await uploadTask.value
        XCTAssertEqual(daemon.mkdirs.sorted(),
                       ["keep", "存档包", "明确拖的空文件夹"],
                       "无保留文件的子目录剪掉，明确拖的空文件夹保留")
        XCTAssertEqual(daemon.mkdirs.count, 3)
        // 建目录与上传的分区/父目录逐个核：写错分区或
        // 写到存档区根目录都必须挂，不能只看名字报成功。
        let packDir = try XCTUnwrap(
            daemon.mkdirRecords.first { $0.name == "存档包" })
        let keepDir = try XCTUnwrap(
            daemon.mkdirRecords.first { $0.name == "keep" })
        let emptyDir = try XCTUnwrap(
            daemon.mkdirRecords.first { $0.name == "明确拖的空文件夹" })
        XCTAssertEqual(saves.id, 65543)
        for record in daemon.mkdirRecords {
            XCTAssertEqual(record.storageID, saves.id,
                           "建目录 \(record.name) 分区错：\(record.storageID)")
        }
        XCTAssertEqual(packDir.parentID, MTPDaemonCodec.rootParentID)
        XCTAssertEqual(keepDir.parentID, packDir.itemID,
                       "keep 必须建在存档包里面")
        XCTAssertEqual(emptyDir.parentID, MTPDaemonCodec.rootParentID)
        XCTAssertEqual(daemon.uploads.map(\.name), ["save.dat"])
        XCTAssertEqual(daemon.uploads.first?.storageID, saves.id,
                       "存档必须写进存档区 65543")
        XCTAssertEqual(daemon.uploads.first?.parentID, keepDir.itemID,
                       "save.dat 必须写进 存档包/keep，不是根目录")
        XCTAssertEqual(state.uploadQueue.map(\.status), [.done, .done])
    }

    /// 同守护进程 suspend/resume：存档区容量/卷标恒空、设备
    /// 不报告序列号（身份双空）时，suspend 保留的根目录批
    /// 恢复后自动继续，不必作废。
    func testSuspendResumeRetainedBatchWithEmptyIdentityContinues() async throws {
        let (state, daemon, _) = makeState()
        daemon.mockDeviceInfo = MTPDeviceInfo(
            manufacturer: "Nintendo", model: "Nintendo Switch Lite",
            deviceVersion: "23.6.0", serialNumber: "", friendlyName: "")
        await state.connect()
        let saves = state.storages.first { $0.kind == .saves }!
        await state.selectStorage(saves)
        daemon.uploadHangsUntilCancel = true
        let a = try makeTempFile(name: "a.dat", contents: "a")
        let b = try makeTempFile(name: "b.dat", contents: "b")
        defer { [a, b].forEach { try? FileManager.default.removeItem(at: $0) } }

        let first = Task { await state.upload(urls: [a]) }
        try await waitUntil { state.confirmPrompt != nil }
        state.resolveConfirm(true)
        try await waitUntil { state.transfer != nil }
        await state.upload(urls: [b]) // 排队保留批
        XCTAssertEqual(state.uploadQueue.map(\.status),
                       [.transferring, .waiting])

        await state.suspendForInstall()
        await awaitTaskCompletes(first)
        XCTAssertEqual(state.phase, .suspended)
        daemon.uploadHangsUntilCancel = false
        await state.resumeIfSuspended()
        XCTAssertEqual(state.phase, .connected)
        try await waitUntil { state.confirmPrompt != nil }
        state.resolveConfirm(true)
        try await waitUntil {
            state.uploadQueue.map(\.status) == [.cancelled, .done]
        }
        XCTAssertEqual(daemon.uploads.map(\.name), ["a.dat", "b.dat"],
                       "双空身份的 suspend 保留批恢复后继续传")
        // 恢复后 b.dat 的分区/父目录也要对：存档区根目录。
        XCTAssertEqual(saves.id, 65543)
        XCTAssertEqual(daemon.uploads.count, 2)
        for record in daemon.uploads {
            XCTAssertEqual(record.storageID, saves.id,
                           "\(record.name) 分区错：\(record.storageID)")
            XCTAssertEqual(record.parentID, MTPDaemonCodec.rootParentID,
                           "\(record.name) 父目录错：\(record.parentID)")
        }
    }

    /// 非 suspend 的断开重连（会话 DEVICE_GONE 后自动重连）：
    /// 身份双空严格作废，不凭同守护进程 resume 放行，
    /// 换设备防护不降级。这里模拟上传错误先于探活回调
    /// 到达（daemon 直接回 DEVICE_GONE、没人先置取消
    /// 标记），自动重连与保留批作废照样必须触发。
    func testDeviceGoneRetainedBatchWithEmptyIdentityIsDiscarded() async throws {
        let (state, daemon, _) = makeState()
        daemon.mockDeviceInfo = MTPDeviceInfo(
            manufacturer: "Nintendo", model: "Nintendo Switch Lite",
            deviceVersion: "23.6.0", serialNumber: "", friendlyName: "")
        await state.connect()
        let saves = state.storages.first { $0.kind == .saves }!
        await state.selectStorage(saves)
        daemon.uploadHangsUntilCancel = true
        daemon.cancelErrorCode = "DEVICE_GONE"
        let a = try makeTempFile(name: "a.dat", contents: "a")
        let b = try makeTempFile(name: "b.dat", contents: "b")
        defer { [a, b].forEach { try? FileManager.default.removeItem(at: $0) } }

        let first = Task { await state.upload(urls: [a]) }
        try await waitUntil { state.confirmPrompt != nil }
        state.resolveConfirm(true)
        try await waitUntil { state.transfer != nil }
        await state.upload(urls: [b])

        let resumeBefore = daemon.resumeCount
        let listStoragesBefore = daemon.listStoragesCount
        daemon.cancelCurrent() // A 以 DEVICE_GONE 收尾并自动重连
        await awaitTaskCompletes(first)
        try await waitUntil {
            state.uploadQueue.map(\.status) == [.cancelled, .failed]
        }
        XCTAssertEqual(daemon.uploads.map(\.name), ["a.dat"],
                       "双空身份的断开保留批重连后作废，不传 b")
        XCTAssertEqual(daemon.uploads.first?.storageID, saves.id)
        XCTAssertEqual(daemon.uploads.first?.parentID,
                       MTPDaemonCodec.rootParentID)
        // 真重连证明：会话失效后 resume + 重新列存储，
        // 不是只把保留批标失败、保留旧连接状态。
        XCTAssertGreaterThan(daemon.resumeCount, resumeBefore,
                             "DEVICE_GONE 后必须真 resume 重连")
        XCTAssertGreaterThan(daemon.listStoragesCount, listStoragesBefore,
                             "重连必须重新列存储")
        XCTAssertTrue(daemon.sessionValid)
        XCTAssertEqual(state.phase, .connected)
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

    /// 等任务完成但带超时：取消丢失唤醒时 XCTFail 报明，
    /// 不让测试永久挂在 await 上拖死 CI。
    private func awaitTaskCompletes(
        _ task: Task<Void, Never>, timeout: Duration = .seconds(5),
        file: StaticString = #filePath, line: UInt = #line) async {
        let box = TaskTimeoutBox()
        Task { await task.value; box.resume(true) }
        Task {
            try? await Task.sleep(for: timeout)
            box.resume(false)
        }
        let finished = await box.wait()
        XCTAssertTrue(finished,
                      "任务 \(timeout) 内未完成，疑似取消丢失唤醒或收尾卡死",
                      file: file, line: line)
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

    // M-23 regression: expandUploadJobsOffMain returns structured results and honors cancellation.
    func testExpandUploadJobsOffMainStructuredResultAndCancellation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swz-m23-\(UUID().uuidString)", isDirectory: true)
        let sub = root.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("abc".utf8).write(to: sub.appendingPathComponent("file.txt"))
        let missing = root.appendingPathComponent("missing.txt")

        let result = MTPFileManagerState.expandUploadJobsOffMain(
            urls: [root, missing],
            queueIDs: [UUID(), UUID()],
            preserveOrder: false)
        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(result.missingNames, ["missing.txt"])
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.jobs.count, 3)
        XCTAssertTrue(result.jobs.contains { $0.name == "file.txt" && $0.size == 3 })

        let cancelledResult = MTPFileManagerState.expandUploadJobsOffMain(
            urls: [root, missing],
            queueIDs: [UUID(), UUID()],
            preserveOrder: false,
            isCancelled: { true })
        XCTAssertTrue(cancelledResult.cancelled)
        XCTAssertTrue(cancelledResult.jobs.isEmpty)
    }

    // M-23 regression: during upload expansion (transfer == nil), UI cancel wiring
    // exposes isExpandingUpload == true and cancelCurrentOperation cancels activeExpandCancel.
    @MainActor
    func testExpandingUploadCancelWiringWithoutActiveTransfer() {
        let (state, _, _) = makeState()
        XCTAssertNil(state.transfer)
        XCTAssertFalse(state.isExpandingUpload)

        let flag = MTPFileManagerState.CancelFlagBox()
        state.installExpandCancelForTesting(flag)
        XCTAssertTrue(state.isExpandingUpload)
        XCTAssertFalse(flag.isCancelled)

        state.cancelCurrentOperation()
        XCTAssertTrue(flag.isCancelled)

        state.installExpandCancelForTesting(nil)
        XCTAssertFalse(state.isExpandingUpload)
    }

    // M-23 regression: if expansion finishes while cancel prompt is open (transfer still nil,
    // activeExpandCancel cleared, operation still busy), confirmCancelTransfer must still honor cancel.
    @MainActor
    func testConfirmCancelAfterExpansionFinishesStillCancelsBusyOperation() {
        let (state, _, _) = makeState()
        state.isBusyOperation = true
        let flag = MTPFileManagerState.CancelFlagBox()
        state.installExpandCancelForTesting(flag)

        state.requestCancelTransfer()
        XCTAssertTrue(state.cancelTransferPrompt)

        // Expansion completes behind the open confirmation prompt.
        state.installExpandCancelForTesting(nil)
        XCTAssertNil(state.transfer)
        XCTAssertFalse(state.isExpandingUpload)

        state.confirmCancelTransfer()
        XCTAssertFalse(state.cancelTransferPrompt)
        XCTAssertTrue(state.isCancellingTransfer)
    }
}

/// 只 resume 一次的盒：awaitTaskCompletes 竞速用，
/// 任务完成与超时谁先到谁赢，后到者丢弃。
private final class TaskTimeoutBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var result: Bool?

    func resume(_ value: Bool) {
        let pending: CheckedContinuation<Bool, Never>? = lock.withLock {
            if result != nil { return nil }
            result = value
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume(returning: value)
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            let ready: Bool? = lock.withLock {
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// 内存版守护进程：SD 卡根有 atmosphere/contents/cheat.txt 与 existing.txt。
final class MockFileDaemon: MTPFileDaemonProtocol, @unchecked Sendable {
    struct UploadRecord: Equatable {
        let name: String
        let overwrite: MTPOverwriteMode
        let storageID: UInt32
        let parentID: UInt32
    }

    struct MkdirRecord: Equatable {
        let name: String
        let storageID: UInt32
        let parentID: UInt32
        let itemID: UInt32
    }

    private(set) var uploads: [UploadRecord] = []
    private(set) var mkdirs: [String] = []
    private(set) var mkdirRecords: [MkdirRecord] = []
    private(set) var deletes: [UInt32] = []
    private(set) var suspended = false
    private(set) var startCount = 0
    private(set) var openDeviceCount = 0
    private(set) var resumeCount = 0
    private(set) var listStoragesCount = 0
    private(set) var listCount = 0
    /// 会话是否有效：DEVICE_GONE 取消后置失效，
    /// 只有 openDevice/resume 能恢复；失效期间一切
    /// 设备操作抛 DEVICE_GONE。重连测试靠它区分
    /// 「真重连」与「只保留旧连接状态」。
    private(set) var sessionValid = false
    /// 取消先于 continuation 注册到达时记账：
    /// Mock 的 async 函数跑在全局执行器上，测试在
    /// 主线程看到 transfer/mkdirs 后立刻取消，取消
    /// 可能赶在 upload/mkdir 把 continuation 存好
    /// 之前到达。旧版直接丢弃，Mock 永久挂起。
    /// 现在记 pendingCancel，挂起注册时立即兑现。
    private var pendingCancel = false
    var resumeError: MTPDaemonError?
    /// 上传挂起直到 cancelCurrent（模拟大文件传输中取消）。
    var uploadHangsUntilCancel = false
    var failUploadNames: Set<String> = []
    var cancelErrorCode = "CANCELLED"
    var cancelMessage = "已取消"
    /// mkdir 挂起，cancelCurrent 时以成功返回（模拟取消发生在
    /// 建目录 await 期间、目录随后建完）。
    var mkdirHangsUntilCancel = false
    private var mkdirContinuation:
        CheckedContinuation<(UInt32, Bool), Error>?
    /// 指定 parentID 的 list 挂起直到 releaseListGate（模拟
    /// 删除扫描迟到返回）。
    var listHangsForParentID: UInt32?
    private var listGateContinuation: CheckedContinuation<Void, Never>?
    /// start 挂起直到 releaseStartGate（模拟连接在途被 quit）。
    var startHangs = false
    private var startGateContinuation: CheckedContinuation<Void, Never>?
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
        MTPDaemonStorage(id: 65538, accessCapability: 1, capacity: 50_000,
                         freeSpace: 20_000, rawDescription: "2: Nand USER",
                         volumeIdentifier: ""),
        MTPDaemonStorage(id: 65539, accessCapability: 1, capacity: 10_000,
                         freeSpace: 5_000, rawDescription: "3: Nand SYSTEM",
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
        if startHangs {
            await withCheckedContinuation { continuation in
                startGateContinuation = continuation
            }
        }
        running = true
    }

    func releaseStartGate() {
        startGateContinuation?.resume()
        startGateContinuation = nil
    }

    func releaseListGate() {
        listGateContinuation?.resume()
        listGateContinuation = nil
    }

    func openDevice() async throws {
        openDeviceCount += 1
        suspended = false
        sessionValid = true
        pendingCancel = false
    }

    func suspend() async throws {
        suspended = true
        sessionValid = false
    }

    func resume() async throws {
        resumeCount += 1
        if let resumeError { throw resumeError }
        suspended = false
        sessionValid = true
        pendingCancel = false
    }

    private func requireSession() throws {
        guard sessionValid else {
            throw MTPDaemonError(code: "DEVICE_GONE",
                                 message: "会话已失效，未重连")
        }
    }

    func listStorages() async throws -> [MTPDaemonStorage] {
        try requireSession()
        listStoragesCount += 1
        return storages
    }

    var mockDeviceInfo = MTPDeviceInfo(
        manufacturer: "Nintendo", model: "Nintendo Switch Lite",
        deviceVersion: "23.6.0", serialNumber: "TESTSERIAL0001",
        friendlyName: "")

    func deviceInfo() async throws -> MTPDeviceInfo {
        try requireSession()
        return mockDeviceInfo
    }

    func list(storageID: UInt32, parentID: UInt32,
              onItem: @escaping @Sendable (MTPDaemonItem) -> Void) async throws -> (count: Int, skipped: Int) {
        try requireSession()
        listCount += 1
        if listHangsForParentID == parentID {
            listHangsForParentID = nil
            await withCheckedContinuation { continuation in
                listGateContinuation = continuation
            }
        }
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
        try requireSession()
        for items in children.values {
            if let found = items.first(where: { $0.id == itemID }) { return found }
        }
        throw MTPDaemonError(code: "NOT_FOUND", message: "不存在")
    }

    func resolve(storageID: UInt32, path: String) async throws -> (itemID: UInt32, isDirectory: Bool) {
        try requireSession()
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
        try requireSession()
        mkdirs.append(name)
        if mkdirHangsUntilCancel {
            mkdirHangsUntilCancel = false
            // 取消已先到（pendingCancel）：目录照建成功
            // 返回，模拟「取消发生在建目录 await 期间、
            // 目录随后建完」，不挂起等第二次取消。
            if pendingCancel {
                pendingCancel = false
                nextID += 1
                mkdirRecords.append(MkdirRecord(
                    name: name, storageID: storageID,
                    parentID: parentID, itemID: nextID))
                return (nextID, false)
            }
            let result = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<(UInt32, Bool), Error>) in
                mkdirContinuation = continuation
                // 注册与记账同临界区复查：取消若在注册前
                // 一瞬到达并记了账，这里立即兑现，不丢唤醒。
                if pendingCancel {
                    pendingCancel = false
                    mkdirContinuation = nil
                    continuation.resume(returning: (999, false))
                }
            }
            mkdirRecords.append(MkdirRecord(
                name: name, storageID: storageID,
                parentID: parentID, itemID: result.0))
            return result
        }
        // 非挂起 mkdir 不消费陈旧 pendingCancel，清掉防误伤下一挂起。
        pendingCancel = false
        if let existing = (children[parentID] ?? []).first(where: { $0.name == name }) {
            mkdirRecords.append(MkdirRecord(
                name: name, storageID: storageID,
                parentID: parentID, itemID: existing.id))
            return (existing.id, true)
        }
        nextID += 1
        children[parentID, default: []].append(
            MTPDaemonItem(id: nextID, parentID: parentID, storageID: storageID,
                          isDirectory: true, size: 0, modificationDate: 0,
                          fileType: 0, name: name))
        mkdirRecords.append(MkdirRecord(
            name: name, storageID: storageID,
            parentID: parentID, itemID: nextID))
        return (nextID, false)
    }

    func upload(storageID: UInt32, parentID: UInt32, name: String, stagingName: String,
                size: UInt64, overwrite: MTPOverwriteMode,
                onProgress: @escaping @Sendable (UInt64, UInt64) -> Void) async throws -> (itemID: UInt32, replaced: Bool, skipped: Bool) {
        try requireSession()
        uploads.append(UploadRecord(name: name, overwrite: overwrite,
                                    storageID: storageID, parentID: parentID))
        if failUploadNames.contains(name) {
            throw MTPDaemonError(code: "IO_ERROR", message: "模拟失败")
        }
        if uploadHangsUntilCancel {
            onProgress(size / 2, size)
            // 取消先于注册到达：立即以取消错误收尾，
            // 不挂起等第二次取消（丢失唤醒回归）。
            if pendingCancel {
                pendingCancel = false
                throw cancelError()
            }
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                uploadContinuation = continuation
                if pendingCancel {
                    pendingCancel = false
                    uploadContinuation = nil
                    continuation.resume(throwing: cancelError())
                }
            }
        } else {
            // 非挂起上传不消费陈旧 pendingCancel。
            pendingCancel = false
        }
        onProgress(size, size)
        nextID += 1
        return (nextID, overwrite == .replace, false)
    }

    func download(itemID: UInt32, stagingName: String,
                  onProgress: @escaping @Sendable (UInt64, UInt64) -> Void) async throws -> UInt64 {
        try requireSession()
        let url = staging.appendingPathComponent(stagingName)
        try Data("mock".utf8).write(to: url)
        onProgress(4, 4)
        return 4
    }

    func delete(itemID: UInt32, recursive: Bool,
                onProgressCount: @escaping @Sendable (Int) -> Void) async throws -> Int {
        try requireSession()
        deletes.append(itemID)
        onProgressCount(1)
        return 1
    }

    func rename(itemID: UInt32, newName: String) async throws {
        try requireSession()
    }

    private func cancelError() -> MTPDaemonError {
        if cancelErrorCode == "DEVICE_GONE" {
            // 会话真失效：重连前一切设备操作都抛
            // DEVICE_GONE，只保留旧状态过不了关。
            sessionValid = false
        }
        return MTPDaemonError(code: cancelErrorCode,
                              message: cancelMessage)
    }

    func cancelCurrent() {
        var delivered = false
        if let continuation = uploadContinuation {
            uploadContinuation = nil
            continuation.resume(throwing: cancelError())
            delivered = true
        }
        // 建目录在取消后仍成功返回，验证状态层 await 边界校验
        if let continuation = mkdirContinuation {
            mkdirContinuation = nil
            continuation.resume(returning: (999, false))
            delivered = true
        }
        if !delivered,
           uploadHangsUntilCancel || mkdirHangsUntilCancel {
            // 挂起操作还没把 continuation 注册好取消就到：
            // 记账，注册时立即兑现，绝不丢唤醒永久挂起。
            // 没挂起武装时不记账，免得陈旧取消误伤下一次传输。
            pendingCancel = true
            if cancelErrorCode == "DEVICE_GONE" {
                sessionValid = false
            }
        }
    }

    func quit() async {
        running = false
        sessionValid = false
        pendingCancel = false
    }
}
