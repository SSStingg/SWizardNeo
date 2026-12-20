import AppKit
import Foundation
import Localization
import Observation

/// 应用版本唯一真源：界面、Info.plist（构建脚本读此常量）、更新比较都以它为准。
/// 发新版时只改这里（或构建时 --version 覆盖），不要再从 git tag 推版本号。
enum AppVersionInfo {
    static let current = "1.0.1"
    static let githubURL = URL(string: "https://github.com/SSStingg/SWizardNeo")!
    static let latestReleaseAPIURL = URL(
        string: "https://api.github.com/repos/SSStingg/SWizardNeo/releases/latest")!
    static let installedAppURL = URL(fileURLWithPath: "/Applications/SWizardNeo.app")

    static var semantic: SemanticVersion {
        SemanticVersion(current) ?? SemanticVersion(components: [1, 0, 0])
    }
}

/// 语义化版本：解析 "v1.2.3" / "1.2" / "1.2.3-beta.1"，按数值逐段比较。
struct SemanticVersion: Comparable, Equatable, Sendable {
    let components: [Int]
    let prerelease: [String]

    init(components: [Int], prerelease: [String] = []) {
        self.components = components
        self.prerelease = prerelease
    }

    init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text = String(text.dropFirst())
        }
        // 构建元数据（+build）不参与比较
        if let plus = text.firstIndex(of: "+") {
            text = String(text[..<plus])
        }
        var core = text
        var prerelease: [String] = []
        if let dash = text.firstIndex(of: "-") {
            core = String(text[..<dash])
            let tail = String(text[text.index(after: dash)...])
            guard !tail.isEmpty else { return nil }
            prerelease = tail.split(separator: ".").map(String.init)
            guard prerelease.allSatisfy({ !$0.isEmpty }) else { return nil }
        }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isNumber),
                  let value = Int(part) else { return nil }
            numbers.append(value)
        }
        self.components = numbers
        self.prerelease = prerelease
    }

    /// 宽松解析：取第一个空白分隔的 token（容忍 "1.2.3 (45)" 这类显示串）。
    static func parseLoose(_ raw: String) -> SemanticVersion? {
        guard let first = raw.split(whereSeparator: \.isWhitespace).first else {
            return nil
        }
        return SemanticVersion(String(first))
    }

    var displayString: String {
        var padded = components
        while padded.count < 3 { padded.append(0) }
        var text = padded.map(String.init).joined(separator: ".")
        if !prerelease.isEmpty {
            text += "-" + prerelease.joined(separator: ".")
        }
        return text
    }

    static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        !(lhs < rhs) && !(rhs < lhs)
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        // 正式版大于预发布版：1.0.0 > 1.0.0-beta
        if lhs.prerelease.isEmpty != rhs.prerelease.isEmpty {
            return !lhs.prerelease.isEmpty
        }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) {
            if left == right { continue }
            if let leftNumber = Int(left), let rightNumber = Int(right) {
                return leftNumber < rightNumber
            }
            // 纯数字标识小于字母标识（semver 规则）
            if Int(left) != nil { return true }
            if Int(right) != nil { return false }
            return left < right
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

/// GitHub Release（只取更新需要的字段）。
struct GitHubRelease: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let name: String
        let downloadURL: URL

        enum CodingKeys: String, CodingKey {
            case name
            case downloadURL = "browser_download_url"
        }
    }

    let tagName: String
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
    }

    var version: SemanticVersion? { SemanticVersion(tagName) }

    /// 选可安装资产：优先 macOS dmg，其次任意 dmg，再 zip；校验文件等一律跳过。
    var installableAsset: Asset? {
        let zips = assets.filter { $0.name.lowercased().hasSuffix(".zip") }
        let dmgs = assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        func preferMacOS(_ candidates: [Asset]) -> Asset? {
            candidates.first { $0.name.lowercased().contains("macos") }
                ?? candidates.first
        }
        return preferMacOS(dmgs) ?? preferMacOS(zips)
    }

    /// 有比当前版本新、且带可安装资产的 Release 才算有更新。
    static func availableUpdate(current: SemanticVersion,
                                release: GitHubRelease) -> SemanticVersion? {
        guard let latest = release.version, latest > current,
              release.installableAsset != nil else { return nil }
        return latest
    }
}

