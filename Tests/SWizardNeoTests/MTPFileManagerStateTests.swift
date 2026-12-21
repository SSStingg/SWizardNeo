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
        // 默认关包间间隔，免得每个多包测试都真等 5 秒；
        // 专测间隔的用例自己注入。
        state.installPackageGap = .zero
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
        XCTAssertEqual(Set(daemon.uploads.map(\.name)),
                       ["[UPD][v1.0.2].nsz", "[010061701DB38800][v0].xci"])
        XCTAssertTrue(daemon.uploads.allSatisfy {
            $0.storageID == sdInstall.id
                && $0.parentID == MTPDaemonCodec.rootParentID
        })
        XCTAssertEqual(Set(state.uploadQueue.map(\.name)),
                       ["[UPD][v1.0.2].nsz", "[010061701DB38800][v0].xci"])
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
        XCTAssertEqual(Set(state.uploadQueue.map(\.name)),
                       ["[UPD][v1.0.2].nsz", "[010061701DB38800][v0].xci"])
        XCTAssertFalse(state.uploadQueue.contains { $0.name == "岩仓亚里亚" })
        XCTAssertEqual(state.uploadQueue.map(\.status), [.done, .done])
        XCTAssertTrue(daemon.mkdirs.isEmpty)
        XCTAssertEqual(Set(daemon.uploads.map(\.name)),
                       ["[UPD][v1.0.2].nsz", "[010061701DB38800][v0].xci"])
        XCTAssertEqual(state.uploadSummaryPrompt?.succeeded, 2)
        XCTAssertEqual(state.uploadSummaryPrompt?.skipped, 0)
    }

    /// 不预先拒绝：合并包已含更新也两包都传先装；
    /// 更新包被 DBI 拒绝失败后，汇总逐项写清原因
    /// （主程序包内已包含此更新），不只显「失败」。
    func testSDInstallMergedPackageFailureReasonInSummary() async throws {
        let (state, daemon, _) = makeState()
        state.installRetryDelays = [.milliseconds(1)]
        state.installPackageGap = .zero
        await state.connect()
        let sdInstall = state.storages.first { $0.kind == .sdInstall }!
        await state.selectStorage(sdInstall)
        let merged = try makeTempDataFile(
            name: "merged.xci", data: Self.mergedXCIData())
        let upd = try makeTempDataFile(
            name: "upd.nsz", data: Self.updateNSZData())
        defer { [merged, upd].forEach {
            try? FileManager.default.removeItem(at: $0) } }
        // 更新包被拒两次（首次+重试一次）后判失败
        daemon.failUploadTimes = ["upd.nsz": 2]
        await state.upload(urls: [upd, merged])
        // 本体先传、更新包也真传了（不预先跳过）
        XCTAssertEqual(daemon.uploads.map(\.name),
                       ["merged.xci", "upd.nsz", "upd.nsz"])
        XCTAssertEqual(state.uploadQueue.first { $0.name == "upd.nsz" }?.status,
                       .failed)
        XCTAssertEqual(state.uploadQueue.first { $0.name == "merged.xci" }?.status,
                       .done)
        XCTAssertEqual(state.uploadSummaryPrompt?.succeeded, 1)
        XCTAssertEqual(state.uploadSummaryPrompt?.failed, 1)
        XCTAssertEqual(state.uploadSummaryPrompt?.skipped, 0)
        XCTAssertTrue(state.uploadSummaryPrompt?.failedItems.first?
            .reason.contains("主程序包内已包含此更新") == true)
        XCTAssertTrue(state.uploadQueue.first { $0.name == "upd.nsz" }?
            .failureReason?.contains("主程序包内已包含此更新") == true)
    }

    /// 回归：安装入口第二包被 DBI 以 PTP 2002 拒绝（上一包
    /// 还在安装收尾）必须自动等待重试，不能直接判失败
    /// （真机：XCI 传完后 UPD NSZ 立即 2002 失败）。
    func testSDInstallRetriesPackageRejectedWith2002() async throws {
        let (state, daemon, _) = makeState()
        state.installRetryDelays = [.milliseconds(1), .milliseconds(1)]
        await state.connect()
        let sdInstall = state.storages.first { $0.kind == .sdInstall }!
        await state.selectStorage(sdInstall)
        daemon.failUploadTimes = ["[UPD][v1.0.2][010061701DB38800][v131072].nsz": 2]
        let body = try makeTempFile(
            name: "[010061701DB38800][v0].xci", contents: "body")
        let upd = try makeTempFile(
            name: "[UPD][v1.0.2][010061701DB38800][v131072].nsz",
            contents: "upd")
        defer { [body, upd].forEach {
            try? FileManager.default.removeItem(at: $0) } }
        // 故意更新包排前面拖入：语义排序必须本体先传
        await state.upload(urls: [upd, body])
        XCTAssertEqual(daemon.uploads.map(\.name), [
            "[010061701DB38800][v0].xci",
            "[UPD][v1.0.2][010061701DB38800][v131072].nsz",
            "[UPD][v1.0.2][010061701DB38800][v131072].nsz",
            "[UPD][v1.0.2][010061701DB38800][v131072].nsz",
        ])
        XCTAssertEqual(Set(state.uploadQueue.map(\.status)), [.done])
        XCTAssertEqual(state.uploadSummaryPrompt?.succeeded, 2)
        XCTAssertEqual(state.uploadSummaryPrompt?.failed, 0)
    }

    /// 包间间隔 + 报错重试确认：上一包传完先等间隔再传
    /// 下一包；等满仍被 2002 拒绝则退避重试，被接受才
    /// 算收尾。紧接着再拖一批同样先等满间隔（跨批）。
    func testSDInstallWaitsBetweenPackagesAndRetriesIfStillRejected() async throws {
        let (state, daemon, _) = makeState()
        state.installPackageGap = .milliseconds(300)
        state.installRetryDelays = [.milliseconds(1)]
        await state.connect()
        let sdInstall = state.storages.first { $0.kind == .sdInstall }!
        await state.selectStorage(sdInstall)
        daemon.failUploadTimes = ["[UPD][v1.0.2].nsz": 1]
        let body = try makeTempFile(
            name: "[010061701DB38800][v0].xci", contents: "body")
        let upd = try makeTempFile(
            name: "[UPD][v1.0.2].nsz", contents: "upd")
        let dlc = try makeTempFile(
            name: "[010061701DB38801][v0].nsp", contents: "dlc")
        defer { [body, upd, dlc].forEach {
            try? FileManager.default.removeItem(at: $0) } }
        await state.upload(urls: [upd, body])
        XCTAssertEqual(daemon.uploads.map(\.name), [
            "[010061701DB38800][v0].xci",
            "[UPD][v1.0.2].nsz",
            "[UPD][v1.0.2].nsz",
        ])
        // 第二包首次试传距上一包传完至少隔了包间间隔
        // （留 20ms 时钟容差）。
        XCTAssertGreaterThanOrEqual(
            daemon.uploads[1].startedAt
                .timeIntervalSince(daemon.uploads[0].startedAt),
            0.28)
        XCTAssertEqual(state.uploadSummaryPrompt?.succeeded, 2)
        XCTAssertEqual(state.uploadSummaryPrompt?.failed, 0)
        // 跨批：上一批刚传完立刻再拖，同样先等满间隔。
        await state.upload(urls: [dlc])
        XCTAssertEqual(daemon.uploads.last?.name,
                       "[010061701DB38801][v0].nsp")
        XCTAssertGreaterThanOrEqual(
            daemon.uploads[3].startedAt
                .timeIntervalSince(daemon.uploads[2].startedAt),
            0.28)
        // 单文件成功不弹汇总，看队列状态。
        XCTAssertEqual(state.uploadQueue.map(\.status), [.done])
    }

    /// 普通目录不重试：MTP_ERROR 直接失败，不重复撞墙。
    func testSDCardUploadDoesNotRetryOnMTPError() async throws {
        let (state, daemon, _) = makeState()
        state.installRetryDelays = [.milliseconds(1)]
        await state.connect()
        daemon.failUploadTimes = ["a.txt": 1]
        let file = try makeTempFile(name: "a.txt", contents: "a")
        defer { try? FileManager.default.removeItem(at: file) }
        await state.upload(urls: [file])
        XCTAssertEqual(daemon.uploads.map(\.name), ["a.txt"])
        XCTAssertEqual(state.uploadQueue.map(\.status), [.failed])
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
        await first.value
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
        XCTAssertTrue(state.uploadSummaryPrompt?.skippedItems.first?
            .reason.contains("你选择跳过同名文件") == true)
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
        await uploadTask.value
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

    // MARK: - Helpers

    private func makeTempDataFile(name: String, data: Data) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    /// 最小 PFS0：只放票据名，供 PackageTitleIDs 读 Title ID。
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

    /// 合并 XCI：secure 分区含本体+更新两张票据。
    private static func mergedXCIData() -> Data {
        let secure = hfs0Data(entries: [
            // 真机形态：本体无票据，只有更新票据；
            // 本体+更新各一份 CNMT，共 2 份。
            ("aaaa.cnmt.nca", 16),
            ("bbbb.cnmt.nca", 16),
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
        pfs0Data(names: ["cccc.cnmt.nca",
            "010061701db388000000000000000011.tik"])
    }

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
        let storageID: UInt32
        let parentID: UInt32
        let startedAt: Date
    }

    private(set) var uploads: [UploadRecord] = []
    private(set) var mkdirs: [String] = []
    private(set) var deletes: [UInt32] = []
    private(set) var suspended = false
    private(set) var startCount = 0
    var resumeError: MTPDaemonError?
    /// 上传挂起直到 cancelCurrent（模拟大文件传输中取消）。
    var uploadHangsUntilCancel = false
    var failUploadNames: Set<String> = []
    /// 指定文件前 N 次上传抛 MTP_ERROR 2002（模拟 DBI 还在装
    /// 上一包时拒绝接收下一包），之后成功。
    var failUploadTimes: [String: Int] = [:]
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
        if mkdirHangsUntilCancel {
            mkdirHangsUntilCancel = false
            return try await withCheckedThrowingContinuation { continuation in
                mkdirContinuation = continuation
            }
        }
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
        uploads.append(UploadRecord(name: name, overwrite: overwrite,
                                    storageID: storageID, parentID: parentID,
                                    startedAt: Date()))
        if failUploadNames.contains(name) {
            throw MTPDaemonError(code: "IO_ERROR", message: "模拟失败")
        }
        if let remaining = failUploadTimes[name], remaining > 0 {
            failUploadTimes[name] = remaining - 1
            // 真机上 DBI 是收完数据才回 2002，进度早已报满；
            // mock 必须同样先报满再抛，否则测不出「已发字节
            // 守卫挡住重试」的回归。
            onProgress(size, size)
            throw MTPDaemonError(
                code: "MTP_ERROR",
                message: "上传失败：PTP Layer error 2002: Could not send object")
        }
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
        // 建目录在取消后仍成功返回，验证状态层 await 边界校验
        mkdirContinuation?.resume(returning: (999, false))
        mkdirContinuation = nil
    }

    func quit() async { running = false }
}
