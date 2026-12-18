import XCTest
@testable import SWizardNeo

@MainActor
final class HekateUSBTests: XCTestCase {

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
        try Data(repeating: 0x01, count: 100).write(to: existing)
        let sourceDir = try makeTempDirectory()
        let source = sourceDir.appendingPathComponent("fusee.bin")
        try Data(repeating: 0x02, count: 200).write(to: source)

        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        let task = Task { await state.upload(urls: [source]) }
        await waitUntil { state.conflictPrompt != nil }
        XCTAssertEqual(state.conflictPrompt?.existingIsDirectory, false)
        state.resolveConflict(.replace)
        await task.value
        XCTAssertEqual(try Data(contentsOf: existing).count, 200)
        // 不留半成品临时文件
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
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
        let partial = root.appendingPathComponent(".swz-partial-DEADBEEF")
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

    func testSwitchInterceptedWhileHekateTransferring() {
        let store = InMemoryPreferencesStore()
        let state = AppState(preferences: store, fileDaemon: MockFileDaemon())
        state.setTransportMode(.hekateUSB)
        XCTAssertEqual(state.coordinator.transportMode, .hekateUSB)

        // 传输中切走被拦截，确认后才切换
        state.hekateUSB.transfer = HekateUSBState.TransferState(
            title: "上传", sent: 1, total: 100, startedAt: Date())
        state.setTransportMode(.mtp)
        XCTAssertEqual(state.coordinator.transportMode, .hekateUSB)
        XCTAssertNotNil(state.pendingSwitch)
        state.cancelPendingSwitch()
        XCTAssertEqual(state.coordinator.transportMode, .hekateUSB)

        state.setTransportMode(.network)
        XCTAssertNotNil(state.pendingSwitch)
        state.confirmPendingSwitch()
        XCTAssertNil(state.pendingSwitch)
        XCTAssertEqual(state.coordinator.transportMode, .network)
    }
}
