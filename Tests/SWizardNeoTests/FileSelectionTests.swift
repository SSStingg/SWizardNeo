import XCTest
@testable import SWizardNeo

@MainActor
final class FileSelectionTests: XCTestCase {

    func testKeepHintOnlyRootKeepFolders() {
        for name in ["switch", "Nintendo", "emuMMC"] {
            XCTAssertTrue(SDCardKeepHint.shouldShow(
                name: name, isDirectory: true, isRoot: true), name)
        }
        XCTAssertFalse(SDCardKeepHint.shouldShow(
            name: "atmosphere", isDirectory: true, isRoot: true))
        XCTAssertFalse(SDCardKeepHint.shouldShow(
            name: "switch", isDirectory: true, isRoot: false))
        XCTAssertFalse(SDCardKeepHint.shouldShow(
            name: "switch", isDirectory: false, isRoot: true))
    }

    func testEmuMMCRedWarningAndDeleteWarnings() {
        XCTAssertTrue(SDCardKeepHint.isEmuMMC(name: "emuMMC"))
        XCTAssertFalse(SDCardKeepHint.isEmuMMC(name: "switch"))
        XCTAssertEqual(SDCardKeepHint.hintText(name: "emuMMC"),
                       "虚拟系统配置，删掉进不了虚拟系统")
        XCTAssertEqual(SDCardKeepHint.hintText(name: "Nintendo"),
                       "升级大气层建议保留")
        let both = SDCardKeepHint.deleteWarnings(
            names: ["emuMMC", "Nintendo", "atmosphere"], isRoot: true)
        XCTAssertEqual(both.count, 2)
        XCTAssertTrue(both[0].contains("进不了虚拟系统"))
        XCTAssertTrue(both[0].contains("文件版虚拟系统数据全没"))
        XCTAssertTrue(both[1].contains("Nintendo"))
        XCTAssertTrue(SDCardKeepHint.deleteWarnings(
            names: ["switch"], isRoot: true).isEmpty)
        XCTAssertTrue(SDCardKeepHint.deleteWarnings(
            names: ["emuMMC"], isRoot: false).isEmpty)
    }

