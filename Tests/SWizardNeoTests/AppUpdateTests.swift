import XCTest
@testable import SWizardNeo

final class AppUpdateTests: XCTestCase {

    // MARK: - 版本解析与比较

    func testCurrentVersionIsUnified100() {
        XCTAssertEqual(AppVersionInfo.current, "1.0.3")
        XCTAssertEqual(AppVersionInfo.semantic, SemanticVersion("1.0.3"))
    }

    func testParseStripsVPrefixAndBuildMetadata() {
        XCTAssertEqual(SemanticVersion("v1.2.3"), SemanticVersion("1.2.3"))
        XCTAssertEqual(SemanticVersion("V2.0.0"), SemanticVersion("2.0.0"))
        XCTAssertEqual(SemanticVersion("1.2.3+build.5"), SemanticVersion("1.2.3"))
        XCTAssertEqual(SemanticVersion("  v1.0.1\n"), SemanticVersion("1.0.1"))
    }

    func testParseRejectsInvalidVersions() {
        XCTAssertNil(SemanticVersion(""))
        XCTAssertNil(SemanticVersion("dev"))
        XCTAssertNil(SemanticVersion("v1.x.0"))
        XCTAssertNil(SemanticVersion("1..2"))
        XCTAssertNil(SemanticVersion("1.2.3-"))
        XCTAssertNil(SemanticVersion("release-1.2.3"))
    }

    func testNumericComparisonNotLexicographic() {
        XCTAssertTrue(SemanticVersion("1.10.0")! > SemanticVersion("1.9.9")!)
        XCTAssertTrue(SemanticVersion("2.0.0")! > SemanticVersion("1.99.99")!)
        XCTAssertTrue(SemanticVersion("1.0.1")! > SemanticVersion("1.0.0")!)
        XCTAssertFalse(SemanticVersion("1.0.0")! > SemanticVersion("1.0.0")!)
        XCTAssertFalse(SemanticVersion("0.9.9")! > SemanticVersion("1.0.0")!)
    }

    func testMissingComponentsPadWithZero() {
        XCTAssertEqual(SemanticVersion("1.2"), SemanticVersion("1.2.0"))
        XCTAssertTrue(SemanticVersion("1.2.1")! > SemanticVersion("1.2")!)
        XCTAssertEqual(SemanticVersion("1.2")!.displayString, "1.2.0")
    }

    func testPrereleaseSortsBelowRelease() {
        XCTAssertTrue(SemanticVersion("1.1.0-beta.1")! < SemanticVersion("1.1.0")!)
        XCTAssertTrue(SemanticVersion("1.1.0-beta.2")! > SemanticVersion("1.1.0-beta.1")!)
        XCTAssertTrue(SemanticVersion("1.1.0-alpha")! < SemanticVersion("1.1.0-beta")!)
        XCTAssertEqual(SemanticVersion("1.1.0-beta.1")!.displayString, "1.1.0-beta.1")
    }

    func testParseLooseToleratesDisplaySuffix() {
        XCTAssertEqual(SemanticVersion.parseLoose("1.2.3 (45)"),
                       SemanticVersion("1.2.3"))
        XCTAssertNil(SemanticVersion.parseLoose("dev"))
    }

    // MARK: - Release 资产选择与更新判定

    private func release(tag: String, assets: [String]) throws -> GitHubRelease {
        let assetJSON = assets.map {
            """
            {"name": "\($0)",
             "browser_download_url": "https://example.com/\($0)"}
            """
        }.joined(separator: ",")
        let json = """
        {"tag_name": "\(tag)", "assets": [\(assetJSON)]}
        """
        return try JSONDecoder().decode(GitHubRelease.self,
                                        from: Data(json.utf8))
    }

    func testInstallableAssetPrefersDMGOverZipAndChecksums() throws {
        let release = try release(tag: "v1.1.0", assets: [
            "SWizardNeo-v1.1.0-macos-arm64.zip.sha256",
            "SWizardNeo-v1.1.0.dmg",
            "SWizardNeo-v1.1.0-macos-arm64.zip"
        ])
        XCTAssertEqual(release.installableAsset?.name,
                       "SWizardNeo-v1.1.0.dmg")
    }

    func testInstallableAssetFallsBackToZip() throws {
        let release = try release(tag: "v1.1.0",
                                  assets: ["SWizardNeo-v1.1.0-macos-arm64.zip"])
        XCTAssertEqual(release.installableAsset?.name,
                       "SWizardNeo-v1.1.0-macos-arm64.zip")
    }