enum AppUpdateError: LocalizedError {
    case downloadFailed(statusCode: Int)
    case appNotFoundInPackage
    case packageValidationFailed
    case replaceFailed(detail: String)
    case operationFailed(detail: String)

    var errorDescription: String? {
        switch self {
        case .downloadFailed(let statusCode):
            trf("下载更新失败（HTTP {0}）。", statusCode)
        case .appNotFoundInPackage:
            tr("更新包中未找到 SWizardNeo.app，已取消更新，当前应用未受影响。")
        case .packageValidationFailed:
            tr("更新包校验失败，已取消更新，当前应用未受影响。")
        case .replaceFailed(let detail):
            trf("替换应用失败：{0}。已恢复当前应用。", detail)
        case .operationFailed(let detail):
            detail
        }
    }
}

/// 启动时静默查 GitHub 最新 Release；有新版时界面版本号旁出现红色向上箭头，
/// 点击下载资产、校验后替换 /Applications/SWizardNeo.app 并重启。
/// 无网 / 无 Release / 解析失败一律静默，不打扰用户。
@MainActor
@Observable
final class AppUpdateState {
    enum Phase: Equatable {
        case idle
        case downloading
        case installing
    }

    let currentVersion: SemanticVersion
    private(set) var availableVersion: SemanticVersion?
    private(set) var phase: Phase = .idle
    private(set) var updateError: String?
    private var availableRelease: GitHubRelease?
    private var hasChecked = false

    var isUpdating: Bool { phase != .idle }

    /// 传输忙碌探针（AppState 注入）：更新入口与重启前都查，
    /// 传输中不开始更新、不自动重启，避免重启掐断传输。
    @ObservationIgnored var isTransferBusy: @MainActor () -> Bool = { false }

    init(currentVersion: SemanticVersion = AppVersionInfo.semantic) {
        self.currentVersion = currentVersion
    }

    /// 启动检查（只查一次）。任何失败都静默：不弹窗、不报错。
    func checkForUpdates() {
        guard !hasChecked else { return }
        hasChecked = true
        let current = currentVersion
        Task { [weak self] in
            guard let release = await Self.fetchLatestRelease(),
                  let latest = GitHubRelease.availableUpdate(
                    current: current, release: release) else { return }
            self?.availableRelease = release
            self?.availableVersion = latest
        }
    }

    private static func fetchLatestRelease() async -> GitHubRelease? {
        var request = URLRequest(url: AppVersionInfo.latestReleaseAPIURL)
        request.setValue("application/vnd.github+json",
                         forHTTPHeaderField: "Accept")
        request.timeoutInterval = 10
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else {
            return nil
        }
        return try? JSONDecoder().decode(GitHubRelease.self, from: data)
    }

    /// 一键自动更新：下载 → 解压 → 校验 → 备份替换 → 重启。
    /// 替换前的任何失败都不动当前应用；替换失败回滚备份。
    func performUpdate() {
        guard phase == .idle, let release = availableRelease,
              let asset = release.installableAsset,
              let targetVersion = release.version else { return }
        // 与传输互斥：传输中不开始更新（下载完还要重启，会掐断传输）
        guard !isTransferBusy() else {
            updateError = tr("正在传输中，等传输结束后再更新。")
            return
        }
        updateError = nil
        phase = .downloading
        Task { [weak self] in
            do {
                let packageURL = try await Self.download(asset: asset)
                self?.phase = .installing
                try await Task.detached(priority: .userInitiated) {
                    try Self.install(packageURL: packageURL,
                                     expectedVersion: targetVersion)
                }.value
                // 重启前再查 busy：下载/安装期间可能新起了文件传输，
                // 此时不自动重启（新版已装好，手动重启即可生效）。
                if self?.isTransferBusy() == true {
                    self?.phase = .idle
                    self?.updateError = tr("新版已安装，正在传输中未自动重启；传输结束后请手动重启应用。")
                    return
                }
                Self.relaunchInstalledApp()
            } catch {
                self?.phase = .idle
                self?.updateError = trf("更新失败：{0}",
                                        error.localizedDescription)
            }
        }
    }