    func testHekateCheckboxMultiSelectAndSelectAll() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // 两个非保留项（atmosphere/bootloader）：只有一个时勾前
        // 两项就已含全部全选目标，表头状态按目标口径是 .all，
        // 测不出「部分选中」的 .some。
        for name in ["switch", "Nintendo", "emuMMC", "atmosphere",
                     "bootloader"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name),
                withIntermediateDirectories: true)
        }
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: root, name: "SWITCH SD")
        for _ in 0..<100 where state.visibleItems.count != 5 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(state.visibleItems.count, 5)
        XCTAssertEqual(state.visibleSelectionState, .none)

        // 勾选框逐个勾：不互斥。按名取（排序后前两项恰是两个
        // 非保留项，全勾上表头就是 .all 而非 .some）
        let first = state.visibleItems.first { $0.name == "atmosphere" }!
        let second = state.visibleItems.first { $0.name == "emuMMC" }!
        state.toggleCheckboxSelection(first)
        state.toggleCheckboxSelection(second)
        XCTAssertEqual(state.selectedVisibleCount, 2)
        XCTAssertEqual(state.visibleSelectionState, .some)
        state.toggleCheckboxSelection(first)
        XCTAssertEqual(state.selectedVisibleCount, 1)

        // 表头全选：根目录默认不勾 switch/Nintendo/emuMMC；
        // 先前手动勾的 emuMMC 也被重置掉，不混进全选结果
        state.toggleSelectAllVisible()
        XCTAssertEqual(state.selectedVisibleCount, 2)
        XCTAssertEqual(state.selectedItems.map(\.name),
                       ["atmosphere", "bootloader"])
        XCTAssertEqual(state.visibleSelectionState, .all)
        // 手动可勾保留文件夹
        let emuMMC = state.visibleItems.first { $0.name == "emuMMC" }!
        state.toggleCheckboxSelection(emuMMC)
        XCTAssertEqual(state.selectedVisibleCount, 3)
        // 取消全选：可见项全清，含手动勾的保留文件夹
        state.toggleSelectAllVisible()
        XCTAssertEqual(state.selectedVisibleCount, 0)
        XCTAssertEqual(state.visibleSelectionState, .none)
    }

    func testImportantFolderYellowHints() {
        let cases: [([String], String)] = [
            (["atmosphere", "contents"], "金手指和插件"),
            (["switch", "JKSV"], "存档备份"),
            (["switch", "DBI"], "DBI 配置"),
            (["bootloader"], "hekate 配置"),
            (["config"], "插件配置"),
        ]
        for (path, text) in cases {
            let hint = SDFolderHints.hint(pathComponents: path,
                                          isDirectory: true)
            XCTAssertEqual(hint?.text, text, path.joined(separator: "/"))
            XCTAssertEqual(hint?.kind, .important)
        }
        // 大小写不敏感；路径不对/不是文件夹不标记
        XCTAssertEqual(
            SDFolderHints.hint(pathComponents: ["Atmosphere", "Contents"],
                               isDirectory: true)?.text, "金手指和插件")
        XCTAssertNil(SDFolderHints.hint(
            pathComponents: ["contents"], isDirectory: true))
        XCTAssertNil(SDFolderHints.hint(
            pathComponents: ["atmosphere", "contents"], isDirectory: false))
        XCTAssertNil(SDFolderHints.hint(
            pathComponents: ["atmosphere"], isDirectory: true))
        // 根目录保留/强警告标记不变
        XCTAssertEqual(SDFolderHints.hint(
            pathComponents: ["switch"], isDirectory: true)?.kind, .keep)
        XCTAssertEqual(SDFolderHints.hint(
            pathComponents: ["emuMMC"], isDirectory: true)?.kind, .danger)
    }

    func testUpgradePlanLists() {
        XCTAssertTrue(SDCardUpgradePlan.isValidPack(
            childDirectoryNames: ["atmosphere", "bootloader", "switch"]))
        XCTAssertFalse(SDCardUpgradePlan.isValidPack(
            childDirectoryNames: ["atmosphere", "switch"]))
        let plan = SDCardUpgradePlan.make(
            existingNames: ["switch", "Nintendo", "emuMMC", "atmosphere",
                            "bootloader", "config", "payload.bin"],
            packNames: ["atmosphere", "bootloader", "config",
                        "payload.bin", "switch"],
            oldHasContents: true)
        XCTAssertEqual(Set(plan.deleteNames),
                       ["atmosphere", "bootloader", "config", "payload.bin"])
        XCTAssertEqual(Set(plan.installNames),
                       ["atmosphere", "bootloader", "config", "payload.bin"])
        XCTAssertEqual(Set(plan.keepNames),
                       ["switch", "Nintendo", "emuMMC"])
        XCTAssertEqual(plan.skippedPackKeepNames, ["switch"])
        XCTAssertTrue(plan.mergeContents)
    }

    func testUpgradePlanKeepFoldersInstalledWhenMissingOnCard() {
        // 卡上没有 switch/Nintendo 时，整合包里的照常放入
        for keep in ["switch", "Nintendo"] {
            let plan = SDCardUpgradePlan.make(
                existingNames: ["atmosphere", "bootloader"],
                packNames: ["atmosphere", "bootloader", keep],
                oldHasContents: false)
            XCTAssertTrue(plan.installNames.contains(keep), keep)
            XCTAssertTrue(plan.skippedPackKeepNames.isEmpty, keep)
            XCTAssertTrue(plan.keepNames.isEmpty, keep)
        }
        // emuMMC 不管卡上有没有，整合包里的永远不放入
        let emummc = SDCardUpgradePlan.make(
            existingNames: ["atmosphere", "bootloader"],
            packNames: ["atmosphere", "bootloader", "emuMMC"],
            oldHasContents: false)
        XCTAssertFalse(emummc.installNames.contains("emuMMC"))
        XCTAssertEqual(emummc.skippedPackKeepNames, ["emuMMC"])
        // 卡上有同名才跳过整合包的、保留卡上原有
        let existing = SDCardUpgradePlan.make(
            existingNames: ["atmosphere", "bootloader", "switch"],
            packNames: ["atmosphere", "bootloader", "switch",
                        "Nintendo"],
            oldHasContents: false)
        XCTAssertEqual(existing.skippedPackKeepNames, ["switch"])
        XCTAssertFalse(existing.installNames.contains("switch"))
        XCTAssertTrue(existing.installNames.contains("Nintendo"))
        // 大小写不同也算卡上已有：卡上 Switch、整合包 switch 跳过
        let cased = SDCardUpgradePlan.make(
            existingNames: ["atmosphere", "bootloader", "Switch",
                           "NINTENDO", "EmuMMC"],
            packNames: ["atmosphere", "bootloader", "switch",
                        "Nintendo", "emuMMC"],
            oldHasContents: false)
        XCTAssertEqual(Set(cased.skippedPackKeepNames),
                       ["switch", "Nintendo", "emuMMC"])
        XCTAssertEqual(Set(cased.installNames),
                       ["atmosphere", "bootloader"])
        XCTAssertEqual(Set(cased.keepNames),
                       ["Switch", "NINTENDO", "EmuMMC"])
    }

    func testOneClickUpgradeInstallsKeepFoldersMissingOnCard() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sd = base.appendingPathComponent("sd", isDirectory: true)
        let pack = base.appendingPathComponent("pack", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        func write(_ root: URL, _ relative: String,
                   _ contents: String) throws {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        func read(_ root: URL, _ relative: String) -> String? {
            try? String(contentsOf: root.appendingPathComponent(relative),
                        encoding: .utf8)
        }
        // 卡上只有旧 atmosphere/bootloader，没有保留三文件夹
        try write(sd, "atmosphere/package3", "old")
        try write(sd, "bootloader/old.bin", "old")
        try write(pack, "atmosphere/package3", "new")
        try write(pack, "bootloader/update.bin", "new")
        try write(pack, "switch/homebrew.nro", "nro")
        try write(pack, "Nintendo/content.dat", "nin")
        try write(pack, "emuMMC/emummc.ini", "ini")

        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.upgradeBackupRootOverride = base.appendingPathComponent(
            "backups", isDirectory: true)
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await state.prepareUpgrade(packURL: pack)
        let preview = try XCTUnwrap(state.upgradePreview)
        XCTAssertFalse(preview.plan.skippedPackKeepNames
            .contains("switch"))
        XCTAssertTrue(Set(preview.plan.installNames).isSuperset(
            of: ["switch", "Nintendo"]))
        XCTAssertFalse(preview.plan.installNames.contains("emuMMC"))
        XCTAssertEqual(preview.plan.skippedPackKeepNames, ["emuMMC"])
        state.requestUpgradeConfirm()
        state.requestUpgradeDangerConfirm()
        await state.confirmUpgrade()
        XCTAssertNil(state.errorMessage)
        XCTAssertTrue(state.upgradeCompletedPrompt)
        // 卡上原本没有的 switch/Nintendo 已从整合包放入；
        // emuMMC 即使整合包里有也不放入
        XCTAssertEqual(read(sd, "switch/homebrew.nro"), "nro")
        XCTAssertEqual(read(sd, "Nintendo/content.dat"), "nin")
        XCTAssertNil(read(sd, "emuMMC/emummc.ini"))
        XCTAssertEqual(read(sd, "atmosphere/package3"), "new")
    }

    func testOneClickUpgradeEndToEnd() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sd = base.appendingPathComponent("sd", isDirectory: true)
        let pack = base.appendingPathComponent("pack", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        func write(_ root: URL, _ relative: String, _ contents: String) throws {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        func read(_ root: URL, _ relative: String) -> String? {
            try? String(contentsOf: root.appendingPathComponent(relative),
                        encoding: .utf8)
        }
        // 卡上旧文件
        try write(sd, "switch/JKSV/save.dat", "save")
        try write(sd, "Nintendo/game.dat", "game")
        try write(sd, "emuMMC/emummc.ini", "ini")
        try write(sd, "atmosphere/package3", "old")
        try write(sd, "atmosphere/contents/0100/cheats/old.txt", "old-cheat")
        try write(sd, "atmosphere/contents/0100/cheats/same.txt", "keep-me")
        try write(sd, "bootloader/old.bin", "old")
        try write(sd, "config/old.ini", "old")
        try write(sd, "payload.bin", "old")
        // 整合包新文件
        try write(pack, "atmosphere/package3", "new")
        try write(pack, "atmosphere/contents/0100/cheats/same.txt", "overwrite?")
        try write(pack, "atmosphere/contents/0200/cheats/new.txt", "new-cheat")
        try write(pack, "bootloader/update.bin", "new")
        try write(pack, "config/new.ini", "new")
        try write(pack, "payload.bin", "new")
        try write(pack, "switch/evil.txt", "skip")
        try write(pack, "Nintendo/evil.txt", "skip")

        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        // 备份必须写临时目录，绝不污染真实 Backups 文件夹
        state.upgradeBackupRootOverride = base.appendingPathComponent(
            "backups", isDirectory: true)
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await state.prepareUpgrade(packURL: pack)
        let preview = try XCTUnwrap(state.upgradePreview)
        XCTAssertEqual(Set(preview.plan.keepNames),
                       ["switch", "Nintendo", "emuMMC"])
        XCTAssertTrue(preview.plan.mergeContents)
        XCTAssertEqual(preview.skippedContentsCount, 1)
        // 预览阶段不删任何文件
        XCTAssertEqual(read(sd, "payload.bin"), "old")

        state.requestUpgradeConfirm()
        XCTAssertTrue(state.upgradeConfirmPrompt)
        XCTAssertFalse(state.upgradeDangerConfirmPrompt)
        // 第一遍确认不执行，进入第二次确认（危险提示）
        state.requestUpgradeDangerConfirm()
        XCTAssertFalse(state.upgradeConfirmPrompt)
        XCTAssertTrue(state.upgradeDangerConfirmPrompt)
        XCTAssertEqual(read(sd, "payload.bin"), "old")
        // 危险提示返回第一遍确认，仍不执行
        state.dismissUpgradeDangerConfirm()
        XCTAssertTrue(state.upgradeConfirmPrompt)
        XCTAssertFalse(state.upgradeDangerConfirmPrompt)
        XCTAssertEqual(read(sd, "payload.bin"), "old")
        state.requestUpgradeDangerConfirm()
        XCTAssertTrue(state.upgradeDangerConfirmPrompt)
        await state.confirmUpgrade()
        XCTAssertFalse(state.upgradeDangerConfirmPrompt)
        XCTAssertNil(state.upgradePreview)
        XCTAssertNil(state.transfer)
        XCTAssertNil(state.errorMessage)
        XCTAssertTrue(state.upgradeCompletedPrompt)
        state.dismissUpgradeCompleted()
        XCTAssertFalse(state.upgradeCompletedPrompt)
        // 保留三文件夹原样，整合包同名内容不放入
        XCTAssertEqual(read(sd, "switch/JKSV/save.dat"), "save")
        XCTAssertNil(read(sd, "switch/evil.txt"))
        XCTAssertEqual(read(sd, "Nintendo/game.dat"), "game")
        XCTAssertNil(read(sd, "Nintendo/evil.txt"))
        XCTAssertEqual(read(sd, "emuMMC/emummc.ini"), "ini")
        // 旧删新放
        XCTAssertEqual(read(sd, "atmosphere/package3"), "new")
        XCTAssertNil(read(sd, "bootloader/old.bin"))
        XCTAssertEqual(read(sd, "bootloader/update.bin"), "new")
        XCTAssertNil(read(sd, "config/old.ini"))
        XCTAssertEqual(read(sd, "config/new.ini"), "new")
        XCTAssertEqual(read(sd, "payload.bin"), "new")
        // 金手指合并保留：旧的在、同名不覆盖、新的补进来
        XCTAssertEqual(read(sd, "atmosphere/contents/0100/cheats/old.txt"),
                       "old-cheat")
        XCTAssertEqual(read(sd, "atmosphere/contents/0100/cheats/same.txt"),
                       "keep-me")
        XCTAssertEqual(read(sd, "atmosphere/contents/0200/cheats/new.txt"),
                       "new-cheat")
    }

    func testUpgradePlanIgnoresSystemEntries() {
        // .Spotlight-V100/.Trashes 普通权限删不掉，绝不能进
        // 删除清单：曾删一半中止、大气层残缺开机 fatal error。
        let plan = SDCardUpgradePlan.make(
            existingNames: ["switch", "atmosphere", "bootloader",
                            ".Spotlight-V100", ".Trashes", ".fseventsd",
                            ".DS_Store", "._payload.bin",
                            ".some-unknown-hidden", ".config",
                            "System Volume Information", "$RECYCLE.BIN"],
            packNames: ["atmosphere", "bootloader", ".DS_Store",
                        ".Spotlight-V100", ".hidden-in-pack"],
            oldHasContents: false)
        XCTAssertEqual(Set(plan.deleteNames),
                       ["atmosphere", "bootloader"])
        XCTAssertEqual(Set(plan.installNames),
                       ["atmosphere", "bootloader"])
        XCTAssertEqual(Set(plan.ignoredSystemNames),
                       [".Spotlight-V100", ".Trashes", ".fseventsd",
                        ".DS_Store", "._payload.bin",
                        ".some-unknown-hidden", ".config",
                        "System Volume Information", "$RECYCLE.BIN"])
        // 点开头全部跳过，不靠名单认：没见过的隐藏条目也一样
        XCTAssertTrue(SDCardUpgradePlan.isSystemEntry(".trash-1000"))
        XCTAssertTrue(SDCardUpgradePlan.isSystemEntry(".anything-new"))
        XCTAssertTrue(SDCardUpgradePlan.isSystemEntry(".x"))
        XCTAssertFalse(SDCardUpgradePlan.isSystemEntry("atmosphere"))
        XCTAssertFalse(SDCardUpgradePlan.isSystemEntry("payload.bin"))
    }

    func testOneClickUpgradeSkipsSystemEntriesAndUndeletable() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sd = base.appendingPathComponent("sd", isDirectory: true)
        let pack = base.appendingPathComponent("pack", isDirectory: true)
        let locked = sd.appendingPathComponent("lockedold", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: base)
        }
        func write(_ root: URL, _ relative: String, _ contents: String) throws {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        func read(_ root: URL, _ relative: String) -> String? {
            try? String(contentsOf: root.appendingPathComponent(relative),
                        encoding: .utf8)
        }
        // 卡上旧大气层 + macOS 系统隐藏目录 + 删不掉的旧条目
        try write(sd, "switch/keep.dat", "keep")
        try write(sd, "atmosphere/package3", "old")
        try write(sd, "bootloader/old.bin", "old")
        try write(sd, ".Spotlight-V100/Store-V2/index.dat", "index")
        try write(sd, ".Trashes/501/junk.dat", "junk")
        try write(sd, ".fseventsd/fseventsd-uuid", "uuid")
        try write(sd, ".some-unknown-hidden/keep.dat", "hidden-keep")
        try write(sd, "lockedold/stuck.dat", "stuck")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: locked.path)
        // 整合包
        try write(pack, "atmosphere/package3", "new")
        try write(pack, "bootloader/update.bin", "new")
        try write(pack, ".hidden-in-pack/skip.dat", "skip")

        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.upgradeBackupRootOverride = base.appendingPathComponent(
            "backups", isDirectory: true)
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await state.prepareUpgrade(packURL: pack)
        let preview = try XCTUnwrap(state.upgradePreview)
        XCTAssertEqual(Set(preview.plan.deleteNames),
                       ["atmosphere", "bootloader", "lockedold"])
        XCTAssertEqual(Set(preview.plan.ignoredSystemNames),
                       [".Spotlight-V100", ".Trashes", ".fseventsd",
                        ".some-unknown-hidden"])
        state.requestUpgradeConfirm()
        state.requestUpgradeDangerConfirm()
        await state.confirmUpgrade()
        // 删不掉只警告跳过，升级照常完成、新文件放入
        XCTAssertNil(state.errorMessage)
        XCTAssertTrue(state.upgradeCompletedPrompt)
        XCTAssertEqual(read(sd, "atmosphere/package3"), "new")
        XCTAssertEqual(read(sd, "bootloader/update.bin"), "new")
        XCTAssertNil(read(sd, "bootloader/old.bin"))
        XCTAssertEqual(read(sd, "switch/keep.dat"), "keep")
        // 系统目录原样保留，删不掉的旧条目残留不影响完成
        XCTAssertEqual(read(sd, ".Spotlight-V100/Store-V2/index.dat"),
                       "index")
        XCTAssertEqual(read(sd, ".Trashes/501/junk.dat"), "junk")
        // 没见过的点开头条目原样保留，整合包里的点开头不放入
        XCTAssertEqual(read(sd, ".some-unknown-hidden/keep.dat"),
                       "hidden-keep")
        XCTAssertNil(read(sd, ".hidden-in-pack/skip.dat"))
        XCTAssertEqual(read(sd, "lockedold/stuck.dat"), "stuck")
    }

    func testOneClickUpgradeRejectsInvalidPack() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sd = base.appendingPathComponent("sd", isDirectory: true)
        let pack = base.appendingPathComponent("pack", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(
            at: sd.appendingPathComponent("atmosphere"),
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: pack.appendingPathComponent("atmosphere"),
            withIntermediateDirectories: true)
        let state = HekateUSBState(preferences: InMemoryPreferencesStore())
        state.adoptVolume(url: sd, name: "SWITCH SD")
        await state.prepareUpgrade(packURL: pack)
        XCTAssertNil(state.upgradePreview)
        XCTAssertFalse(state.upgradeCompletedPrompt)
        XCTAssertNotNil(state.errorMessage)
        // 校验失败不删卡上文件
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: sd.appendingPathComponent("atmosphere").path))
    }
}
