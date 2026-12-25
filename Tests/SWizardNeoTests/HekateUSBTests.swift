import XCTest
@testable import SWizardNeo
import Localization

@MainActor
final class HekateUSBTests: XCTestCase {
    override func setUp() { super.setUp(); L10n.setCurrent(.zhHans) }

    /// 列目录/改名/删除统计走后台，测试轮询等结果。
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: - 卷识别

    private func candidate(name: String, path: String = "/Volumes/X",
                           children: Set<String> = [],
                           removable: Bool = true, ejectable: Bool = true,
                           uuid: String? = nil) -> HekateVolumeCandidate {
        HekateVolumeCandidate(name: name, path: path, childNames: children,
                              isRemovable: removable, isEjectable: ejectable,
                              volumeUUID: uuid)
    }

    func testDetectorMatchesSwitchSDVolumeName() {
        XCTAssertTrue(HekateVolumeDetector.isSwitchSD(
            candidate(name: "SWITCH SD")))
        XCTAssertTrue(HekateVolumeDetector.isSwitchSD(
            candidate(name: "switch sd", children: ["Nintendo"])))
    }

    func testDetectorMatchesAtmosphereAndBootloader() {
        XCTAssertTrue(HekateVolumeDetector.isSwitchSD(
            candidate(name: "Untitled",
                      children: ["atmosphere", "bootloader", "switch", "Nintendo"])))
        XCTAssertTrue(HekateVolumeDetector.isSwitchSD(
            candidate(name: "NO NAME", children: ["Atmosphere", "Bootloader"])))
    }

    func testDetectorRejectsOrdinaryVolumes() {
        XCTAssertFalse(HekateVolumeDetector.isSwitchSD(
            candidate(name: "Macintosh HD", children: ["Applications", "Users"])))
        XCTAssertFalse(HekateVolumeDetector.isSwitchSD(
            candidate(name: "USB DISK", children: ["atmosphere"])))
        XCTAssertFalse(HekateVolumeDetector.isSwitchSD(
            candidate(name: "USB DISK", children: ["bootloader"])))
    }

    func testDetectorRejectsInternalVolumes() {
        // 内置盘哪怕卷名/目录都像 SD 卡也不认
        XCTAssertFalse(HekateVolumeDetector.isSwitchSD(
            candidate(name: "SWITCH SD", removable: false, ejectable: false)))
        XCTAssertFalse(HekateVolumeDetector.isSwitchSD(
            candidate(name: "Backup",
                      children: ["atmosphere", "bootloader"],
                      removable: false, ejectable: false)))
        // 可移除或可弹出满足其一即可
        XCTAssertTrue(HekateVolumeDetector.isSwitchSD(
            candidate(name: "SWITCH SD", removable: true, ejectable: false)))
        XCTAssertTrue(HekateVolumeDetector.isSwitchSD(
            candidate(name: "SWITCH SD", removable: false, ejectable: true)))
    }

    func testDetectorPickReturnsFirstSwitchSD() {
        let candidates = [
            candidate(name: "Macintosh HD", path: "/",
                      children: ["Applications"],
                      removable: false, ejectable: false),
            candidate(name: "SWITCH SD", path: "/Volumes/SWITCH SD",
                      children: ["atmosphere", "bootloader"]),
        ]
        XCTAssertEqual(HekateVolumeDetector.pick(candidates)?.path,
                       "/Volumes/SWITCH SD")
        XCTAssertNil(HekateVolumeDetector.pick([candidates[0]]))
    }

    func testDetectorPickPrefersCurrentVolumeAndExactName() {
        let structureMatch = candidate(
            name: "Untitled", path: "/Volumes/Untitled",
            children: ["atmosphere", "bootloader"], uuid: "UUID-A")
        let nameMatch = candidate(
            name: "SWITCH SD", path: "/Volumes/SWITCH SD", uuid: "UUID-B")
        // 无当前卷时精确卷名优先
        XCTAssertEqual(HekateVolumeDetector.pick(
            [structureMatch, nameMatch])?.volumeUUID, "UUID-B")
        // 有当前卷时保持当前卷，不跳卡
        XCTAssertEqual(HekateVolumeDetector.pick(
            [structureMatch, nameMatch], preferringUUID: "UUID-A")?.volumeUUID,
            "UUID-A")
    }

    func testVolumeIdentityByUUID() {
        let first = HekateVolume(url: URL(fileURLWithPath: "/Volumes/SWITCH SD"),
                                 name: "SWITCH SD", totalBytes: 0, freeBytes: 0,
                                 volumeUUID: "UUID-A")
        let remounted = HekateVolume(
            url: URL(fileURLWithPath: "/Volumes/SWITCH SD 1"),
            name: "SWITCH SD", totalBytes: 0, freeBytes: 0, volumeUUID: "UUID-A")
        let otherCard = HekateVolume(
            url: URL(fileURLWithPath: "/Volumes/SWITCH SD"),
            name: "SWITCH SD", totalBytes: 0, freeBytes: 0, volumeUUID: "UUID-B")
        XCTAssertTrue(first.isSameVolume(as: remounted))
        XCTAssertFalse(first.isSameVolume(as: otherCard))
    }

    func testFileNameValidatorFATRules() {
        XCTAssertNil(HekateFileNameValidator.validate("atmosphere"))
        XCTAssertNil(HekateFileNameValidator.validate("金手指 1.2.txt"))
        XCTAssertNotNil(HekateFileNameValidator.validate(""))
        XCTAssertNotNil(HekateFileNameValidator.validate("a/b"))
        XCTAssertNotNil(HekateFileNameValidator.validate("a:b"))
        XCTAssertNotNil(HekateFileNameValidator.validate("a?b"))
        XCTAssertNotNil(HekateFileNameValidator.validate("trailing."))
        XCTAssertNotNil(HekateFileNameValidator.validate("trailing "))
        XCTAssertNotNil(HekateFileNameValidator.validate("CON"))
        XCTAssertNotNil(HekateFileNameValidator.validate("con.txt"))
        XCTAssertNotNil(HekateFileNameValidator.validate("COM1"))
        XCTAssertNotNil(HekateFileNameValidator.validate("LPT9.ini"))
        XCTAssertNil(HekateFileNameValidator.validate("CONSOLE"))
        XCTAssertNotNil(HekateFileNameValidator.validate(
            String(repeating: "a", count: 256)))
    }

