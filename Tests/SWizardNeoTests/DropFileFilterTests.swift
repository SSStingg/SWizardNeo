import XCTest
@testable import SWizardNeo

final class DropFileFilterTests: XCTestCase {

    func testResolveSupportedURLAcceptsSupportedExtension() {
        let url = URL(fileURLWithPath: "/tmp/game.nsp")

        let resolved = DropFileFilter.resolveSupportedURL(fromFileURLData: url.dataRepresentation)

        XCTAssertEqual(resolved, url)
    }

    func testResolveSupportedURLAcceptsUppercaseExtension() {
        let url = URL(fileURLWithPath: "/tmp/game.XCI")

        let resolved = DropFileFilter.resolveSupportedURL(fromFileURLData: url.dataRepresentation)

        XCTAssertEqual(resolved, url)
    }

    func testResolveSupportedURLRejectsUnsupportedExtension() {
        let url = URL(fileURLWithPath: "/tmp/readme.txt")

        let resolved = DropFileFilter.resolveSupportedURL(fromFileURLData: url.dataRepresentation)

        XCTAssertNil(resolved)
    }

    func testSupportedExtensionsMatchGameFormats() {
        // File picker should filter to exactly these extensions
        XCTAssertTrue(DropFileFilter.supportedExtensions.contains("nsp"))
        XCTAssertTrue(DropFileFilter.supportedExtensions.contains("nsz"))
        XCTAssertTrue(DropFileFilter.supportedExtensions.contains("xci"))
        XCTAssertTrue(DropFileFilter.supportedExtensions.contains("xcz"))
        XCTAssertEqual(DropFileFilter.supportedExtensions.count, 4)
    }

    func testResolveSupportedURLRejectsInvalidData() {
        let resolved = DropFileFilter.resolveSupportedURL(fromFileURLData: Data([0x01, 0x02, 0x03]))

        XCTAssertNil(resolved)
    }
}

