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
        XCTAssertEqual(result.emptyFolders, ["empty"])
        XCTAssertNotNil(DropFileFilter.installDropNotice(result))
    }

    func testQueueSkipReasonShownVerbatim() throws {
        let root = try makeTree(["merged.xci"])
        let result = DropFileFilter.resolveInstallDrop(
            [root.appendingPathComponent("merged.xci")])
        let reason = "已跳过 upd.nsz：主程序包内已包含此更新（已读包内票据核对），重复安装会被 DBI 拒绝。"
        let notice = DropFileFilter.installDropNotice(
            result, queuedCount: 1, queueSkippedReasons: [reason])
        XCTAssertTrue(notice?.contains("主程序包内已包含此更新") == true)
        XCTAssertFalse(notice?.contains("已在队列中") == true)
    }

    func testPurePackageDropHasNoNotice() throws {
        let root = try makeTree(["game.nsp"])
        let result = DropFileFilter.resolveInstallDrop(
            [root.appendingPathComponent("game.nsp")])
        XCTAssertEqual(result.accepted.count, 1)
        XCTAssertNil(DropFileFilter.installDropNotice(result))
    }
}