    func testInstallableAssetNilWithoutZipOrDMG() throws {
        let release = try release(tag: "v1.1.0",
                                  assets: ["notes.txt", "checksums.sha256"])
        XCTAssertNil(release.installableAsset)
    }

    func testAvailableUpdateOnlyWhenNewerWithAsset() throws {
        let current = SemanticVersion("1.0.0")!
        let newer = try release(tag: "v1.1.0",
                                assets: ["SWizardNeo-v1.1.0-macos-arm64.zip"])
        XCTAssertEqual(GitHubRelease.availableUpdate(current: current,
                                                     release: newer),
                       SemanticVersion("1.1.0"))

        let same = try release(tag: "v1.0.0",
                               assets: ["SWizardNeo-v1.0.0-macos-arm64.zip"])
        XCTAssertNil(GitHubRelease.availableUpdate(current: current,
                                                   release: same))

        let older = try release(tag: "v0.9.0",
                                assets: ["SWizardNeo-v0.9.0-macos-arm64.zip"])
        XCTAssertNil(GitHubRelease.availableUpdate(current: current,
                                                   release: older))

        let noAsset = try release(tag: "v1.1.0", assets: [])
        XCTAssertNil(GitHubRelease.availableUpdate(current: current,
                                                   release: noAsset))

        let badTag = try release(tag: "nightly",
                                 assets: ["SWizardNeo-macos-arm64.zip"])
        XCTAssertNil(GitHubRelease.availableUpdate(current: current,
                                                   release: badTag))
    }

    // MARK: - 更新包查找与校验

    func testFindAppBundleTopLevelAndNested() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let nested = root.appendingPathComponent("SWizardNeo-v1.1.0")
            .appendingPathComponent("SWizardNeo.app")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        // contentsOfDirectory 返回的路径已解析符号链接（/var → /private/var），
        // 与 temporaryDirectory 拼出的路径字面不同，比较前两边都解析。
        XCTAssertEqual(AppUpdateState.findAppBundle(in: root)?
                           .resolvingSymlinksInPath().path,
                       nested.resolvingSymlinksInPath().path)

        let direct = root.appendingPathComponent("SWizardNeo.app")
        try fm.createDirectory(at: direct, withIntermediateDirectories: true)
        XCTAssertEqual(AppUpdateState.findAppBundle(in: root)?
                           .resolvingSymlinksInPath().path,
                       direct.resolvingSymlinksInPath().path)
    }

    func testValidateRejectsVersionMismatchAndMissingExecutable() throws {
        let fm = FileManager.default
        let app = fm.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("SWizardNeo.app")
        defer { try? fm.removeItem(at: app.deletingLastPathComponent()) }
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)

        // 无可执行文件 → 校验失败
        XCTAssertThrowsError(try AppUpdateState.validate(
            appURL: app, expectedVersion: SemanticVersion("1.1.0")!))

        let executable = macOS.appendingPathComponent("SWizardNeo")
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try fm.setAttributes([.posixPermissions: 0o755],
                             ofItemAtPath: executable.path)
        func writePlist(bundleID: String, version: String) throws {
            let plist: [String: Any] = [
                "CFBundleIdentifier": bundleID,
                "CFBundleShortVersionString": version
            ]
            let plistData = try PropertyListSerialization.data(
                fromPropertyList: plist, format: .xml, options: 0)
            try plistData.write(
                to: app.appendingPathComponent("Contents/Info.plist"))
        }

        // Bundle ID 不是本应用（冒名包）→ 校验失败，哪怕版本对得上
        try writePlist(bundleID: "com.example.other", version: "1.0.0")
        XCTAssertThrowsError(try AppUpdateState.validate(
            appURL: app, expectedVersion: SemanticVersion("1.0.0")!))

        try writePlist(bundleID: "com.swizardneo.app", version: "1.0.0")
        // 包内版本与 Release tag 不一致 → 校验失败，不许替换
        XCTAssertThrowsError(try AppUpdateState.validate(
            appURL: app, expectedVersion: SemanticVersion("1.1.0")!))
        // 一致 → 通过
        XCTAssertNoThrow(try AppUpdateState.validate(
            appURL: app, expectedVersion: SemanticVersion("1.0.0")!))
    }
}
