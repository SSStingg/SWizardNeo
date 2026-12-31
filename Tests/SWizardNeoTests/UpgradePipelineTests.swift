import XCTest
@testable import SWizardNeo
import Localization

/// 升级管道组审查修复合成测试：换卡身份校验、移回失败
/// 注入、journal 双写分级、备份记录缺失分档、无 UUID
/// 续做、worker 有界等待、半成品过滤。
@MainActor
final class UpgradePipelineTests: XCTestCase {
    override func setUp() { super.setUp(); L10n.setCurrent(.zhHans) }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("upgrade-pipeline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func write(_ root: URL, _ relative: String,
                       _ contents: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }

    private func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    /// sd 旧系统 + pack 新包 + backups 根；暂存由各测试自建。
    private func makeFixture() throws
        -> (sd: URL, pack: URL, backupRoot: URL) {
        let base = try makeTempDirectory()
        let sd = base.appendingPathComponent("sd", isDirectory: true)
        let pack = base.appendingPathComponent("pack", isDirectory: true)
        let backupRoot = base.appendingPathComponent(
            "backups", isDirectory: true)
        try write(sd, "atmosphere/package3", "old-package3")
        try write(sd, "atmosphere/contents/0100/cheats/old.txt",
                  "old-cheat")
        try write(sd, "bootloader/old.bin", "old-boot")
        try write(sd, "payload.bin", "old-payload")
        try write(sd, "switch/app.nro", "keep-switch")
        try write(sd, "Nintendo/game.dat", "keep-nintendo")
        try write(pack, "atmosphere/package3", "new-package3")
        try write(pack, "atmosphere/contents/0100/cheats/new.txt",
                  "new-cheat")
        try write(pack, "bootloader/update.bin", "new-boot")
        try write(pack, "payload.bin", "new-payload")
        try write(pack, "config/new.ini", "new-config")
        return (sd, pack, backupRoot)
    }

    /// 把 pack 内容拷进暂存并写 journal/marker，返回 journal。
    @discardableResult
    private func stagePack(sd: URL, pack: URL, backupRoot: URL,
                           stage: Int, volumeUUID: String?,
                           backupDirectory: String? = nil,
                           deleteNames: [String] = [
                               "atmosphere", "bootloader",
                               "payload.bin",
                           ]) throws -> UpgradeStagingEngine.Journal {
        let staging = UpgradeStagingEngine.stagingURL(volumeURL: sd)
        var manifest: [UpgradeStagingEngine.ManifestEntry] = []
        let files = [
            "atmosphere/package3",
            "atmosphere/contents/0100/cheats/new.txt",
            "bootloader/update.bin", "payload.bin", "config/new.ini",
        ]
        for relative in files {
            let contents = try read(pack.appendingPathComponent(relative))
            try write(staging, relative, contents)
            manifest.append(.init(
                relativePath: relative,
                size: UInt64(contents.utf8.count)))
        }
        var journal = UpgradeStagingEngine.Journal()
        journal.stage = stage
        journal.packPath = pack.path
        journal.packName = pack.lastPathComponent
        journal.volumeName = "SWITCH SD"
        journal.volumeUUID = volumeUUID
        journal.installNames = ["atmosphere", "bootloader",
                                "payload.bin", "config"]
        journal.deleteNames = deleteNames
        journal.keepNames = ["switch", "Nintendo"]
        journal.mergeContents = true
        journal.manifest = manifest
        journal.newContentsPaths = [
            "atmosphere/contents/0100/cheats/new.txt"]
        journal.backupDirectory = backupDirectory
        journal.backupFileCount = deleteNames.isEmpty ? 0 : 3
        journal.backupBytes = deleteNames.isEmpty ? 0 : 30
        let result = UpgradeStagingEngine.saveJournal(
            journal, backupRoot: backupRoot, volumeURL: sd)
        XCTAssertTrue(result.isComplete,
                      result.failureDescription ?? "journal 应双写成功")
        return journal
    }

    private func makeState(backupRoot: URL) -> HekateUSBState {
        let state = HekateUSBState(
            preferences: InMemoryPreferencesStore())
        state.upgradeBackupRootOverride = backupRoot
        return state
    }

    // MARK: - 1+4 身份校验 / 换卡