    // MARK: - 本地文件操作（临时目录当 SD 卡）

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hekate-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    func testUploadLogsEveryStepAndEmptyFailsLoudly() async throws {
        let root = try makeTempDirectory()
        let source = try makeTempDirectory()
        let payload = source.appendingPathComponent("untitled.txt")
        try Data("hi".utf8).write(to: payload)
        var logs: [String] = []
        let state = HekateUSBState(
            preferences: InMemoryPreferencesStore(),
            logHandler: { message, _ in logs.append(message) })
        state.adoptVolume(url: root, name: "SWITCH SD")
        await state.upload(urls: [])
        XCTAssertNotNil(state.errorMessage)
        XCTAssertTrue(logs.contains { $0.contains("文件列表为空") })
        await state.upload(urls: [payload])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("untitled.txt").path))
        XCTAssertTrue(logs.contains { $0.contains("收到上传请求") })
        XCTAssertTrue(logs.contains { $0.contains("传输完成") })
    }

    func testZeroByteUploadCompletesWithoutStatistics() async throws {
        let root = try makeTempDirectory()
        let source = try makeTempDirectory()
        let payload = source.appendingPathComponent("untitled.txt")
        try Data().write(to: payload)
        var logs: [String] = []
        let state = HekateUSBState(
            preferences: InMemoryPreferencesStore(),
            logHandler: { message, _ in logs.append(message) })
        state.adoptVolume(url: root, name: "SWITCH SD")
        await state.upload(urls: [payload])
        let copied = root.appendingPathComponent("untitled.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied.path))
        XCTAssertEqual(try Data(contentsOf: copied).count, 0)
        XCTAssertNil(state.transfer)
        XCTAssertNil(state.errorMessage)
        XCTAssertTrue(logs.contains { $0.contains("传输完成") })
    }

    func testRaceBlockingWatchdogTimesOut() async {
        let fast = await HekateUSBState.raceBlocking(seconds: 5) { 42 }
        XCTAssertEqual(fast, 42)
        let started = Date()
        let slow = await HekateUSBState.raceBlocking(seconds: 0.05) {
            Thread.sleep(forTimeInterval: 0.5)
            return 42
        }
        XCTAssertNil(slow)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.4)
    }

    func testCancelResetsTransferImmediately() throws {
        let root = try makeTempDirectory()
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        state.transfer = HekateUSBState.TransferState(
            title: "上传：untitled.txt", sent: 0, total: 0,
            startedAt: Date())
        state.cancelCurrentOperation()
        XCTAssertNil(state.transfer)
        XCTAssertFalse(state.isCancellingTransfer)
        XCTAssertFalse(state.isTransferring)
    }

    func testBrowseUploadRenameDelete() async throws {
        let root = try makeTempDirectory()
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("atmosphere"),
            withIntermediateDirectories: true)
        let source = try makeTempDirectory()
        let payload = source.appendingPathComponent("fusee.bin")
        try Data(repeating: 0xAB, count: 2048).write(to: payload)

        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        XCTAssertTrue(state.isConnected)
        await waitUntil { state.visibleItems.map(\.name) == ["atmosphere"] }
        XCTAssertEqual(state.visibleItems.map(\.name), ["atmosphere"])

        await state.upload(urls: [payload])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("fusee.bin").path))
        XCTAssertNil(state.transfer)

        state.beginCreateFolder()
        state.namePrompt?.text = "backup"
        state.submitNamePrompt()
        await waitUntil {
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("backup").path)
        }
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("backup").path))

        await waitUntil { state.visibleItems.contains { $0.name == "fusee.bin" } }
        let item = try XCTUnwrap(state.visibleItems.first { $0.name == "fusee.bin" })
        state.beginRename(item)
        state.namePrompt?.text = "payload.bin"
        state.submitNamePrompt()
        await waitUntil {
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("payload.bin").path)
                && state.visibleItems.contains { $0.name == "payload.bin" }
        }
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("payload.bin").path))

        let renamed = try XCTUnwrap(
            state.visibleItems.first { $0.name == "payload.bin" })
        state.requestDelete(items: [renamed])
        await waitUntil { state.deletePrompt != nil }
        XCTAssertEqual(state.deletePrompt?.fileCount, 1)
        state.confirmDelete()
        await waitUntil {
            !FileManager.default.fileExists(
                atPath: root.appendingPathComponent("payload.bin").path)
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("payload.bin").path))
    }

    func testHiddenFilesToggle() async throws {
        let root = try makeTempDirectory()
        try Data().write(to: root.appendingPathComponent(".DS_Store"))
        try Data().write(to: root.appendingPathComponent("boot.dat"))

        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        await waitUntil { state.visibleItems.map(\.name) == ["boot.dat"] }
        XCTAssertEqual(state.visibleItems.map(\.name), ["boot.dat"])
        state.showHiddenFiles = true
        XCTAssertEqual(Set(state.visibleItems.map(\.name)),
                       [".DS_Store", "boot.dat"])
    }

    func testUniqueURLKeepsBoth() throws {
        let root = try makeTempDirectory()
        let file = root.appendingPathComponent("config.ini")
        try Data().write(to: file)
        XCTAssertEqual(HekateUSBState.uniqueURL(for: file).lastPathComponent,
                       "config 2.ini")
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testSelfCopySkipsAndKeepsSource() async throws {
        let root = try makeTempDirectory()
        let file = root.appendingPathComponent("payload.bin")
        try Data(repeating: 0x11, count: 512).write(to: file)
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")

        await state.upload(urls: [file])
        XCTAssertNil(state.conflictPrompt)
        XCTAssertNil(state.transfer)
        XCTAssertEqual(try Data(contentsOf: file).count, 512)
    }

    func testReplaceKeepsOldFileUntilAtomicSwap() async throws {
        let root = try makeTempDirectory()
        let existing = root.appendingPathComponent("fusee.bin")
        let oldContents = Data(repeating: 0x01, count: 100)
        try oldContents.write(to: existing)
        let sourceDir = try makeTempDirectory()
        // 2GB 稀疏源文件：拷贝窗口足够宽，中途取消时
        // 旧文件必须完好。先删旧文件再直写目标的退化
        // 实现在这里必挂（取消后旧文件已没/只剩半成品）。
        let bigSource = sourceDir.appendingPathComponent("fusee.bin")
        XCTAssertTrue(FileManager.default.createFile(
            atPath: bigSource.path, contents: nil))
        let handle = try FileHandle(forWritingTo: bigSource)
        try handle.truncate(atOffset: 2 * 1024 * 1024 * 1024)
        try handle.close()

        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        var task = Task { await state.upload(urls: [bigSource]) }
        await waitUntil { state.conflictPrompt != nil }
        XCTAssertEqual(state.conflictPrompt?.existingIsDirectory, false)
        state.resolveConflict(.replace)

        // 等半成品临时文件出现且已有字节（拷贝真在进行），
        // 全程目标位置必须是旧文件原样：不消失、不变大小。
        var sawPartialWithBytes = false
        var destinationViolated = false
        for _ in 0..<5000 where !sawPartialWithBytes {
            let names = (try? FileManager.default
                .contentsOfDirectory(atPath: root.path)) ?? []
            if let partial = names.first(where: {
                $0.hasPrefix(".swz-partial-")
            }) {
                let size = (try? FileManager.default.attributesOfItem(
                    atPath: root.appendingPathComponent(partial).path))?[
                    .size] as? NSNumber
                if (size?.int64Value ?? 0) > 0 {
                    sawPartialWithBytes = true
                }
            }
            let destinationSize = (try? FileManager.default
                .attributesOfItem(atPath: existing.path))?[.size]
                as? NSNumber
            if destinationSize?.intValue != oldContents.count {
                destinationViolated = true
            }
            if !sawPartialWithBytes {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        XCTAssertTrue(sawPartialWithBytes,
                      "拷贝中途应能看到 .swz-partial- 半成品在写")
        XCTAssertFalse(destinationViolated,
                       "原子替换落位前旧文件不许消失或被截断")

        // 中途取消：旧文件逐字完好，半成品清掉。
        state.cancelCurrentOperation()
        await task.value
        await waitUntil { state.writeInFlight == 0 }
        XCTAssertEqual(state.writeInFlight, 0)
        XCTAssertEqual(try Data(contentsOf: existing), oldContents,
                       "中途取消后旧文件必须原样保留")
        var names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".swz-partial-") },
                       "取消后不留半成品：\(names)")
        XCTAssertFalse(names.contains { $0.hasPrefix(".swz-backup-") })

        // 正常替换完成：新内容落位，同样不留半成品。
        let smallSourceDir = try makeTempDirectory()
        let source = smallSourceDir.appendingPathComponent("fusee.bin")
        try Data(repeating: 0x02, count: 200).write(to: source)
        task = Task { await state.upload(urls: [source]) }
        await waitUntil { state.conflictPrompt != nil }
        state.resolveConflict(.replace)
        await task.value
        XCTAssertEqual(try Data(contentsOf: existing),
                       Data(repeating: 0x02, count: 200))
        names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".swz-partial-") })
    }

    func testFileVersusDirectoryReplaceNeedsSecondConfirm() async throws {
        let root = try makeTempDirectory()
        let folder = root.appendingPathComponent("payload.bin")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        try Data(repeating: 0x03, count: 10).write(
            to: folder.appendingPathComponent("inner.txt"))
        let sourceDir = try makeTempDirectory()
        let source = sourceDir.appendingPathComponent("payload.bin")
        try Data(repeating: 0x04, count: 50).write(to: source)

        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")

        // 第一次：二次确认选跳过，文件夹完好
        var task = Task { await state.upload(urls: [source]) }
        await waitUntil { state.conflictPrompt != nil }
        XCTAssertEqual(state.conflictPrompt?.existingIsDirectory, true)
        state.resolveConflict(.replace)
        await waitUntil { state.replaceDirectoryPrompt != nil }
        XCTAssertEqual(state.replaceDirectoryPrompt?.fileCount, 1)
        state.resolveReplaceDirectory(confirmed: false)
        await task.value
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("inner.txt").path))

        // 第二次：二次确认同意，文件夹被文件替换
        task = Task { await state.upload(urls: [source]) }
        await waitUntil { state.conflictPrompt != nil }
        state.resolveConflict(.replace)
        await waitUntil { state.replaceDirectoryPrompt != nil }
        state.resolveReplaceDirectory(confirmed: true)
        await task.value
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: folder.path, isDirectory: &isDirectory))
        XCTAssertFalse(isDirectory.boolValue)
        XCTAssertEqual(try Data(contentsOf: folder).count, 50)
    }

    func testCollectMissingSourceAbortsLoudly() async throws {
        let root = try makeTempDirectory()
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        await state.upload(urls: [root.appendingPathComponent("不存在.bin")])
        XCTAssertNotNil(state.errorMessage)
        XCTAssertTrue(state.errorMessage?.contains("收集不到") ?? false)
        XCTAssertNil(state.transfer)
    }

    func testCollectSymlinkCycleAbortsLoudly() async throws {
        let root = try makeTempDirectory()
        let sourceDir = try makeTempDirectory()
        try Data().write(to: sourceDir.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(
            at: sourceDir.appendingPathComponent("loop"),
            withDestinationURL: sourceDir)
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        await state.upload(urls: [sourceDir])
        XCTAssertTrue(state.errorMessage?.contains("链接环") ?? false)
        XCTAssertNil(state.transfer)
    }

    func testRenameRejectsFATReservedName() async throws {
        let root = try makeTempDirectory()
        let file = root.appendingPathComponent("payload.bin")
        try Data().write(to: file)
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        await waitUntil { !state.visibleItems.isEmpty }
        let item = try XCTUnwrap(state.visibleItems.first)
        state.beginRename(item)
        state.namePrompt?.text = "CON.txt"
        state.submitNamePrompt()
        XCTAssertNotNil(state.namePrompt?.error)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testNavigateOutsideVolumeRejected() throws {
        let root = try makeTempDirectory()
        let outside = try makeTempDirectory()
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        let item = HekateLocalItem(url: outside, name: outside.lastPathComponent,
                                   isDirectory: true, size: 0,
                                   modificationDate: nil)
        state.navigate(into: item)
        XCTAssertEqual(state.currentURL, root)
        XCTAssertFalse(state.isWithinVolume(outside))
        XCTAssertTrue(state.isWithinVolume(root))
    }

    func testRefreshSweepsPartialResidue() async throws {
        let root = try makeTempDirectory()
        let partial = root.appendingPathComponent(".swz-partial-\(UUID().uuidString)")
        try Data(repeating: 0x01, count: 10).write(to: partial)
        try Data().write(to: root.appendingPathComponent("boot.dat"))
        var logs: [String] = []
        let state = HekateUSBState(
            preferences: InMemoryPreferencesStore(),
            logHandler: { message, _ in logs.append(message) })
        state.adoptVolume(url: root, name: "SWITCH SD")
        await waitUntil {
            !FileManager.default.fileExists(atPath: partial.path)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("boot.dat").path))
        XCTAssertTrue(logs.contains { $0.contains("清扫半成品残留") })
    }

    func testTrackedRaceBlockingCountsUntilWorkerReallyExits() async {
        // 超时返回后后台写仍在跑：计数不减，弹出等真收尾
        let counter = InFlightCounter()
        let result = await HekateUSBState.raceBlockingTracked(
            seconds: 0.05, counter: counter) {
            Thread.sleep(forTimeInterval: 0.4)
            return 42
        }
        XCTAssertNil(result)
        XCTAssertEqual(counter.current, 1)
        for _ in 0..<100 where counter.current > 0 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(counter.current, 0)
    }

    /// 忙时确认升级：预览作废不保留，忙完重新生成，
    /// 不拿陈旧清单删忙时新放的文件。
    func testUpgradePreviewDiscardedWhenBusyAtConfirm() async throws {
        let base = try makeTempDirectory()
        let sd = base.appendingPathComponent("sd", isDirectory: true)
        let pack = base.appendingPathComponent("pack", isDirectory: true)
        func write(_ root: URL, _ relative: String, _ contents: String) throws {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        try write(sd, "atmosphere/package3", "old")
        try write(sd, "bootloader/old.bin", "old")
        try write(pack, "atmosphere/package3", "new")
        try write(pack, "bootloader/update.bin", "new")

        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await state.prepareUpgrade(packURL: pack)
        XCTAssertNotNil(state.upgradePreview)

        // 确认时正忙：预览作废、卡上文件不动
        state.transfer = HekateUSBState.TransferState(
            title: "上传", sent: 0, total: 0, startedAt: Date())
        await state.confirmUpgrade()
        XCTAssertNil(state.upgradePreview)
        XCTAssertTrue(state.errorMessage?.contains("预览已作废") ?? false)
        XCTAssertEqual(
            try String(contentsOf: sd.appendingPathComponent(
                "atmosphere/package3"), encoding: .utf8), "old")

        // 忙完重新选整合包能生成新预览，不被旧清单卡住
        state.transfer = nil
        await state.prepareUpgrade(packURL: pack)
        XCTAssertNotNil(state.upgradePreview)
        state.cancelUpgradePreview()
    }

    /// 删除弹窗挂着期间同名条目被替换（模拟同路径换卡）：
    /// 身份对不上绝不删新条目，也不误报已删除。
    func testDeletePromptRefusesReplacedItemSamePath() async throws {
        let root = try makeTempDirectory()
        let victim = root.appendingPathComponent("victim.txt")
        try Data("old".utf8).write(to: victim)
        var logs: [String] = []
        let state = HekateUSBState(
            preferences: InMemoryPreferencesStore(),
            logHandler: { message, _ in logs.append(message) })
        state.adoptVolume(url: root, name: "SWITCH SD")
        await waitUntil { state.visibleItems.contains { $0.name == "victim.txt" } }
        let item = try XCTUnwrap(
            state.visibleItems.first { $0.name == "victim.txt" })
        state.requestDelete(items: [item])
        await waitUntil { state.deletePrompt != nil }
        XCTAssertFalse(state.deletePrompt?.itemIdentities.isEmpty ?? true)

        // 同路径换成另一个文件（先建后换，inode 必不同）
        let replacement = root.appendingPathComponent("replacement.txt")
        try Data("new".utf8).write(to: replacement)
        try FileManager.default.removeItem(at: victim)
        try FileManager.default.moveItem(at: replacement, to: victim)

        state.confirmDelete()
        await waitUntil { state.errorMessage != nil }
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "new")
        XCTAssertTrue(state.errorMessage?.contains("删除失败") ?? false)
        XCTAssertTrue(logs.contains { $0.contains("条目已变化或已换卡，未删除") })
        XCTAssertFalse(logs.contains { $0.contains("已删除 1 项") })
    }

    /// 迟到的内部「停止」只决议自己那一代弹窗，
    /// 不误杀新一轮传输的冲突/替换目录弹窗。
    func testStaleConflictStopDoesNotKillNewQueue() async throws {
        let root = try makeTempDirectory()
        let existing = root.appendingPathComponent("fusee.bin")
        try Data(repeating: 0x01, count: 10).write(to: existing)
        let sourceDir = try makeTempDirectory()
        let source = sourceDir.appendingPathComponent("fusee.bin")
        try Data(repeating: 0x02, count: 20).write(to: source)
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")

        // 第一轮冲突弹窗被取消传输决议掉
        var task = Task { await state.upload(urls: [source]) }
        await waitUntil { state.conflictPrompt != nil }
        state.cancelCurrentOperation()
        await task.value
        XCTAssertNil(state.conflictPrompt)

        // 第二轮新弹窗：上一代的迟到停止不许误杀
        task = Task { await state.upload(urls: [source]) }
        await waitUntil { state.conflictPrompt != nil }
        state.resolveConflict(.stop, generation: 1)
        XCTAssertNotNil(state.conflictPrompt)
        state.resolveConflict(.skip)
        await task.value
        XCTAssertEqual(try Data(contentsOf: existing).count, 10)

        // 替换目录二次确认同理
        let folder = root.appendingPathComponent("payload.bin")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        let payloadSource = sourceDir.appendingPathComponent("payload.bin")
        try Data(repeating: 0x03, count: 5).write(to: payloadSource)
        task = Task { await state.upload(urls: [payloadSource]) }
        await waitUntil { state.conflictPrompt != nil }
        state.resolveConflict(.replace)
        await waitUntil { state.replaceDirectoryPrompt != nil }
        state.resolveReplaceDirectory(confirmed: false, generation: 1)
        XCTAssertNotNil(state.replaceDirectoryPrompt)
        state.resolveReplaceDirectory(confirmed: false)
        await task.value
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: folder.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    /// 可见项只剩保留文件夹时点全选：状态不是全选，
    /// 手动勾选不被误清，并有反馈。
    func testSelectAllOnlyKeepFoldersKeepsManualSelection() async throws {
        let root = try makeTempDirectory()
        for name in ["switch", "Nintendo", "emuMMC"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name),
                withIntermediateDirectories: true)
        }
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        await waitUntil { state.visibleItems.count == 3 }
        let emuMMC = try XCTUnwrap(
            state.visibleItems.first { $0.name == "emuMMC" })
        state.toggleCheckboxSelection(emuMMC)
        XCTAssertEqual(state.visibleSelectionState, .some)

        state.toggleSelectAllVisible()
        XCTAssertEqual(state.selectedItems.map(\.name), ["emuMMC"])
        XCTAssertEqual(state.visibleSelectionState, .some)
        XCTAssertTrue(state.errorMessage?.contains("保留文件夹") ?? false)
    }

    /// 符号链接目标写成大小写别名指向目标目录：
    /// 大小写不敏感卷上也必须识别绕入并中止。
    func testSymlinkCaseAliasIntoDestinationAborted() async throws {
        let root = try makeTempDirectory()
        let aliasPath = root.path.uppercased()
        try XCTSkipUnless(
            aliasPath != root.path
                && FileManager.default.fileExists(atPath: aliasPath),
            "大小写敏感文件系统上无大小写别名，跳过")
        let sourceDir = try makeTempDirectory()
        try Data().write(to: sourceDir.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(
            at: sourceDir.appendingPathComponent("loop"),
            withDestinationURL: URL(fileURLWithPath: aliasPath))
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        await state.upload(urls: [sourceDir])
        // collect 与下载共用，文案是通用「目标目录」；
        // 带 SD 卡字样的是升级包收集那条。
        XCTAssertTrue(
            state.errorMessage?.contains("符号链接且指向目标目录") ?? false)
        XCTAssertNil(state.transfer)
    }

    /// 用户主动操作被拒绝必须有界面反馈，不许静默无反应。
    func testSilentRejectionsGiveFeedback() async throws {
        let root = try makeTempDirectory()
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        let item = HekateLocalItem(
            url: root.appendingPathComponent("sub"), name: "sub",
            isDirectory: true, size: 0, modificationDate: nil)

        state.beginCreateFolder()
        XCTAssertTrue(state.errorMessage?.contains("未检测到 SD 卡") ?? false)
        state.requestDelete(items: [])
        XCTAssertTrue(state.errorMessage?.contains("没有选中") ?? false)
        state.navigateToBreadcrumb(index: nil)
        XCTAssertTrue(state.errorMessage?.contains("未检测到 SD 卡") ?? false)

        state.adoptVolume(url: root, name: "SWITCH SD")
        state.transfer = HekateUSBState.TransferState(
            title: "上传", sent: 0, total: 0, startedAt: Date())
        state.beginCreateFolder()
        XCTAssertNil(state.namePrompt)
        XCTAssertTrue(
            state.errorMessage?.contains("传输中不能新建或改名") ?? false)
        state.beginRename(item)
        XCTAssertNil(state.namePrompt)
        XCTAssertTrue(
            state.errorMessage?.contains("传输中不能新建或改名") ?? false)
        state.requestDelete(items: [item])
        XCTAssertNil(state.deletePrompt)
        XCTAssertTrue(state.errorMessage?.contains("传输中不能删除") ?? false)
        state.navigate(into: item)
        XCTAssertEqual(state.currentURL, root)
        XCTAssertTrue(state.errorMessage?.contains("已有传输在进行") ?? false)
        state.transfer = nil
    }


    // MARK: - 删除统计代次 / 写纪元 / 身份

    private func makeUpgradeFixture() throws
        -> (sd: URL, pack: URL) {
        let base = try makeTempDirectory()
        let sd = base.appendingPathComponent("sd", isDirectory: true)
        let pack = base.appendingPathComponent("pack", isDirectory: true)
        func write(_ root: URL, _ relative: String,
                   _ contents: String) throws {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        try write(sd, "atmosphere/package3", "old")
        try write(sd, "bootloader/old.bin", "old")
        try write(pack, "atmosphere/package3", "new")
        try write(pack, "bootloader/update.bin", "new")
        return (sd, pack)
    }

    /// 连点删除：只有最后一次统计能弹窗，旧统计不覆盖新弹窗。
    func testRapidDeleteRequestsOnlyLatestPromptWins() async throws {
        let root = try makeTempDirectory()
        for name in ["a.txt", "b.txt"] {
            try Data(name.utf8).write(
                to: root.appendingPathComponent(name))
        }
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        await waitUntil { state.visibleItems.count == 2 }
        let a = try XCTUnwrap(state.visibleItems.first { $0.name == "a.txt" })
        let b = try XCTUnwrap(state.visibleItems.first { $0.name == "b.txt" })
        // 同步连点：两次统计都在后台，旧的迟到必须丢弃
        state.requestDelete(items: [a])
        state.requestDelete(items: [b])
        await waitUntil { state.deletePrompt != nil }
        // 再等一会，确认旧统计没有随后覆盖
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(state.deletePrompt?.items.map(\.name), ["b.txt"])
        XCTAssertNil(state.errorMessage)
        state.cancelDeletePrompt()
    }

    /// 统计期间条目被替换：身份在请求时已同步捕获，
    /// 弹窗作废并报错，不删新条目。
    func testDeleteStatsIdentityChangeDiscardsPrompt() async throws {
        let root = try makeTempDirectory()
        let victim = root.appendingPathComponent("victim.txt")
        try Data("old".utf8).write(to: victim)
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        await waitUntil { state.visibleItems.contains { $0.name == "victim.txt" } }
        let item = try XCTUnwrap(
            state.visibleItems.first { $0.name == "victim.txt" })
        state.requestDelete(items: [item])
        // 同步替换（统计任务还没机会跑）：身份已变
        let replacement = root.appendingPathComponent("replacement.txt")
        try Data("new".utf8).write(to: replacement)
        try FileManager.default.removeItem(at: victim)
        try FileManager.default.moveItem(at: replacement, to: victim)
        await waitUntil { state.errorMessage != nil }
        XCTAssertNil(state.deletePrompt)
        XCTAssertTrue(state.errorMessage?.contains("已作废") ?? false)
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "new")
    }

    /// 统计期间有写操作开始（改名）：写纪元变化，
    /// 删除弹窗作废并报错。
    func testDeleteStatsWriteDuringStatsDiscardsPrompt() async throws {
        let root = try makeTempDirectory()
        for name in ["victim.txt", "other.txt"] {
            try Data(name.utf8).write(
                to: root.appendingPathComponent(name))
        }
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        await waitUntil { state.visibleItems.count == 2 }
        let victim = try XCTUnwrap(
            state.visibleItems.first { $0.name == "victim.txt" })
        let other = try XCTUnwrap(
            state.visibleItems.first { $0.name == "other.txt" })
        state.requestDelete(items: [victim])
        // 同步提交改名：写开始即递增写纪元
        state.beginRename(other)
        state.namePrompt?.text = "renamed.txt"
        state.submitNamePrompt()
        await waitUntil { state.errorMessage != nil }
        XCTAssertNil(state.deletePrompt)
        XCTAssertTrue(state.errorMessage?.contains("已作废") ?? false)
        await waitUntil {
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("renamed.txt").path)
        }
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("victim.txt").path))
    }

    /// confirmDelete 忙时保留弹窗，忙完可直接再确认；
    /// 卷变才作废弹窗。
    func testConfirmDeleteBusyRetainsPromptVolumeChangeDiscards() async throws {
        let root = try makeTempDirectory()
        let victim = root.appendingPathComponent("victim.txt")
        try Data("old".utf8).write(to: victim)
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        await waitUntil { state.visibleItems.contains { $0.name == "victim.txt" } }
        let item = try XCTUnwrap(
            state.visibleItems.first { $0.name == "victim.txt" })
        state.requestDelete(items: [item])
        await waitUntil { state.deletePrompt != nil }

        state.transfer = HekateUSBState.TransferState(
            title: "上传", sent: 0, total: 0, startedAt: Date())
        state.confirmDelete()
        XCTAssertNotNil(state.deletePrompt)
        XCTAssertTrue(state.errorMessage?.contains("传输中不能删除") ?? false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))

        state.transfer = nil
        state.confirmDelete()
        await waitUntil {
            !FileManager.default.fileExists(atPath: victim.path)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: victim.path))
        await waitUntil { state.writeInFlight == 0 }

        // 卷变：弹窗作废，不删新卷同路径条目
        let otherRoot = try makeTempDirectory()
        let otherVictim = otherRoot.appendingPathComponent("victim.txt")
        try Data("other".utf8).write(to: otherVictim)
        try Data("back".utf8).write(to: victim)
        state.refresh()
        await waitUntil { state.visibleItems.contains { $0.name == "victim.txt" } }
        let back = try XCTUnwrap(
            state.visibleItems.first { $0.name == "victim.txt" })
        state.requestDelete(items: [back])
        await waitUntil { state.deletePrompt != nil }
        state.adoptVolume(url: otherRoot, name: "SWITCH SD")
        state.confirmDelete()
        XCTAssertNil(state.deletePrompt)
        XCTAssertTrue(state.errorMessage?.contains("卷已变化") ?? false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherVictim.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))
    }

    // MARK: - 升级预览作废

    /// 准备失败清旧预览：选了坏整合包，旧清单不能留着误确认。
    func testPrepareUpgradeFailureClearsOldPreview() async throws {
        let (sd, pack) = try makeUpgradeFixture()
        let badPack = try makeTempDirectory()
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await state.prepareUpgrade(packURL: pack)
        XCTAssertNotNil(state.upgradePreview)
        await state.prepareUpgrade(packURL: badPack)
        XCTAssertNil(state.upgradePreview)
        XCTAssertTrue(state.errorMessage?.contains("预览已作废") ?? false)
        // 确认无预览可执行，卡上旧文件不动
        await state.confirmUpgrade()
        XCTAssertEqual(
            try String(contentsOf: sd.appendingPathComponent(
                "atmosphere/package3"), encoding: .utf8), "old")
    }

    /// 预览挂着期间有写操作（上传）：预览立即作废，
    /// 之后确认升级不执行陈旧清单。
    func testWriteInvalidatesUpgradePreview() async throws {
        let (sd, pack) = try makeUpgradeFixture()
        let sourceDir = try makeTempDirectory()
        let payload = sourceDir.appendingPathComponent("extra.txt")
        try Data("extra".utf8).write(to: payload)
        var logs: [String] = []
        let state = HekateUSBState(
            preferences: InMemoryPreferencesStore(),
            logHandler: { message, _ in logs.append(message) })
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await state.prepareUpgrade(packURL: pack)
        XCTAssertNotNil(state.upgradePreview)
        await state.upload(urls: [payload])
        XCTAssertNil(state.upgradePreview)
        XCTAssertTrue(logs.contains { $0.contains("预览已作废") })
        await state.confirmUpgrade()
        XCTAssertEqual(
            try String(contentsOf: sd.appendingPathComponent(
                "atmosphere/package3"), encoding: .utf8), "old")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: sd.appendingPathComponent("extra.txt").path))
    }


    // MARK: - 一键升级自动备份 / 失败回滚

    private func makeBackupUpgradeFixture() throws
        -> (sd: URL, pack: URL, backupRoot: URL) {
        let base = try makeTempDirectory()
        let sd = base.appendingPathComponent("sd", isDirectory: true)
        let pack = base.appendingPathComponent("pack", isDirectory: true)
        let backupRoot = base.appendingPathComponent(
            "backups", isDirectory: true)
        func write(_ root: URL, _ relative: String,
                   _ contents: String) throws {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        try write(sd, "atmosphere/package3", "old-package3")
        try write(sd, "atmosphere/contents/0100/cheats/old.txt", "old-cheat")
        try write(sd, "bootloader/old.bin", "old-boot")
        try write(sd, "payload.bin", "old-payload")
        try write(sd, "switch/app.nro", "keep-switch")
        try write(sd, "Nintendo/game.dat", "keep-nintendo")
        try write(sd, "emuMMC/raw.bin", "keep-emummc")
        try write(sd, ".Spotlight-V100/index.db", "system")
        try write(pack, "atmosphere/package3", "new-package3")
        try write(pack, "atmosphere/contents/0100/cheats/old.txt", "pack-cheat")
        try write(pack, "atmosphere/contents/0100/cheats/new.txt", "new-cheat")
        try write(pack, "bootloader/update.bin", "new-boot")
        try write(pack, "payload.bin", "new-payload")
        try write(pack, "config/new.ini", "new-config")
        return (sd, pack, backupRoot)
    }

    private func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    /// 升级成功：旧文件先备份到 Backup-日期时间 并校验，
    /// 保留三文件夹与金手指不动，备份不含保留项。
    func testUpgradeSuccessCreatesVerifiedBackup() async throws {
        let (sd, pack, backupRoot) = try makeBackupUpgradeFixture()
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.upgradeBackupRootOverride = backupRoot
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await state.prepareUpgrade(packURL: pack)
        let preview = try XCTUnwrap(state.upgradePreview)
        XCTAssertGreaterThan(preview.backupFileCount, 0)
        XCTAssertGreaterThan(preview.backupBytes, 0)
        await state.confirmUpgrade()
        XCTAssertTrue(state.upgradeCompletedPrompt)
        XCTAssertNil(state.errorMessage)
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/package3")), "new-package3")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/contents/0100/cheats/old.txt")), "old-cheat")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/contents/0100/cheats/new.txt")), "new-cheat")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "switch/app.nro")), "keep-switch")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "Nintendo/game.dat")), "keep-nintendo")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "emuMMC/raw.bin")), "keep-emummc")
        let backup = try XCTUnwrap(state.lastUpgradeBackup)
        XCTAssertTrue(backup.folderName.hasPrefix("Backup-"))
        let cardRoot = backup.directory.appendingPathComponent("card-root")
        XCTAssertEqual(try read(cardRoot.appendingPathComponent(
            "atmosphere/package3")), "old-package3")
        XCTAssertEqual(try read(cardRoot.appendingPathComponent(
            "bootloader/old.bin")), "old-boot")
        XCTAssertEqual(try read(cardRoot.appendingPathComponent(
            "payload.bin")), "old-payload")
        for kept in ["switch", "Nintendo", "emuMMC",
                     "atmosphere/contents", ".Spotlight-V100"] {
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: cardRoot.appendingPathComponent(kept).path),
                "备份不应含 \(kept)")
        }
    }

    /// 升级中途拷贝失败（暂存法）：失败发生在第 1 步
    /// 传输进暂存，旧文件全程不动，暂存清理干净，
    /// 不需要回滚。
    func testUpgradeFailureRollsBackAutomatically() async throws {
        let (sd, pack, backupRoot) = try makeBackupUpgradeFixture()
        let unreadable = pack.appendingPathComponent(
            "zzzz-unreadable.bin")
        try Data("late".utf8).write(to: unreadable)
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.upgradeBackupRootOverride = backupRoot
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await state.prepareUpgrade(packURL: pack)
        XCTAssertNotNil(state.upgradePreview)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: unreadable.path)
        }
        await state.confirmUpgrade()
        XCTAssertFalse(state.upgradeCompletedPrompt)
        XCTAssertTrue(state.errorMessage?.contains(
            "zzzz-unreadable.bin") ?? false,
            "失败点必须是暂存传输：\(state.errorMessage ?? "nil")")
        XCTAssertTrue(state.errorMessage?.contains(
            "未删除卡上任何文件") ?? false)
        // 旧系统原样不动
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/package3")), "old-package3")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "bootloader/old.bin")), "old-boot")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "payload.bin")), "old-payload")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/contents/0100/cheats/old.txt")), "old-cheat")
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            sd.appendingPathComponent(
                "atmosphere/contents/0100/cheats/new.txt").path))
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "switch/app.nro")), "keep-switch")
        // 暂存与断点清理干净
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            sd.appendingPathComponent(
                UpgradeStagingEngine.stagingName).path))
        XCTAssertNil(UpgradeStagingEngine.loadJournal(
            backupRoot: backupRoot))
    }

    /// 备份失败：绝不删卡上文件，升级中止。
    func testUpgradeBackupFailureDeletesNothing() async throws {
        let (sd, pack, _) = try makeBackupUpgradeFixture()
        let blocker = try makeTempDirectory()
            .appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: blocker)
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.upgradeBackupRootOverride = blocker
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await state.prepareUpgrade(packURL: pack)
        XCTAssertNotNil(state.upgradePreview)
        await state.confirmUpgrade()
        XCTAssertFalse(state.upgradeCompletedPrompt)
        XCTAssertTrue(state.errorMessage?.contains("自动备份失败") ?? false)
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/package3")), "old-package3")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "bootloader/old.bin")), "old-boot")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "payload.bin")), "old-payload")
    }

    /// 备份清理窗删除备份：移到废纸篓（可恢复），状态
    /// 清掉。废纸篓里按唯一标记文件实证找到备份，
    /// 永久删除的退化实现必挂（旧版只看原路径消失，
    /// 永久删除也能过）。
    func testDeleteUpgradeBackupTrashesFolder() async throws {
        let root = try makeTempDirectory()
        let token = UUID().uuidString
        let backupDir = root.appendingPathComponent(
            "Backup-20261221-213800-\(token)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: backupDir, withIntermediateDirectories: true)
        try Data(token.utf8).write(
            to: backupDir.appendingPathComponent("marker.txt"))
        let trashURL = try FileManager.default.url(
            for: .trashDirectory, in: .userDomainMask,
            appropriateFor: backupDir, create: false)
        func findInTrash() -> URL? {
            let items = (try? FileManager.default
                .contentsOfDirectory(at: trashURL,
                                     includingPropertiesForKeys: nil)) ?? []
            return items.first { item in
                // 先按唯一 token 过滤名字，不翻用户废纸篓里
                // 无关条目的内容。
                guard item.lastPathComponent.contains(token) else {
                    return false
                }
                let marker = item.appendingPathComponent("marker.txt")
                return (try? String(contentsOf: marker, encoding: .utf8))
                    == token
            }
        }
        XCTAssertNil(findInTrash(), "删除前废纸篓不应有标记备份")

        var logs: [String] = []
        let state = HekateUSBState(
            preferences: InMemoryPreferencesStore(),
            logHandler: { message, _ in logs.append(message) })
        state.lastUpgradeBackup = UpgradeBackupInfo(
            directory: backupDir, fileCount: 1, bytes: 1)
        state.backupCleanupPrompt = true
        state.deleteUpgradeBackup()
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: backupDir.path))
        XCTAssertNil(state.lastUpgradeBackup)
        XCTAssertFalse(state.backupCleanupPrompt)
        XCTAssertTrue(logs.contains { $0.contains("已移到废纸篓") },
                      logs.joined(separator: "\n"))
        // 实证：备份完整躺在废纸篓里可恢复，不是永久删除。
        let trashed = try XCTUnwrap(
            findInTrash(),
            "备份应能在废纸篓（\(trashURL.path)）里找到，永久删除必挂")
        XCTAssertEqual(
            try String(contentsOf: trashed.appendingPathComponent(
                "marker.txt"), encoding: .utf8), token)
        // 清理测试在废纸篓留下的备份，不污染用户废纸篓。
        try? FileManager.default.removeItem(at: trashed)
    }

    // MARK: - 取消无弹窗不误报 / 符号链接 mtime

    func testCancelWithoutConflictPromptLogsNoFalseStale() throws {
        let root = try makeTempDirectory()
        var logs: [String] = []
        let state = HekateUSBState(
            preferences: InMemoryPreferencesStore(),
            logHandler: { message, _ in logs.append(message) })
        state.adoptVolume(url: root, name: "SWITCH SD")
        state.transfer = HekateUSBState.TransferState(
            title: "上传", sent: 0, total: 0, startedAt: Date())
        state.cancelCurrentOperation()
        XCTAssertNil(state.transfer)
        XCTAssertFalse(logs.contains { $0.contains("忽略迟到") })
        XCTAssertTrue(logs.contains { $0.contains("传输已取消") })
    }

    /// 符号链接拷贝：内容与 mtime 都取目标，不取链接自身。
    func testSymlinkCopyUsesTargetModificationDate() async throws {
        let root = try makeTempDirectory()
        let sourceDir = try makeTempDirectory()
        let target = sourceDir.appendingPathComponent("target.bin")
        try Data(repeating: 0x07, count: 64).write(to: target)
        let targetDate = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes(
            [.modificationDate: targetDate], ofItemAtPath: target.path)
        let link = sourceDir.appendingPathComponent("link.bin")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: target)
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        await state.upload(urls: [link])
        let copied = root.appendingPathComponent("link.bin")
        XCTAssertEqual(try Data(contentsOf: copied).count, 64)
        let copiedDate = try XCTUnwrap(
            FileManager.default.attributesOfItem(
                atPath: copied.path)[.modificationDate] as? Date)
        XCTAssertEqual(copiedDate.timeIntervalSince1970,
                       targetDate.timeIntervalSince1970, accuracy: 2)
    }

    /// 切模式拦截必须有真实在途写操作：旧版只手动赋值
    /// TransferState，没有后台写线程，取消后界面状态
    /// 一清就放行切换也能过。真实场景是界面状态已清、
    /// 后台写还没收尾（writeInFlight > 0）时绝不许
    /// 提前切模式与后续设备操作重叠。
    func testSwitchInterceptedWhileHekateTransferring() async throws {
        let root = try makeTempDirectory()
        let sourceDir = try makeTempDirectory()
        // 1GB 稀疏源文件制造真实在途上传。
        let bigSource = sourceDir.appendingPathComponent("big.bin")
        XCTAssertTrue(FileManager.default.createFile(
            atPath: bigSource.path, contents: nil))
        let handle = try FileHandle(forWritingTo: bigSource)
        try handle.truncate(atOffset: 1024 * 1024 * 1024)
        try handle.close()

        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, fileDaemon: MockFileDaemon())
        state.hekateUSB.adoptVolume(url: root, name: "SWITCH SD")
        state.setTransportMode(.hekateUSB)
        XCTAssertEqual(state.coordinator.transportMode, .hekateUSB)

        // 真实上传在途：切走被拦截，取消拦截后留在原模式
        let uploadTask = Task {
            await state.hekateUSB.upload(urls: [bigSource])
        }
        await waitUntil {
            state.hekateUSB.transfer != nil
                && state.hekateUSB.writeInFlight > 0
        }
        XCTAssertNotNil(state.hekateUSB.transfer)
        XCTAssertGreaterThan(state.hekateUSB.writeInFlight, 0)
        state.setTransportMode(.mtp)
        XCTAssertEqual(state.coordinator.transportMode, .hekateUSB)
        XCTAssertNotNil(state.pendingSwitch)
        state.cancelPendingSwitch()
        XCTAssertEqual(state.coordinator.transportMode, .hekateUSB)
        state.hekateUSB.cancelCurrentOperation()
        await uploadTask.value
        await waitUntil { state.hekateUSB.writeInFlight == 0 }
        XCTAssertEqual(state.hekateUSB.writeInFlight, 0)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("big.bin").path))

        // 真实在途后台写（递归删除大目录树）：界面没有
        // transfer，但 writeInFlight > 0。切模式必须被
        // 拦截；确认后也要等删除真收尾才放行，绝不
        // 在后台还在删 SD 卡时提前切走。
        let victim = root.appendingPathComponent("victim", isDirectory: true)
        for dirIndex in 0..<24 {
            let dir = victim.appendingPathComponent("d\(dirIndex)")
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            for fileIndex in 0..<1000 {
                _ = FileManager.default.createFile(
                    atPath: dir.appendingPathComponent(
                        "f\(fileIndex).txt").path, contents: nil)
            }
        }
        state.hekateUSB.refresh()
        await waitUntil {
            state.hekateUSB.visibleItems.contains { $0.name == "victim" }
        }
        let victimItem = try XCTUnwrap(
            state.hekateUSB.visibleItems.first { $0.name == "victim" })
        state.hekateUSB.requestDelete(items: [victimItem])
        for _ in 0..<1000 where state.hekateUSB.deletePrompt == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(state.hekateUSB.deletePrompt)
        state.hekateUSB.confirmDelete()
        XCTAssertNil(state.hekateUSB.transfer)
        XCTAssertGreaterThan(state.hekateUSB.writeInFlight, 0,
                             "删除 worker 应在后台真写")

        state.setTransportMode(.network)
        XCTAssertEqual(state.coordinator.transportMode, .hekateUSB,
                       "后台写未收尾时切模式必须被拦截")
        XCTAssertNotNil(state.pendingSwitch,
                        "后台写未收尾时应暂存待切换目标")
        state.confirmPendingSwitch()
        XCTAssertEqual(state.coordinator.transportMode, .hekateUSB,
                       "确认后也不能立即切，要等收尾")

        // 全程采样：只要 writeInFlight > 0，模式就必须
        // 还停在 hekateUSB；提前放行必被抓到。
        var sawWriteInFlightAfterConfirm = false
        var switchedWhileWriting = false
        for _ in 0..<2000 {
            if state.hekateUSB.writeInFlight > 0 {
                sawWriteInFlightAfterConfirm = true
                if state.coordinator.transportMode != .hekateUSB {
                    switchedWhileWriting = true
                    break
                }
            }
            if state.coordinator.transportMode == .network { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(sawWriteInFlightAfterConfirm,
                      "确认后应观测到后台写仍在进行")
        XCTAssertFalse(switchedWhileWriting,
                       "后台写未收尾就切了模式，与后续操作重叠")

        // 删除真收尾后才真正切模式。
        for _ in 0..<2000
        where state.pendingSwitch != nil
            || state.coordinator.transportMode != .network {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(state.pendingSwitch)
        XCTAssertEqual(state.coordinator.transportMode, .network)
        await waitUntil { state.hekateUSB.writeInFlight == 0 }
        XCTAssertEqual(state.hekateUSB.writeInFlight, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: victim.path),
                       "删除应真完成，不是被切模式打断")
    }
    // MARK: - 暂存法升级 / 中断恢复 / 中断分类

    /// 暂存法成功后暂存与断点清理干净，根目录无残留。
    func testStagingUpgradeCleansStagingAndJournal() async throws {
        let (sd, pack, backupRoot) = try makeBackupUpgradeFixture()
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.upgradeBackupRootOverride = backupRoot
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await state.prepareUpgrade(packURL: pack)
        await state.confirmUpgrade()
        XCTAssertTrue(state.upgradeCompletedPrompt)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            sd.appendingPathComponent(
                UpgradeStagingEngine.stagingName).path))
        XCTAssertNil(UpgradeStagingEngine.loadJournal(
            backupRoot: backupRoot))
        XCTAssertNil(state.upgradeStage)
    }

    /// 暂存校验失败不删旧：清单与暂存不一致时检测
    /// 不放行续做删除阶段。
    func testStagingVerifyFailureBlocksResume() throws {
        let (sd, pack, backupRoot) = try makeBackupUpgradeFixture()
        let staging = UpgradeStagingEngine.stagingURL(volumeURL: sd)
        try FileManager.default.createDirectory(
            at: staging, withIntermediateDirectories: true)
        var journal = UpgradeStagingEngine.Journal()
        journal.stage = 3
        journal.packPath = pack.path
        journal.manifest = [.init(
            relativePath: "atmosphere/package3", size: 999)]
        UpgradeStagingEngine.saveJournal(
            journal, backupRoot: backupRoot, volumeURL: sd)
        let decision = UpgradeStagingEngine.detectResume(
            volumeURL: sd, volumeUUID: nil, backupRoot: backupRoot)
        guard case .askUser = decision else {
            return XCTFail("暂存不完整应弹窗让用户选，实际 \(decision)")
        }
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/package3")), "old-package3")
    }

    /// 每步中断后重连检测续做步数。
    func testDetectResumeEachStage() throws {
        for stage in 1...6 {
            let (sd, pack, backupRoot) =
                try makeBackupUpgradeFixture()
            let staging = UpgradeStagingEngine.stagingURL(
                volumeURL: sd)
            let stagedFile = staging.appendingPathComponent(
                "atmosphere/package3")
            try FileManager.default.createDirectory(
                at: stagedFile.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Data("new-package3".utf8).write(to: stagedFile)
            var journal = UpgradeStagingEngine.Journal()
            journal.stage = stage
            journal.packPath = pack.path
            journal.installNames = ["atmosphere", "bootloader"]
            journal.deleteNames = ["atmosphere", "bootloader"]
            journal.manifest = [.init(
                relativePath: "atmosphere/package3",
                size: UInt64("new-package3".utf8.count))]
            if stage >= 4 {
                // 删旧阶段正常应已有备份记录；缺失分档
                // 由 UpgradePipelineTests 单独覆盖。
                journal.backupDirectory = backupRoot
                    .appendingPathComponent("Backup-test").path
            }
            UpgradeStagingEngine.saveJournal(
                journal, backupRoot: backupRoot, volumeURL: sd)
            let decision = UpgradeStagingEngine.detectResume(
                volumeURL: sd, volumeUUID: nil,
                backupRoot: backupRoot)
            switch stage {
            case 1:
                XCTAssertEqual(decision, .resume(stage: 2),
                               "第 1 步暂存完整应从第 2 步续")
            case 2:
                // 旧 contents 还在：从第 2 步续合并
                XCTAssertEqual(decision, .resume(stage: 2))
            default:
                XCTAssertEqual(decision, .resume(stage: stage),
                               "第 \(stage) 步中断应从本步续")
            }
        }
    }

    /// contents 合并：旧金手指优先，新包只补没有的；
    /// 移回后原样恢复。
    func testContentsMergeAndMoveBack() throws {
        let (sd, _, _) = try makeBackupUpgradeFixture()
        let staging = UpgradeStagingEngine.stagingURL(volumeURL: sd)
        func write(_ root: URL, _ relative: String,
                   _ contents: String) throws {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        try write(staging, "atmosphere/package3", "new-package3")
        try write(staging,
                  "atmosphere/contents/0100/cheats/old.txt",
                  "pack-cheat")
        try write(staging,
                  "atmosphere/contents/0100/cheats/new.txt",
                  "new-cheat")
        try UpgradeStagingEngine.mergeContentsIntoStaging(
            volumeURL: sd)
        XCTAssertEqual(try read(staging.appendingPathComponent(
            "atmosphere/contents/0100/cheats/old.txt")),
            "old-cheat")
        XCTAssertEqual(try read(staging.appendingPathComponent(
            "atmosphere/contents/0100/cheats/new.txt")),
            "new-cheat")
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            sd.appendingPathComponent("atmosphere/contents").path))
        // 幂等：再合并一次不报错不丢
        try UpgradeStagingEngine.mergeContentsIntoStaging(
            volumeURL: sd)
        try UpgradeStagingEngine.moveContentsBack(
            volumeURL: sd,
            newContentsPaths: [
                "atmosphere/contents/0100/cheats/new.txt"])
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/contents/0100/cheats/old.txt")),
            "old-cheat")
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            sd.appendingPathComponent(
                "atmosphere/contents/0100/cheats/new.txt").path))
    }

    /// 中断分类：断线/慢/写错/文件系统/空间不足。
    func testInterruptionClassification() {
        XCTAssertEqual(UpgradeStagingEngine.classify(
            errorText: "anything", volumeExists: false),
            .connection)
        XCTAssertEqual(UpgradeStagingEngine.classify(
            errorText: "传输长时间无进展", volumeExists: true),
            .slow)
        XCTAssertEqual(UpgradeStagingEngine.classify(
            errorText: "No space left on device",
            volumeExists: true), .space)
        XCTAssertEqual(UpgradeStagingEngine.classify(
            errorText: "Input/output error", volumeExists: true),
            .filesystem)
        XCTAssertEqual(UpgradeStagingEngine.classify(
            errorText: "拷贝失败", volumeExists: true),
            .writeError)
        XCTAssertTrue(UpgradeStagingEngine.Interruption
            .connection.prompt.contains("不要拔卡"))
        XCTAssertTrue(UpgradeStagingEngine.Interruption
            .slow.prompt.contains("不要拔卡"))
    }

    /// 慢传输看门狗：有进展一直等，30 秒无进展只警告，
    /// 连续 120 秒无响应才请求取消。
    func testSlowWatchdogWaitsWithProgress() {
        let start = Date()
        var watchdog = StallWatchdog(
            now: start, warnAfter: 30, stallAfter: 120)
        // 持续有进展：等再久也不取消
        for step in 1...20 {
            let decision = watchdog.evaluate(
                now: start.addingTimeInterval(Double(step * 30)),
                progress: UInt64(step), isCancelled: false)
            XCTAssertEqual(decision, .waiting)
        }
        let last = start.addingTimeInterval(600)
        XCTAssertEqual(watchdog.evaluate(
            now: last.addingTimeInterval(31), progress: 20,
            isCancelled: false), .warn)
        XCTAssertEqual(watchdog.evaluate(
            now: last.addingTimeInterval(119), progress: 20,
            isCancelled: false), .waiting)
        XCTAssertEqual(watchdog.evaluate(
            now: last.addingTimeInterval(121), progress: 20,
            isCancelled: false), .requestCancel)
    }

    /// 空间不足拒绝：预览阶段就中止，不删旧文件。
    /// （临时卷剩余空间真实存在，用超大整合包文件触发
    /// FAT32 预检同类拒绝路径的空间分支由引擎单测覆盖。）
    func testFreeBytesHelper() throws {
        let root = try makeTempDirectory()
        let free = UpgradeStagingEngine.freeBytes(volumeURL: root)
        XCTAssertNotNil(free)
        XCTAssertGreaterThan(free ?? 0, 0)
    }

}