extension DropFileFilterTests {
    private func makeTree(_ files: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drop-\(UUID().uuidString)")
        for file in files {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    func testFolderDropRecursivelyFindsPackagesAndIgnoresRest() throws {
        let root = try makeTree([
            "upd-v1.0.2/update.nsz",
            "xci本体/game.xci",
            "readme.txt",
            "cover.jpg",
        ])
        let result = DropFileFilter.resolveInstallDrop([root])
        XCTAssertEqual(result.accepted.map(\.lastPathComponent).sorted(),
                       ["game.xci", "update.nsz"])
        XCTAssertEqual(result.rejected.count, 2)
        let notice = DropFileFilter.installDropNotice(result)
        XCTAssertNotNil(notice)
        XCTAssertTrue(notice?.contains("2") ?? false)
    }

    func testCheatFileGuidance() throws {
        let root = try makeTree(["0100ABC/cheats/BUILDID.txt"])
        let result = DropFileFilter.resolveInstallDrop(
            [root.appendingPathComponent("0100ABC/cheats/BUILDID.txt")])
        XCTAssertTrue(result.accepted.isEmpty)
        XCTAssertEqual(result.rejected.first?.kind, .cheat)
        XCTAssertTrue(DropFileFilter.installDropNotice(result)?
            .contains("Mods & Cheats") ?? false)
    }

    func testPatchFolderGuidance() throws {
        let root = try makeTree([
            "汉化补丁/atmosphere/contents/0100ABC/romfs/data.bin",
        ])
        let result = DropFileFilter.resolveInstallDrop(
            [root.appendingPathComponent("汉化补丁")])
        XCTAssertTrue(result.accepted.isEmpty)
        XCTAssertEqual(result.rejected.first?.kind, .modPatch)
    }

    func testArchiveAndHomebrewGuidance() {
        XCTAssertEqual(DropFileFilter.classify(
            URL(fileURLWithPath: "/tmp/game.zip")), .archive)
        XCTAssertEqual(DropFileFilter.classify(
            URL(fileURLWithPath: "/tmp/tool.nro")), .homebrew)
        XCTAssertEqual(DropFileFilter.classify(
            URL(fileURLWithPath: "/tmp/readme.txt")), .other)
    }

    func testEmptyFolderReported() throws {
        let root = try makeTree(["empty/notes.md"])
        let result = DropFileFilter.resolveInstallDrop(
            [root.appendingPathComponent("empty")])
        XCTAssertTrue(result.accepted.isEmpty)
        XCTAssertEqual(result.emptyFolders,
                       [DropFileFilter.EmptyFolder(name: "empty", fileCount: 1)])
        XCTAssertNotNil(DropFileFilter.installDropNotice(result))
    }

    func testPurePackageDropHasNoNotice() throws {
        let root = try makeTree(["game.nsp"])
        let result = DropFileFilter.resolveInstallDrop(
            [root.appendingPathComponent("game.nsp")])
        XCTAssertEqual(result.accepted.count, 1)
        XCTAssertNil(DropFileFilter.installDropNotice(result))
    }
}

extension DropFileFilterTests {
    // 重叠/重复拖入：同一文件夹拖两次、父子文件夹一起
    // 拖、文件与装着它的文件夹一起拖，都不误报
    // 「没有游戏包」，包与被拒文件也只记一次。
    func testOverlappingAndDuplicateFoldersNotReportedEmpty() throws {
        let root = try makeTree([
            "pkg/game.nsp",
            "pkg/readme.txt",
            "pkg/inner/other.nsz",
        ])
        let pkg = root.appendingPathComponent("pkg")
        let inner = pkg.appendingPathComponent("inner")

        let duplicate = DropFileFilter.resolveInstallDrop([pkg, pkg])
        XCTAssertEqual(duplicate.accepted.count, 2)
        XCTAssertEqual(duplicate.rejected.count, 1)
        XCTAssertTrue(duplicate.emptyFolders.isEmpty)

        let parentChild = DropFileFilter.resolveInstallDrop([pkg, inner])
        XCTAssertEqual(parentChild.accepted.count, 2)
        XCTAssertTrue(parentChild.emptyFolders.isEmpty)

        let fileAndFolder = DropFileFilter.resolveInstallDrop(
            [pkg.appendingPathComponent("game.nsp"), pkg])
        XCTAssertEqual(fileAndFolder.accepted.count, 2)
        XCTAssertTrue(fileAndFolder.emptyFolders.isEmpty)
    }

    // 符号链接别名与不存在路径的另一种拼写（/var 与
    // /private/var）都按规范化键去重，只记一次。
    func testSymlinkAliasAndNonexistentSpellingDeduped() throws {
        let root = try makeTree(["pkg/game.nsp"])
        let pkg = root.appendingPathComponent("pkg")
        let link = root.appendingPathComponent("link.nsp")
        try FileManager.default.createSymbolicLink(
            at: link,
            withDestinationURL: pkg.appendingPathComponent("game.nsp"))
        let alias = DropFileFilter.resolveInstallDrop([link, pkg])
        XCTAssertEqual(alias.accepted.count, 1)
        XCTAssertTrue(alias.emptyFolders.isEmpty)

        let missing = root.appendingPathComponent("missing.nsp")
        var spellings = [missing, missing]
        if root.path.hasPrefix("/var/") {
            spellings.append(URL(
                fileURLWithPath: "/private" + missing.path))
        }
        let gone = DropFileFilter.resolveInstallDrop(spellings)
        XCTAssertEqual(gone.rejected.count, 1)
    }

    func testDuplicateEmptyFolderReportedOnce() throws {
        let root = try makeTree(["empty/notes.md"])
        let empty = root.appendingPathComponent("empty")
        let result = DropFileFilter.resolveInstallDrop([empty, empty])
        XCTAssertEqual(result.emptyFolders.count, 1)
    }

    // 扩展名优先于汉化/补丁名字启发。
    func testClassifyExtensionBeatsPatchNameHeuristic() {
        XCTAssertEqual(DropFileFilter.classify(
            URL(fileURLWithPath: "/tmp/汉化补丁.zip")), .archive)
        XCTAssertEqual(DropFileFilter.classify(
            URL(fileURLWithPath: "/tmp/汉化.nro")), .homebrew)
        XCTAssertEqual(DropFileFilter.classify(
            URL(fileURLWithPath: "/tmp/补丁说明.txt")), .modPatch)
    }

    // 无包文件夹折叠保留最高优先级指路（压缩包先解压），
    // 忽略计数用文件夹里的真实文件数。
    func testNoPackageFolderKeepsBestGuidanceAndRealCount() throws {
        let root = try makeTree([
            "game.nsp",
            "stuff/a.zip",
            "stuff/b.nro",
            "stuff/c.txt",
            "stuff/d.md",
        ])
        let stuff = root.appendingPathComponent("stuff")

        let alone = DropFileFilter.resolveInstallDrop([stuff])
        XCTAssertTrue(alone.accepted.isEmpty)
        XCTAssertTrue(alone.emptyFolders.isEmpty)
        XCTAssertEqual(alone.rejected.count, 1)
        XCTAssertEqual(alone.rejected.first?.kind, .archive)
        XCTAssertEqual(alone.rejected.first?.name, "a.zip")
        XCTAssertEqual(alone.rejected.first?.fileCount, 4)
        XCTAssertTrue(DropFileFilter.installDropNotice(alone)?
            .contains("解压") ?? false)

        let withGame = DropFileFilter.resolveInstallDrop(
            [root.appendingPathComponent("game.nsp"), stuff])
        let notice = DropFileFilter.installDropNotice(withGame)
        XCTAssertTrue(notice?.contains("忽略 4 个") ?? false,
                      "notice: \(notice ?? "nil")")
    }

    func testNoPackageFolderWithOnlyHomebrewGuidesToSwitchFolder() throws {
        let root = try makeTree(["tools/a.nro", "tools/b.txt"])
        let result = DropFileFilter.resolveInstallDrop(
            [root.appendingPathComponent("tools")])
        XCTAssertEqual(result.rejected.first?.kind, .homebrew)
        XCTAssertEqual(result.rejected.first?.fileCount, 2)
        XCTAssertTrue(result.emptyFolders.isEmpty)
    }

    // 目录数计入扫描上限：空目录树也截断，且截断时
    // 不下「没有游戏包」的结论。
    func testDirectoryCountCountsTowardScanLimit() throws {
        let root = try makeTree(["seed.txt"])
        var dir = root
        for index in 0..<10 {
            dir = dir.appendingPathComponent("d\(index)")
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
        }
        let result = DropFileFilter.resolveInstallDrop(
            [root], maxScannedEntries: 5)
        XCTAssertTrue(result.truncated)
        XCTAssertTrue(result.emptyFolders.isEmpty)
    }

    // 拖入结果本体→更新→DLC 排序，不预跳任何包。
    func testAcceptedSortedBaseUpdateDLC() throws {
        let root = try makeTree([
            "Game [0100000000001001][DLC].nsp",
            "Game [0100000000001800][UPD].nsz",
            "Game [0100000000001000].nsp",
            "Game.xci",
        ])
        let result = DropFileFilter.resolveInstallDrop([root])
        XCTAssertEqual(result.accepted.map(\.lastPathComponent), [
            "Game.xci",
            "Game [0100000000001000].nsp",
            "Game [0100000000001800][UPD].nsz",
            "Game [0100000000001001][DLC].nsp",
        ])
    }
}