    /// 弹窗挂起换卡：清 resume 弹窗并按新卡重检，旧记录
    /// 不在新卡上执行。
    func testResumePromptClearedOnCardSwapAndRechecked() async throws {
        let (sdA, pack, backupRoot) = try makeFixture()
        try stagePack(sd: sdA, pack: pack, backupRoot: backupRoot,
                      stage: 2, volumeUUID: "UUID-A")
        let base = try makeTempDirectory()
        let sdB = base.appendingPathComponent("sdB", isDirectory: true)
        try write(sdB, "atmosphere/package3", "b-package3")
        try write(sdB, "bootloader/old.bin", "b-boot")

        let state = makeState(backupRoot: backupRoot)
        state.adoptVolume(url: sdA, name: "SWITCH SD",
                          volumeUUID: "UUID-A")
        await waitUntil { state.upgradeResumePrompt != nil }
        XCTAssertNotNil(state.upgradeResumePrompt)

        state.adoptVolume(url: sdB, name: "SWITCH SD",
                          volumeUUID: "UUID-B")
        XCTAssertNil(state.upgradeResumePrompt,
                     "换卡应立即清续做弹窗")
        // 给重检留时间：新卡无残留，不应再弹旧记录
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(state.upgradeResumePrompt)
        await state.continueUpgradeResume()
        XCTAssertEqual(try read(sdB.appendingPathComponent(
            "atmosphere/package3")), "b-package3")
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            UpgradeStagingEngine.stagingURL(volumeURL: sdB).path))
    }

    /// 同挂载路径换卡（UUID 变）：重检弹窗明说对不上，
    /// 点继续被 journal 身份校验拒绝，暂存原样保留。
    func testSamePathCardSwapBlockedByJournalIdentity() async throws {
        let (sd, pack, backupRoot) = try makeFixture()
        try stagePack(sd: sd, pack: pack, backupRoot: backupRoot,
                      stage: 2, volumeUUID: "UUID-A")
        let state = makeState(backupRoot: backupRoot)
        state.adoptVolume(url: sd, name: "SWITCH SD",
                          volumeUUID: "UUID-A")
        await waitUntil { state.upgradeResumePrompt != nil }
        XCTAssertNotNil(state.upgradeResumePrompt)

        state.adoptVolume(url: sd, name: "SWITCH SD",
                          volumeUUID: "UUID-B")
        await waitUntil { state.upgradeResumePrompt != nil }
        XCTAssertTrue(state.upgradeResumePrompt?.reason?
            .contains("对不上") ?? false,
            "重检应明说记录与当前卡对不上：\(state.upgradeResumePrompt?.reason ?? "nil")")
        await state.continueUpgradeResume()
        XCTAssertTrue(state.errorMessage?.contains("另一张") ?? false,
                      state.errorMessage ?? "nil")
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            UpgradeStagingEngine.stagingURL(volumeURL: sd).path),
            "身份拒绝不得动暂存")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/package3")), "old-package3")
        // 继续被拒后按当前卡重检，弹窗再落地后回滚同样被拒
        await waitUntil { state.upgradeResumePrompt != nil }
        XCTAssertNotNil(state.upgradeResumePrompt)
        await state.rollbackUpgradeResume()
        XCTAssertTrue(state.errorMessage?.contains("另一张") ?? false,
                      state.errorMessage ?? "nil")
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            UpgradeStagingEngine.stagingURL(volumeURL: sd).path),
            "回滚同样被身份校验拒绝")
    }

    /// 同卡重挂新路径：弹窗不误清，绑定路径迁移后回滚可用。
    func testSameCardRemountNewPathKeepsResumePrompt() async throws {
        let (sd, pack, backupRoot) = try makeFixture()
        try stagePack(sd: sd, pack: pack, backupRoot: backupRoot,
                      stage: 2, volumeUUID: "UUID-A")
        let state = makeState(backupRoot: backupRoot)
        state.adoptVolume(url: sd, name: "SWITCH SD",
                          volumeUUID: "UUID-A")
        await waitUntil { state.upgradeResumePrompt != nil }
        XCTAssertNotNil(state.upgradeResumePrompt)

        let remounted = sd.deletingLastPathComponent()
            .appendingPathComponent("sd-remounted", isDirectory: true)
        try FileManager.default.moveItem(at: sd, to: remounted)
        state.adoptVolume(url: remounted, name: "SWITCH SD",
                          volumeUUID: "UUID-A")
        XCTAssertNotNil(state.upgradeResumePrompt,
                        "同卡重挂新路径不误清弹窗")
        await state.rollbackUpgradeResume()
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            UpgradeStagingEngine.stagingURL(volumeURL: remounted).path))
        XCTAssertEqual(try read(remounted.appendingPathComponent(
            "atmosphere/contents/0100/cheats/old.txt")), "old-cheat")
        XCTAssertNil(UpgradeStagingEngine.loadJournal(
            backupRoot: backupRoot))
    }

    /// 异步检测旧结果不落：A 卡检测在途时换到 B 卡，
    /// A 的结果回来不得在 B 上弹窗。
    func testAsyncResumeCheckOldResultDoesNotLand() async throws {
        let (sdA, pack, backupRoot) = try makeFixture()
        try stagePack(sd: sdA, pack: pack, backupRoot: backupRoot,
                      stage: 2, volumeUUID: "UUID-A")
        let base = try makeTempDirectory()
        let sdB = base.appendingPathComponent("sdB", isDirectory: true)
        try write(sdB, "atmosphere/package3", "b-package3")
        try write(sdB, "bootloader/old.bin", "b-boot")

        let state = makeState(backupRoot: backupRoot)
        // 同步连换：A 的异步检测不可能先落地
        state.adoptVolume(url: sdA, name: "SWITCH SD",
                          volumeUUID: "UUID-A")
        state.adoptVolume(url: sdB, name: "SWITCH SD",
                          volumeUUID: "UUID-B")
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(state.upgradeResumePrompt,
                     "旧卡检测结果不得落在新卡上")
    }

    /// 无 UUID 卷兼容：journal 与卷都无 UUID，靠卡上标记
    /// 证明身份，续做完整跑通。
    func testNoUUIDResumeViaStagingMarker() async throws {
        let (sd, pack, backupRoot) = try makeFixture()
        try stagePack(sd: sd, pack: pack, backupRoot: backupRoot,
                      stage: 2, volumeUUID: nil)
        let state = makeState(backupRoot: backupRoot)
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await waitUntil { state.upgradeResumePrompt != nil }
        XCTAssertNotNil(state.upgradeResumePrompt)
        await state.continueUpgradeResume()
        XCTAssertTrue(state.upgradeCompletedPrompt,
                      state.errorMessage ?? "应续做完成")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/package3")), "new-package3")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/contents/0100/cheats/old.txt")), "old-cheat")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/contents/0100/cheats/new.txt")), "new-cheat")
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            UpgradeStagingEngine.stagingURL(volumeURL: sd).path))
    }

    /// 身份校验分档（引擎）：UUID 对不上拒、无 UUID 靠
    /// 标记放行、暂存不在又证明不了时继续拒/删旧前回滚放行。
    func testValidateResumeIdentityGrading() throws {
        let (sd, pack, backupRoot) = try makeFixture()
        var journal = try stagePack(
            sd: sd, pack: pack, backupRoot: backupRoot,
            stage: 2, volumeUUID: "UUID-A")
        XCTAssertNotNil(UpgradeStagingEngine.validateResumeIdentity(
            journal: journal, volumeURL: sd, volumeUUID: "UUID-B",
            forRollback: false))
        XCTAssertNil(UpgradeStagingEngine.validateResumeIdentity(
            journal: journal, volumeURL: sd, volumeUUID: "UUID-A",
            forRollback: false))
        // 卷 UUID 拿不到：标记证明放行
        XCTAssertNil(UpgradeStagingEngine.validateResumeIdentity(
            journal: journal, volumeURL: sd, volumeUUID: nil,
            forRollback: false))
        // 暂存不在 + 证明不了：继续拒，删旧前回滚放行（只清记录）
        try FileManager.default.removeItem(
            at: UpgradeStagingEngine.stagingURL(volumeURL: sd))
        journal.volumeUUID = nil
        XCTAssertNotNil(UpgradeStagingEngine.validateResumeIdentity(
            journal: journal, volumeURL: sd, volumeUUID: nil,
            forRollback: false))
        XCTAssertNil(UpgradeStagingEngine.validateResumeIdentity(
            journal: journal, volumeURL: sd, volumeUUID: nil,
            forRollback: true))
        journal.stage = 5
        XCTAssertNotNil(UpgradeStagingEngine.validateResumeIdentity(
            journal: journal, volumeURL: sd, volumeUUID: nil,
            forRollback: true),
            "已删旧回滚会写回备份，证明不了身份必须拒")
    }

    // MARK: - 2 移回失败注入

    /// 移回失败注入：保留暂存与 journal；成功后才清理。
    func testAbortCleanupMoveBackFailureRetains() throws {
        let (sd, pack, backupRoot) = try makeFixture()
        let journal = try stagePack(
            sd: sd, pack: pack, backupRoot: backupRoot,
            stage: 2, volumeUUID: nil)
        struct Injected: Error {}
        let failed = UpgradeStagingEngine.abortCleanup(
            volumeURL: sd, backupRoot: backupRoot,
            newContentsPaths: journal.newContentsPaths) {
            throw Injected()
        }
        guard case .moveBackFailed = failed else {
            return XCTFail("注入移回失败应返回 moveBackFailed，实际 \(failed)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            UpgradeStagingEngine.stagingURL(volumeURL: sd).path),
            "移回失败保留暂存")
        XCTAssertNotNil(UpgradeStagingEngine.loadJournal(
            backupRoot: backupRoot), "移回失败保留 journal")

        let cleaned = UpgradeStagingEngine.abortCleanup(
            volumeURL: sd, backupRoot: backupRoot,
            newContentsPaths: journal.newContentsPaths)
        XCTAssertEqual(cleaned, .cleaned)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            UpgradeStagingEngine.stagingURL(volumeURL: sd).path))
        XCTAssertNil(UpgradeStagingEngine.loadJournal(
            backupRoot: backupRoot))
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/contents/0100/cheats/old.txt")), "old-cheat")
    }

    /// 真实移回失败：旧 contents 位置是文件，移回抛错，
    /// 暂存与 journal 保留。
    func testAbortCleanupRealMoveBackFailureRetains() throws {
        let (sd, pack, backupRoot) = try makeFixture()
        // contents 已合并进暂存，旧位置被一个文件占住
        try FileManager.default.removeItem(at: sd.appendingPathComponent(
            "atmosphere/contents"))
        try write(sd, "atmosphere/contents", "not-a-directory")
        let journal = try stagePack(
            sd: sd, pack: pack, backupRoot: backupRoot,
            stage: 2, volumeUUID: nil)
        try write(UpgradeStagingEngine.stagingURL(volumeURL: sd),
                  "atmosphere/contents/0100/cheats/old.txt",
                  "old-cheat")
        let result = UpgradeStagingEngine.abortCleanup(
            volumeURL: sd, backupRoot: backupRoot,
            newContentsPaths: journal.newContentsPaths)
        guard case .moveBackFailed = result else {
            return XCTFail("真实移回失败应保留，实际 \(result)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            UpgradeStagingEngine.stagingURL(volumeURL: sd).path))
        XCTAssertNotNil(UpgradeStagingEngine.loadJournal(
            backupRoot: backupRoot))
    }

    // MARK: - 6 journal 双写分级

    func testJournalSaveResultStructured() throws {
        let (sd, pack, backupRoot) = try makeFixture()
        var journal = UpgradeStagingEngine.Journal()
        journal.stage = 2
        journal.packPath = pack.path
        // 暂存未建：标记不应写，Mac 成功即完整
        var result = UpgradeStagingEngine.saveJournal(
            journal, backupRoot: backupRoot, volumeURL: sd)
        XCTAssertTrue(result.macSaved)
        XCTAssertFalse(result.markerExpected)
        XCTAssertTrue(result.isComplete)

        try FileManager.default.createDirectory(
            at: UpgradeStagingEngine.stagingURL(volumeURL: sd),
            withIntermediateDirectories: true)
        result = UpgradeStagingEngine.saveJournal(
            journal, backupRoot: backupRoot, volumeURL: sd)
        XCTAssertTrue(result.isComplete)
        XCTAssertTrue(result.markerSaved)

        // Mac 写失败注入：backupRoot 父级是文件
        let blocker = try makeTempDirectory()
            .appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        result = UpgradeStagingEngine.saveJournal(
            journal, backupRoot: blocker.appendingPathComponent("sub"),
            volumeURL: sd)
        XCTAssertFalse(result.macSaved)
        XCTAssertTrue(result.markerSaved)
        XCTAssertFalse(result.isComplete)
        XCTAssertTrue(result.failureDescription?.contains("Mac") ?? false)

        // 标记写失败注入：标记位置是文件夹
        let marker = UpgradeStagingEngine.stagingURL(volumeURL: sd)
            .appendingPathComponent(
                UpgradeStagingEngine.markerName)
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.createDirectory(
            at: marker, withIntermediateDirectories: true)
        result = UpgradeStagingEngine.saveJournal(
            journal, backupRoot: backupRoot, volumeURL: sd)
        XCTAssertTrue(result.macSaved)
        XCTAssertTrue(result.markerExpected)
        XCTAssertFalse(result.markerSaved)
        XCTAssertFalse(result.isComplete)
    }

    /// 旧记录兼容：缺字段 JSON 可解码，格式不变往返一致。
    func testJournalOldRecordDecoding() throws {
        let old = Data(#"{"stage":4,"packPath":"/tmp/pack"}"#.utf8)
        let journal = try JSONDecoder().decode(
            UpgradeStagingEngine.Journal.self, from: old)
        XCTAssertEqual(journal.stage, 4)
        XCTAssertEqual(journal.packPath, "/tmp/pack")
        XCTAssertNil(journal.backupDirectory)
        XCTAssertEqual(journal.manifest, [])

        var full = UpgradeStagingEngine.Journal()
        full.stage = 5
        full.backupDirectory = "/tmp/Backup-x"
        let data = try JSONEncoder().encode(full)
        let roundTrip = try JSONDecoder().decode(
            UpgradeStagingEngine.Journal.self, from: data)
        XCTAssertEqual(roundTrip, full)
    }

    /// 删旧前 journal 双写失败中止：旧文件不动、无暂存残留。
    func testJournalFailureBeforeDeleteAborts() async throws {
        let (sd, pack, _) = try makeFixture()
        let blocker = try makeTempDirectory()
            .appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        let state = makeState(
            backupRoot: blocker.appendingPathComponent("sub"))
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await state.prepareUpgrade(packURL: pack)
        XCTAssertNotNil(state.upgradePreview)
        await state.confirmUpgrade()
        XCTAssertFalse(state.upgradeCompletedPrompt)
        XCTAssertTrue(state.errorMessage?.contains("升级记录保存失败")
                      ?? false, state.errorMessage ?? "nil")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/package3")), "old-package3")
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            UpgradeStagingEngine.stagingURL(volumeURL: sd).path))
    }

    /// stage 5 journal 双写失败只警告：继续完成放入。
    func testJournalFailureAtStage5OnlyWarns() async throws {
        let (sd, pack, backupRoot) = try makeFixture()
        // 旧已删（stage 5），暂存完整，备份有记录
        for name in ["atmosphere", "bootloader", "payload.bin"] {
            try FileManager.default.removeItem(
                at: sd.appendingPathComponent(name))
        }
        try stagePack(sd: sd, pack: pack, backupRoot: backupRoot,
                      stage: 5, volumeUUID: nil,
                      backupDirectory: backupRoot
                        .appendingPathComponent("Backup-test").path)
        try write(UpgradeStagingEngine.stagingURL(volumeURL: sd),
                  "atmosphere/contents/0100/cheats/old.txt",
                  "old-cheat")
        // Mac journal 写不进去（父级是文件），标记可写
        let blocker = try makeTempDirectory()
            .appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        let state = makeState(
            backupRoot: blocker.appendingPathComponent("sub"))
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await waitUntil { state.upgradeResumePrompt != nil }
        XCTAssertNotNil(state.upgradeResumePrompt)
        await state.continueUpgradeResume()
        XCTAssertTrue(state.upgradeCompletedPrompt,
                      state.errorMessage ?? "stage5 双写失败应只警告完成")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/package3")), "new-package3")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/contents/0100/cheats/old.txt")), "old-cheat")
    }

    // MARK: - 5 备份记录缺失分档

    func testBackupRecordStateGrading() throws {
        let (sd, pack, backupRoot) = try makeFixture()
        var journal = try stagePack(
            sd: sd, pack: pack, backupRoot: backupRoot,
            stage: 4, volumeUUID: nil)
        XCTAssertEqual(UpgradeStagingEngine.backupRecordState(
            journal: journal, volumeURL: sd), .oldIntact)
        journal.backupDirectory = "/tmp/Backup-x"
        journal.backupFileCount = 0
        XCTAssertEqual(UpgradeStagingEngine.backupRecordState(
            journal: journal, volumeURL: sd), .recorded,
            "合法空备份有记录不误伤")
        journal.backupDirectory = nil
        journal.deleteNames = []
        journal.backupFileCount = 0
        XCTAssertEqual(UpgradeStagingEngine.backupRecordState(
            journal: journal, volumeURL: sd), .legitEmpty)
        journal.deleteNames = ["atmosphere", "bootloader"]
        journal.stage = 5
        XCTAssertEqual(UpgradeStagingEngine.backupRecordState(
            journal: journal, volumeURL: sd), .oldGoneOrPartial,
            "stage5 根目录同名是新包，不能证明旧尚存")
    }

    /// 备份缺失旧尚存：退回第 3 步重新备份后完成，
    /// 备份里有旧文件。
    func testBackupMissingOldIntactRebackups() async throws {
        let (sd, pack, backupRoot) = try makeFixture()
        try stagePack(sd: sd, pack: pack, backupRoot: backupRoot,
                      stage: 4, volumeUUID: nil)
        // contents 已合并进暂存的形态
        try FileManager.default.removeItem(at: sd.appendingPathComponent(
            "atmosphere/contents"))
        try write(UpgradeStagingEngine.stagingURL(volumeURL: sd),
                  "atmosphere/contents/0100/cheats/old.txt",
                  "old-cheat")
        XCTAssertEqual(UpgradeStagingEngine.detectResume(
            volumeURL: sd, volumeUUID: nil, backupRoot: backupRoot),
            .resume(stage: 3), "旧尚存应退回重新备份")
        let state = makeState(backupRoot: backupRoot)
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await waitUntil { state.upgradeResumePrompt != nil }
        await state.continueUpgradeResume()
        XCTAssertTrue(state.upgradeCompletedPrompt,
                      state.errorMessage ?? "应完成")
        let backup = try XCTUnwrap(state.lastUpgradeBackup)
        XCTAssertEqual(try read(backup.directory
            .appendingPathComponent("card-root/atmosphere/package3")),
            "old-package3")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/package3")), "new-package3")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/contents/0100/cheats/old.txt")), "old-cheat")
    }

    /// 备份缺失旧已删：回滚报错保留并引导继续，继续完成。
    func testBackupMissingOldGoneRollbackRetainsThenContinue()
        async throws {
        let (sd, pack, backupRoot) = try makeFixture()
        for name in ["atmosphere", "bootloader", "payload.bin"] {
            try FileManager.default.removeItem(
                at: sd.appendingPathComponent(name))
        }
        try stagePack(sd: sd, pack: pack, backupRoot: backupRoot,
                      stage: 5, volumeUUID: nil)
        try write(UpgradeStagingEngine.stagingURL(volumeURL: sd),
                  "atmosphere/contents/0100/cheats/old.txt",
                  "old-cheat")
        let state = makeState(backupRoot: backupRoot)
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await waitUntil { state.upgradeResumePrompt != nil }
        XCTAssertTrue(state.upgradeResumePrompt?.reason?
            .contains("继续升级") ?? false,
            state.upgradeResumePrompt?.reason ?? "nil")

        await state.rollbackUpgradeResume()
        XCTAssertTrue(state.errorMessage?.contains("继续升级") ?? false,
                      state.errorMessage ?? "nil")
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            UpgradeStagingEngine.stagingURL(volumeURL: sd).path),
            "旧已删回滚不得删暂存")
        XCTAssertNotNil(UpgradeStagingEngine.loadJournal(
            backupRoot: backupRoot))
        XCTAssertNotNil(state.upgradeResumePrompt,
                        "回滚被拒后重弹引导继续")

        await state.continueUpgradeResume()
        XCTAssertTrue(state.upgradeCompletedPrompt,
                      state.errorMessage ?? "继续应完成")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/package3")), "new-package3")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/contents/0100/cheats/old.txt")), "old-cheat")
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            UpgradeStagingEngine.stagingURL(volumeURL: sd).path))
    }

    /// 合法空备份不误伤：无旧条目可删、备份记录缺失，
    /// stage 4 续做照常完成并建空备份。
    func testLegitEmptyBackupResumeCompletes() async throws {
        let (sd, pack, backupRoot) = try makeFixture()
        for name in ["atmosphere", "bootloader", "payload.bin"] {
            try FileManager.default.removeItem(
                at: sd.appendingPathComponent(name))
        }
        try stagePack(sd: sd, pack: pack, backupRoot: backupRoot,
                      stage: 4, volumeUUID: nil, deleteNames: [])
        let state = makeState(backupRoot: backupRoot)
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await waitUntil { state.upgradeResumePrompt != nil }
        XCTAssertNotNil(state.upgradeResumePrompt)
        await state.continueUpgradeResume()
        XCTAssertTrue(state.upgradeCompletedPrompt,
                      state.errorMessage ?? "合法空备份应完成")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/package3")), "new-package3")
        let backup = try XCTUnwrap(state.lastUpgradeBackup)
        XCTAssertEqual(backup.fileCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            backup.directory.appendingPathComponent("card-root").path))
    }

    // MARK: - 11 worker 有界等待 / 半成品过滤

    func testWaitForWorkersBoundedTimeout() async {
        let counter = InFlightCounter()
        counter.begin()
        let start = Date()
        let exited = await UpgradeStagingEngine.waitForWorkers(
            counter: counter, baseline: 0, timeout: 0.2)
        XCTAssertFalse(exited)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2,
                          "有界等待不得无限等")
        counter.end()
        let exitedNow = await UpgradeStagingEngine.waitForWorkers(
            counter: counter, baseline: 0, timeout: 0.2)
        XCTAssertTrue(exitedNow)
    }

    func testPartialEntriesNotMigratedToRoot() throws {
        let (sd, pack, backupRoot) = try makeFixture()
        try stagePack(sd: sd, pack: pack, backupRoot: backupRoot,
                      stage: 5, volumeUUID: nil,
                      backupDirectory: "/tmp/Backup-x")
        let staging = UpgradeStagingEngine.stagingURL(volumeURL: sd)
        let partial = ".swz-partial-\(UUID().uuidString)"
        try write(staging, "atmosphere/\(partial)", "half")
        try write(staging, partial, "half")
        try write(staging, "config/.swz-partial-not-a-uuid", "keep")
        try UpgradeStagingEngine.moveStagingToRoot(volumeURL: sd)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            sd.appendingPathComponent("atmosphere/\(partial)").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            sd.appendingPathComponent(partial).path))
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "config/.swz-partial-not-a-uuid")), "keep",
            "非自家半成品命名不过滤")
        XCTAssertEqual(try read(sd.appendingPathComponent(
            "atmosphere/package3")), "new-package3")
    }

    func testPartialInContentsNotMerged() throws {
        let (sd, pack, backupRoot) = try makeFixture()
        try stagePack(sd: sd, pack: pack, backupRoot: backupRoot,
                      stage: 2, volumeUUID: nil)
        let partial = ".swz-partial-\(UUID().uuidString)"
        try write(sd, "atmosphere/contents/0100/cheats/\(partial)",
                  "half")
        try UpgradeStagingEngine.mergeContentsIntoStaging(
            volumeURL: sd)
        let staging = UpgradeStagingEngine.stagingURL(volumeURL: sd)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            staging.appendingPathComponent(
                "atmosphere/contents/0100/cheats/\(partial)").path))
        XCTAssertEqual(try read(staging.appendingPathComponent(
            "atmosphere/contents/0100/cheats/old.txt")), "old-cheat")
    }

    // H-12 regression: atomic moveEntry replaces files and dir->file cleanly,
    // isPartialEntryName ignores .swz-backup-* names, and sweepResidues restores
    // an orphaned regular-file backup when the original destination is missing.
    func testMoveEntryAtomicReplaceAndBackupResidueRecovery() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // File -> file atomic replace
        let src = dir.appendingPathComponent("src.bin")
        let dst = dir.appendingPathComponent("dst.bin")
        try Data("new".utf8).write(to: src)
        try Data("old".utf8).write(to: dst)
        try UpgradeStagingEngine.moveEntry(from: src, to: dst)
        XCTAssertEqual(try read(dst), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: src.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["dst.bin"])

        // Dir -> existing file replacement leaves no residue
        let srcDir = dir.appendingPathComponent("newdir", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: srcDir.appendingPathComponent("a.txt"))
        let targetFile = dir.appendingPathComponent("slot")
        try Data("old-file".utf8).write(to: targetFile)
        try UpgradeStagingEngine.moveEntry(from: srcDir, to: targetFile)
        XCTAssertEqual(try read(targetFile.appendingPathComponent("a.txt")), "inside")

        // .swz-backup-* recognition and sweepResidues recovery for regular-file backup
        let residueName = HekateUSBState.backupResidueName(forDestinationName: "recover.bin")
        XCTAssertTrue(UpgradeStagingEngine.isPartialEntryName(residueName))
        XCTAssertFalse(UpgradeStagingEngine.isPartialEntryName(".swz-backup-not-a-uuid"))
        let orphan = dir.appendingPathComponent(residueName)
        try Data("saved".utf8).write(to: orphan)
        _ = HekateUSBState.sweepResidues(
            in: dir, isWriteActive: { false }, alreadyReported: [], log: { _, _ in })
        XCTAssertEqual(try read(dir.appendingPathComponent("recover.bin")), "saved")
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }

    // M-26 regression: empty root directory from interrupted Stage 4 must NOT be treated as oldIntact.
    func testBackupRecordStateRejectsEmptyRootDirectory() throws {
        let sd = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: sd) }
        let atmosphere = sd.appendingPathComponent("atmosphere", isDirectory: true)
        let config = sd.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: atmosphere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data("cfg".utf8).write(to: config.appendingPathComponent("a.ini"))

        var journal = UpgradeStagingEngine.Journal()
        journal.stage = 4
        journal.deleteNames = ["atmosphere", "config"]
        journal.backupDirectory = nil
        journal.backupFileCount = 5

        XCTAssertEqual(
            UpgradeStagingEngine.backupRecordState(journal: journal, volumeURL: sd),
            .oldGoneOrPartial)

        try Data("ok".utf8).write(to: atmosphere.appendingPathComponent("package3"))
        XCTAssertEqual(
            UpgradeStagingEngine.backupRecordState(journal: journal, volumeURL: sd),
            .oldIntact)
    }

    // L-29 regression: cancelled flag causes moveStagingToRoot to throw CancellationError.
    func testMoveStagingToRootHonorsCancelFlag() throws {
        let sd = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: sd) }
        let staging = UpgradeStagingEngine.stagingURL(volumeURL: sd)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: staging.appendingPathComponent("boot.dat"))

        let flag = TransferCancelFlag()
        flag.cancel()
        XCTAssertThrowsError(
            try UpgradeStagingEngine.moveStagingToRoot(volumeURL: sd, cancelFlag: flag)
        ) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: staging.appendingPathComponent("boot.dat").path))
    }


    // H-12 regression: long UTF-8 filename (>154 bytes) degrades backup residue name to <=255 bytes.
    func testMoveEntryLongChineseFilenameStaysWithin255Bytes() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let longName = String(repeating: "测", count: 60) + ".bin"
        XCTAssertGreaterThan(longName.utf8.count, 180)
        let backupName = HekateUSBState.backupResidueName(forDestinationName: longName)
        XCTAssertLessThanOrEqual(backupName.utf8.count, 255)
        XCTAssertTrue(HekateUSBState.parseBackupResidueName(backupName).isResidue)
        XCTAssertNil(HekateUSBState.parseBackupResidueName(backupName).originalName)

        let src = dir.appendingPathComponent("src.bin")
        let dst = dir.appendingPathComponent(longName)
        try Data("new".utf8).write(to: src)
        try Data("old".utf8).write(to: dst)
        try UpgradeStagingEngine.moveEntry(from: src, to: dst)
        XCTAssertEqual(try read(dst), "new")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [longName])
    }

    // L-29 regression: mergeMove checks cancelFlag inside recursive directory merge.
    func testMergeMoveHonorsCancelFlag() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("src", isDirectory: true)
        let dst = dir.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: src.appendingPathComponent("a.txt"))
        let flag = TransferCancelFlag()
        flag.cancel()
        XCTAssertThrowsError(
            try UpgradeStagingEngine.mergeMove(from: src, into: dst, cancelFlag: flag)
        ) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }
}