    func clearError() { updateError = nil }

    private static func download(asset: GitHubRelease.Asset) async throws -> URL {
        let (tempURL, response) = try await URLSession.shared.download(
            from: asset.downloadURL)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw AppUpdateError.downloadFailed(statusCode: http.statusCode)
        }
        // download 的临时文件在返回后会被系统回收，先挪到自己的临时目录，
        // 并保留原始扩展名供解压方式判断。
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SWizardNeo-update-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(asset.name)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        return destination
    }

    /// 同步安装（在后台线程跑）：解压、找 .app、校验版本与可执行文件，
    /// 全部通过后才动 /Applications，且先备份旧版、失败回滚。
    nonisolated static func install(packageURL: URL,
                                    expectedVersion: SemanticVersion) throws {
        let fm = FileManager.default
        let workDirectory = packageURL.deletingLastPathComponent()
        defer { try? fm.removeItem(at: workDirectory) }

        let extractedApp: URL
        if packageURL.pathExtension.lowercased() == "dmg" {
            extractedApp = try extractFromDMG(packageURL, workDirectory: workDirectory)
        } else {
            let unzipDirectory = workDirectory.appendingPathComponent(
                "unzipped", isDirectory: true)
            try fm.createDirectory(at: unzipDirectory,
                                   withIntermediateDirectories: true)
            try runProcess("/usr/bin/ditto",
                           ["-x", "-k", packageURL.path, unzipDirectory.path])
            guard let found = findAppBundle(in: unzipDirectory) else {
                throw AppUpdateError.appNotFoundInPackage
            }
            extractedApp = found
        }

        try validate(appURL: extractedApp, expectedVersion: expectedVersion)
        try replaceInstalledApp(with: extractedApp)
    }

    nonisolated private static func extractFromDMG(
        _ dmgURL: URL, workDirectory: URL) throws -> URL {
        let mountPoint = workDirectory.appendingPathComponent(
            "mount", isDirectory: true)
        try FileManager.default.createDirectory(
            at: mountPoint, withIntermediateDirectories: true)
        try runProcess("/usr/bin/hdiutil",
                       ["attach", dmgURL.path, "-nobrowse", "-readonly",
                        "-mountpoint", mountPoint.path])
        defer { detachMountPoint(mountPoint) }
        guard let found = findAppBundle(in: mountPoint) else {
            throw AppUpdateError.appNotFoundInPackage
        }
        // 挂载卷只读且马上要卸载，先把 .app 拷出来再走校验/替换。
        let copied = workDirectory.appendingPathComponent("SWizardNeo.app")
        try runProcess("/usr/bin/ditto", [found.path, copied.path])
        return copied
    }

    /// 卸载 DMG 挂载点：detach 失败不留挂载，diskutil 强卸兜底后再试一次。
    /// 否则后续删临时目录会撞上仍挂着的只读卷，挂载与临时目录一起泄漏。
    nonisolated private static func detachMountPoint(_ mountPoint: URL) {
        if (try? runProcess("/usr/bin/hdiutil",
                            ["detach", mountPoint.path, "-force"])) != nil {
            return
        }
        if (try? runProcess("/usr/sbin/diskutil",
                            ["unmount", "force", mountPoint.path])) != nil {
            return
        }
        _ = try? runProcess("/usr/bin/hdiutil",
                            ["detach", mountPoint.path, "-force"])
    }

    /// 在目录里找 SWizardNeo.app（顶层优先，其次一层子目录，
    /// 兼容 zip 里套一层 SWizardNeo-vX.Y.Z/ 的打包方式）。
    nonisolated static func findAppBundle(in directory: URL) -> URL? {
        let fm = FileManager.default
        let direct = directory.appendingPathComponent("SWizardNeo.app")
        if fm.fileExists(atPath: direct.path) { return direct }
        guard let children = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey])
        else { return nil }
        for child in children {
            let nested = child.appendingPathComponent("SWizardNeo.app")
            if fm.fileExists(atPath: nested.path) { return nested }
            if child.pathExtension == "app",
               child.lastPathComponent == "SWizardNeo.app" {
                return child
            }
        }
        return nil
    }

    /// 校验更新包：可执行文件在、Info.plist 版本与 Release tag 一致。
    /// 对不上宁可取消更新，也不能把坏包换上去。
    nonisolated static func validate(appURL: URL,
                                     expectedVersion: SemanticVersion) throws {
        let fm = FileManager.default
        let executable = appURL.appendingPathComponent(
            "Contents/MacOS/SWizardNeo")
        guard fm.isExecutableFile(atPath: executable.path) else {
            throw AppUpdateError.packageValidationFailed
        }
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(
                from: data, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == "com.swizardneo.app",
              let shortVersion = plist["CFBundleShortVersionString"] as? String,
              let packaged = SemanticVersion(shortVersion),
              packaged == expectedVersion else {
            throw AppUpdateError.packageValidationFailed
        }
    }

    /// 备份替换：新版先 ditto 到 /Applications 下的暂存目录（同卷、完整拷贝），
    /// 再把旧版挪成备份、新版挪到位；任一步失败都把旧版挪回来。
    nonisolated static func replaceInstalledApp(with newAppURL: URL) throws {
        let fm = FileManager.default
        let target = AppVersionInfo.installedAppURL
        let suffix = UUID().uuidString
        let staging = URL(fileURLWithPath:
            "/Applications/.SWizardNeo.app.update-\(suffix)")
        let backup = URL(fileURLWithPath:
            "/Applications/.SWizardNeo.app.backup-\(suffix)")
        do {
            try runProcess("/usr/bin/ditto", [newAppURL.path, staging.path])
            // 去掉隔离属性，避免新版首次启动被 Gatekeeper 拦。
            _ = try? runProcess("/usr/bin/xattr",
                                ["-dr", "com.apple.quarantine", staging.path])
            if fm.fileExists(atPath: target.path) {
                try fm.moveItem(at: target, to: backup)
            }
            do {
                try fm.moveItem(at: staging, to: target)
            } catch {
                // 新版没到位：把旧版挪回来，当前应用保持原样。
                if fm.fileExists(atPath: backup.path),
                   !fm.fileExists(atPath: target.path) {
                    try? fm.moveItem(at: backup, to: target)
                }
                throw error
            }
            try? fm.removeItem(at: backup)
        } catch {
            try? fm.removeItem(at: staging)
            // 补全回滚：旧版已挪成备份、新版没到位时把备份挪回原位
            // （内层已恢复则 target 存在，此处不重复动）。
            // 恢复仍失败则保留备份不删，并在错误里给出路径供手动恢复。
            var detail = error.localizedDescription
            var restoreFailed = false
            if fm.fileExists(atPath: backup.path),
               !fm.fileExists(atPath: target.path) {
                do {
                    try fm.moveItem(at: backup, to: target)
                } catch {
                    restoreFailed = true
                    detail += trf("；旧版备份保留在 {0}，可手动恢复", backup.path)
                }
            }
            if !restoreFailed, let updateError = error as? AppUpdateError {
                throw updateError
            }
            throw AppUpdateError.replaceFailed(detail: detail)
        }
    }

    /// 等当前进程退出后再打开新版，避免新旧实例撞车。
    /// 按 PID 轮询退出（上限 30 秒，超时也打开，避免永不重启）。
    private static func relaunchInstalledApp() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "i=0; while kill -0 \"$2\" 2>/dev/null && [ \"$i\" -lt 300 ]; "
                + "do sleep 0.1; i=$((i+1)); done; /usr/bin/open \"$1\"",
            "swizardneo-relaunch", AppVersionInfo.installedAppURL.path,
            String(ProcessInfo.processInfo.processIdentifier)
        ]
        try? process.run()
        NSApplication.shared.terminate(nil)
    }

    @discardableResult
    nonisolated static func runProcess(_ executable: String,
                                       _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        try process.run()
        let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(data: data, encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw AppUpdateError.operationFailed(
                detail: output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output
    }
}
