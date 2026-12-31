import AppKit
import Darwin
import Foundation
import Localization
import Observation

/// 应用版本唯一真源：界面、Info.plist（构建脚本读此常量）、更新比较都以它为准。
/// 发新版时只改这里（或构建时 --version 覆盖），不要再从 git tag 推版本号。
enum AppVersionInfo {
    static let current = "1.0.7"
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
    /// 替换失败且自动恢复也失败：文案绝不宣称已恢复，
    /// detail 里带旧版备份路径供手动恢复。
    case replaceFailedBackupKept(detail: String)
    /// 目标位置已有不低于更新版本的另一份应用，取消替换。
    case installedVersionNotOlder(installed: String, update: String)
    /// 目标位置已有应用但版本读不到：降级守卫无法判断
    /// 目标是否其实更新，中止替换，绝不放行。
    case targetVersionUnreadable(path: String)
    /// 回滚时旧版备份已不存在：保留新版不删，报错，
    /// 文案绝不宣称已恢复旧版。
    case backupMissing(path: String)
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
        case .replaceFailedBackupKept(let detail):
            trf("替换应用失败：{0}。未能自动恢复当前应用。", detail)
        case .installedVersionNotOlder(let installed, let update):
            trf("目标位置已有版本 {0}，不低于更新版本 {1}，已取消更新，未替换任何应用。",
                installed, update)
        case .targetVersionUnreadable(let path):
            trf("目标位置已有应用但无法读取其版本（{0}），已取消更新，未替换任何应用。",
                path)
        case .backupMissing(let path):
            trf("旧版备份已不存在（{0}），未能恢复旧版；已保留新版应用未删除，请手动处理。",
                path)
        case .operationFailed(let detail):
            detail
        }
    }
}

/// 一次替换的结果：新版位置与保留的旧版备份（无旧版时为 nil）。
/// 备份在新版启动确认前不删，启动失败靠它回滚。
struct InstallReplacement: Sendable {
    let targetAppURL: URL
    let backupAppURL: URL?
}

/// 启动时静默查 GitHub 最新 Release；有新版时界面版本号旁出现红色向上箭头，
/// 点击下载资产、校验后替换当前运行副本（或 /Applications 副本）并重启。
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
    /// 新版已装好但因传输未自动重启：标记待重启并清掉
    /// 可用更新，不许对同一版本重复下载替换。
    private(set) var installedPendingRestartVersion: SemanticVersion?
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
    /// 顺带清理已确认启动的新版留下的旧版备份（见
    /// cleanupStaleBackups 的版本与年龄双守卫）。
    func checkForUpdates() {
        guard !hasChecked else { return }
        hasChecked = true
        let current = currentVersion
        Task.detached(priority: .utility) {
            Self.cleanupStaleBackups(currentVersion: current)
        }
        Task { [weak self] in
            guard let release = await Self.fetchLatestRelease(),
                  let latest = GitHubRelease.availableUpdate(
                    current: current, release: release) else { return }
            self?.setAvailableUpdate(release: release, version: latest)
        }
    }

    func setAvailableUpdate(release: GitHubRelease,
                            version: SemanticVersion) {
        availableRelease = release
        availableVersion = version
    }

    /// 新版已替换到位但没自动重启（传输中）：清可用更新、
    /// 记待重启版本。旧版备份保留，新版下次启动确认后
    /// 由 cleanupStaleBackups 清理。
    func markInstalledPendingRestart(version: SemanticVersion) {
        installedPendingRestartVersion = version
        availableRelease = nil
        availableVersion = nil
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

    /// 一键自动更新：下载 → 解压 → 校验（版本/Bundle ID/
    /// 架构）→ 备份替换 → 启动新版确认 → 删备份并退出旧版。
    /// 替换目标优先当前运行副本，目标已有不低于更新版本
    /// 的另一份应用时中止，绝不降级覆盖。新版启动确认
    /// 前保留旧版备份，启动失败回滚旧版且旧进程不退出。
    func performUpdate() {
        guard phase == .idle, let release = availableRelease,
              let asset = release.installableAsset,
              let targetVersion = release.version else { return }
        // 与传输互斥：传输中不开始更新（下载完还要重启，会掐断传输）
        guard !isTransferBusy() else {
            updateError = tr("正在传输中，等传输结束后再更新。")
            return
        }
        // 下载前先查替换目标版本：目标已有更新的另一份
        // 应用、或目标存在但版本读不到（降级守卫无法判断），
        // 都不下载、不替换（install 内还会复查防竞态）。
        let targetAppURL = Self.resolveInstallTarget()
        do {
            try Self.checkTargetVersion(targetAppURL: targetAppURL,
                                        expectedVersion: targetVersion)
        } catch {
            updateError = error.localizedDescription
            return
        }
        updateError = nil
        phase = .downloading
        Task { [weak self] in
            do {
                let packageURL = try await Self.download(asset: asset)
                self?.phase = .installing
                let replacement = try await Task.detached(
                    priority: .userInitiated) {
                    try Self.install(packageURL: packageURL,
                                     expectedVersion: targetVersion,
                                     targetAppURL: targetAppURL)
                }.value
                guard let self else { return }
                // 重启前再查 busy：下载/安装期间可能新起了文件传输，
                // 此时不自动重启（新版已装好，手动重启即可生效），
                // 并清掉可用更新防重复装同一版本；备份保留，
                // 新版手动启动确认后由启动清理删掉。
                if isTransferBusy() {
                    phase = .idle
                    markInstalledPendingRestart(version: targetVersion)
                    updateError = tr("新版已安装，正在传输中未自动重启；传输结束后请手动重启应用。")
                    return
                }
                // 先启动新版并确认它真活着，再删备份、退旧版；
                // 启动失败回滚旧版，旧进程继续运行并报错，
                // 绝不出现「应用消失且无新版」。
                let launched = await Self.launchAndConfirmNewApp(
                    at: replacement.targetAppURL)
                if launched {
                    if let backup = replacement.backupAppURL {
                        try? FileManager.default.removeItem(at: backup)
                    }
                    availableRelease = nil
                    availableVersion = nil
                    NSApplication.shared.terminate(nil)
                } else {
                    phase = .idle
                    do {
                        try Self.rollbackReplacement(replacement)
                        updateError = tr("新版无法启动，已恢复旧版。更新已取消，当前应用可继续使用。")
                    } catch {
                        updateError = trf("更新失败：{0}",
                                          error.localizedDescription)
                    }
                }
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

    /// 同步安装（在后台线程跑）：解压、找 .app、校验版本、
    /// Bundle ID 与架构，全部通过后才动替换目标，且先
    /// 备份旧版、失败回滚。返回替换结果，备份由调用方
    /// 在新版启动确认后删除。
    @discardableResult
    nonisolated static func install(
        packageURL: URL,
        expectedVersion: SemanticVersion,
        targetAppURL: URL = AppUpdateState.resolveInstallTarget()
    ) throws -> InstallReplacement {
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
        return try replaceInstalledApp(with: extractedApp,
                                       targetAppURL: targetAppURL,
                                       expectedVersion: expectedVersion)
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

    /// 卸载 DMG 挂载点：detach 失败不留挂载，diskutil 强卸
    /// 兜底后仍要再 detach 一次——卷卸载与磁盘映像分离是
    /// 两回事，只 unmount 成功就返回会遗留 attached 的
    /// 映像设备。否则后续删临时目录也会撞上仍挂着的只读卷。
    nonisolated static func detachMountPoint(
        _ mountPoint: URL,
        run: (String, [String]) throws -> Void = { executable, arguments in
            _ = try AppUpdateState.runProcess(executable, arguments, timeout: 20)
        }
    ) {
        if (try? run("/usr/bin/hdiutil",
                     ["detach", mountPoint.path, "-force"])) != nil {
            return
        }
        _ = try? run("/usr/sbin/diskutil",
                     ["unmount", "force", mountPoint.path])
        _ = try? run("/usr/bin/hdiutil",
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

    /// 校验更新包：可执行文件在、Info.plist 版本与 Release
    /// tag 一致、可执行文件架构与本机兼容（arm64-only 包
    /// 换到 Intel 机上根本启动不了，有执行权限也不行）。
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
        // 架构校验：Mach-O 头能解析就必须与本机兼容；
        // 头损坏（空集合）同样拒绝。非 Mach-O（如脚本）
        // 不在此拦，靠启动确认+回滚兜底。
        if let header = try? FileHandle(forReadingFrom: executable)
            .read(upToCount: 8192),
           let architectures = executableArchitectures(header: header),
           !isArchitectureCompatible(
               architectures,
               machineIsAppleSilicon: machineIsAppleSilicon()) {
            throw AppUpdateError.packageValidationFailed
        }
    }

    /// 本机是否 Apple Silicon。Rosetta 下进程是 x86_64，
    /// 但机器能原生跑 arm64，必须按机器判不能按进程判。
    nonisolated static func machineIsAppleSilicon() -> Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 {
            return value != 0
        }
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    /// 架构兼容：Apple Silicon 可跑 arm64 与 x86_64
    /// （Rosetta），Intel 只能跑 x86_64。
    nonisolated static func isArchitectureCompatible(
        _ architectures: Set<String>,
        machineIsAppleSilicon: Bool
    ) -> Bool {
        if machineIsAppleSilicon {
            return architectures.contains("arm64")
                || architectures.contains("x86_64")
        }
        return architectures.contains("x86_64")
    }

    /// 解析 Mach-O（fat/thin）头里的架构集合。非 Mach-O
    /// 返回 nil；是 Mach-O 但头损坏/截断返回空集合。
    nonisolated static func executableArchitectures(
        header data: Data
    ) -> Set<String>? {
        func u32BE(_ offset: Int) -> UInt32? {
            guard offset + 4 <= data.count else { return nil }
            return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> UInt32 in
                let b0: UInt32 = UInt32(bytes[offset]) << 24
                let b1: UInt32 = UInt32(bytes[offset + 1]) << 16
                let b2: UInt32 = UInt32(bytes[offset + 2]) << 8
                let b3: UInt32 = UInt32(bytes[offset + 3])
                return b0 | b1 | b2 | b3
            }
        }
        func u32LE(_ offset: Int) -> UInt32? {
            guard offset + 4 <= data.count else { return nil }
            return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> UInt32 in
                let b0: UInt32 = UInt32(bytes[offset])
                let b1: UInt32 = UInt32(bytes[offset + 1]) << 8
                let b2: UInt32 = UInt32(bytes[offset + 2]) << 16
                let b3: UInt32 = UInt32(bytes[offset + 3]) << 24
                return b0 | b1 | b2 | b3
            }
        }
        func name(forCPUType cpuType: UInt32) -> String {
            switch cpuType {
            case 0x0100_0007: "x86_64"
            case 0x0100_000C: "arm64"
            case 0x0200_000C: "arm64_32"
            case 7: "i386"
            case 12: "arm"
            default: "cpu-\(cpuType)"
            }
        }
        guard let magic = u32BE(0) else { return nil }
        switch magic {
        case 0xCAFE_BABE, 0xCAFE_BABF:
            // Fat：头与每条 arch 记录都是大端；fat64 记录 32 字节，
            // fat 记录 20 字节，cputype 都在记录开头。
            let entrySize = magic == 0xCAFE_BABF ? 32 : 20
            guard let count = u32BE(4), count > 0, count <= 32 else {
                return []
            }
            var architectures: Set<String> = []
            for index in 0..<Int(count) {
                guard let cpuType = u32BE(8 + index * entrySize) else {
                    return []
                }
                architectures.insert(name(forCPUType: cpuType))
            }
            return architectures
        case 0xFEED_FACE, 0xFEED_FACF:
            // Thin 大端存储（CIGAM）：cputype 大端读。
            guard let cpuType = u32BE(4) else { return [] }
            return [name(forCPUType: cpuType)]
        case 0xCEFA_EDFE, 0xCFFA_EDFE:
            // Thin 小端存储（MAGIC，x86_64/arm64 本机格式）。
            guard let cpuType = u32LE(4) else { return [] }
            return [name(forCPUType: cpuType)]
        default:
            return nil
        }
    }

    /// 替换目标选择（保守）：优先更新当前运行的这一份，
    /// 从下载目录启动就更新下载目录那份，绝不动
    /// /Applications 里另一份（可能更新的）应用。运行
    /// 副本不在可写位置（只读挂载的 DMG、App
    /// Translocation、废纸篓、父目录只读）或不是 .app
    /// 时才落到 /Applications/SWizardNeo.app。
    /// /Volumes/ 不再一刀切：可写外置卷上的安装副本
    /// 更新自身，只有只读挂载（DMG）才落到 /Applications。
    nonisolated static func resolveInstallTarget() -> URL {
        let running = Bundle.main.bundleURL
        let parent = running.deletingLastPathComponent()
        let parentWritable = FileManager.default.isWritableFile(
            atPath: parent.path)
        return resolveInstallTarget(
            runningBundleURL: running,
            parentWritable: parentWritable,
            volumeIsReadOnly: volumeIsReadOnly(at: running)
                ?? volumeIsReadOnly(at: parent))
    }

    /// 所在卷是否只读（DMG 挂载为 true，可写外置卷为
    /// false），查不到返回 nil。
    nonisolated static func volumeIsReadOnly(at url: URL) -> Bool? {
        (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?
            .volumeIsReadOnly
    }

    nonisolated static func resolveInstallTarget(
        runningBundleURL: URL,
        parentWritable: Bool,
        volumeIsReadOnly: Bool? = nil
    ) -> URL {
        let running = runningBundleURL.standardizedFileURL
        let path = running.path
        // 卷只读属性查不到（nil）时以父目录可写为准：
        // 只读挂载的父目录不可写，不会误更新 DMG 副本。
        guard running.pathExtension.lowercased() == "app",
              parentWritable,
              volumeIsReadOnly != true,
              !path.contains("/AppTranslocation/"),
              !path.contains("/.Trash/"),
              !path.contains("/.Trashes/") else {
            return AppVersionInfo.installedAppURL
        }
        return running
    }

    /// 读某个 .app 的版本号（Info.plist 短版本），读不到 nil。
    nonisolated static func appVersion(at appURL: URL) -> SemanticVersion? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(
                from: data, format: nil) as? [String: Any],
              let shortVersion = plist["CFBundleShortVersionString"]
                as? String else {
            return nil
        }
        return SemanticVersion(shortVersion)
    }

    /// 降级守卫：目标不存在放行；目标存在则版本必须
    /// 可读，版本读不到（Info.plist 缺失/损坏/版本串
    /// 非法）无条件中止——无法排除目标其实是更新的
    /// 另一份应用，绝不放行降级覆盖，也不依赖调用方
    /// 是否传了 expectedVersion。传了 expectedVersion
    /// 时还须目标版本低于它。
    nonisolated static func checkTargetVersion(
        targetAppURL: URL,
        expectedVersion: SemanticVersion?
    ) throws {
        guard FileManager.default.fileExists(atPath: targetAppURL.path)
        else { return }
        guard let installed = appVersion(at: targetAppURL) else {
            throw AppUpdateError.targetVersionUnreadable(
                path: targetAppURL.path)
        }
        if let expectedVersion, installed >= expectedVersion {
            throw AppUpdateError.installedVersionNotOlder(
                installed: installed.displayString,
                update: expectedVersion.displayString)
        }
    }

    /// 原子交换两个同目录条目（renameatx_np + RENAME_SWAP）：
    /// 任一时刻两个路径都存在，进程被杀/断电也不会出现
    /// 目标路径空缺。文件系统不支持交换（外置 exFAT 等
    /// 无 VOL_CAP_INT_RENAME_SWAP）时返回 false 且两边
    /// 原样不动，调用方改走 replaceItemAt 兜底；其它
    /// 错误同样两边不动（系统调用失败不做一半）。
    nonisolated static func atomicSwapItems(
        _ first: URL, _ second: URL
    ) -> Bool {
        renameatx_np(AT_FDCWD, first.path, AT_FDCWD, second.path,
                     UInt32(RENAME_SWAP)) == 0
    }

    /// 备份替换：新版先 ditto 到目标同目录的暂存目录
    /// （同卷、完整拷贝），再与旧版原子交换——交换前
    /// 目标是旧版、交换后目标是新版、旧版落在暂存路径，
    /// 随后改名为备份。两次 moveItem 之间被杀导致应用
    /// 消失的窗口不存在；交换后、改名前被杀也只是旧版
    /// 以暂存名残留（目标已有新版，残留由
    /// cleanupStaleBackups 按版本+年龄双守卫清理），
    /// 因此不再需要启动恢复扫描去「复活」备份——扫描
    /// 反而可能把陈年备份误恢复成降级。文件系统不支持
    /// 原子交换时改走 replaceItemAt（同卷、带备份名、
    /// 不删备份，Apple 保证不丢数据）。成功后备份不删，
    /// 返回给调用方在新版启动确认后删除（启动失败回滚
    /// 靠它）。目标已有不低于更新版本的另一份应用、或
    /// 目标存在但版本读不到时直接中止。
    @discardableResult
    nonisolated static func replaceInstalledApp(
        with newAppURL: URL,
        targetAppURL: URL = AppUpdateState.resolveInstallTarget(),
        expectedVersion: SemanticVersion? = nil
    ) throws -> InstallReplacement {
        let fm = FileManager.default
        let target = targetAppURL
        try checkTargetVersion(targetAppURL: target,
                               expectedVersion: expectedVersion)
        let directory = target.deletingLastPathComponent()
        // 暂存/备份名都编码生成时间（t<epoch>）：两者都是
        // app 目录改名而来、mtime 保留旧值，只靠 mtime 算
        // 年龄会把刚生成的当成陈年残留提前清理。编码时间
        // 是清理年龄守卫的权威依据（见 cleanupStaleBackups）。
        let stamp = Int(Date().timeIntervalSince1970)
        let staging = directory.appendingPathComponent(
            ".\(target.lastPathComponent).update-t\(stamp)-\(UUID().uuidString)")
        let backup = directory.appendingPathComponent(
            ".\(target.lastPathComponent).backup-t\(stamp)-\(UUID().uuidString)")
        do {
            try runProcess("/usr/bin/ditto", [newAppURL.path, staging.path])
            // 去掉隔离属性，避免新版首次启动被 Gatekeeper 拦。
            _ = try? runProcess("/usr/bin/xattr",
                                ["-dr", "com.apple.quarantine", staging.path])
            guard fm.fileExists(atPath: target.path) else {
                // 本来就没有旧版：单次同目录改名即原子落位，
                // 失败则目标仍不存在、暂存由外层 catch 清掉。
                try fm.moveItem(at: staging, to: target)
                return InstallReplacement(targetAppURL: target,
                                          backupAppURL: nil)
            }
            if atomicSwapItems(staging, target) {
                // 已交换：目标是新版，旧版在暂存路径。改名
                // 成备份失败也不算替换失败——旧版就以暂存
                // 路径作备份返回，启动确认后照删、回滚照用，
                // 绝不在新版已落位后报错宣称已恢复旧版。
                var backupURL = staging
                do {
                    try fm.moveItem(at: staging, to: backup)
                    backupURL = backup
                } catch {
                    // 改名失败：旧版留在暂存路径作备份（见上）
                }
                // 显式刷新备份目录 mtime 到生成时刻
                // （best-effort，名字里的编码时间兜底）。
                try? fm.setAttributes([.modificationDate: Date()],
                                      ofItemAtPath: backupURL.path)
                return InstallReplacement(targetAppURL: target,
                                          backupAppURL: backupURL)
            }
            // 交换失败也可能是目标刚被外部删掉：此时没有
            // 旧版可备份，单次改名落位即可，不走替换。
            guard fm.fileExists(atPath: target.path) else {
                try fm.moveItem(at: staging, to: target)
                return InstallReplacement(targetAppURL: target,
                                          backupAppURL: nil)
            }
            // 文件系统不支持原子交换：replaceItemAt 同卷
            // 替换并保留备份。失败时按现场对账，不盲目
            // 宣称已恢复。
            do {
                _ = try fm.replaceItemAt(
                    target, withItemAt: staging,
                    backupItemName: backup.lastPathComponent,
                    options: [.usingNewMetadataOnly,
                              .withoutDeletingBackupItem])
            } catch {
                if fm.fileExists(atPath: target.path),
                   fm.fileExists(atPath: backup.path),
                   !fm.fileExists(atPath: staging.path) {
                    // 新版已落位、旧版已成备份，只是收尾
                    // 报错：按替换成功处理，启动确认把关。
                    try? fm.setAttributes(
                        [.modificationDate: Date()],
                        ofItemAtPath: backup.path)
                    return InstallReplacement(targetAppURL: target,
                                              backupAppURL: backup)
                }
                throw error
            }
            try? fm.setAttributes([.modificationDate: Date()],
                                  ofItemAtPath: backup.path)
            return InstallReplacement(targetAppURL: target,
                                      backupAppURL: backup)
        } catch {
            // 走到这里时交换/替换均未完成（完成路径已
            // return）：旧版仍在目标原位，或目标原本就
            // 不存在。只清暂存；万一目标缺失而备份在
            // （replaceItemAt 中途失败），先把备份挪回。
            try? fm.removeItem(at: staging)
            var detail = error.localizedDescription
            var restoreFailed = false
            if !fm.fileExists(atPath: target.path),
               fm.fileExists(atPath: backup.path) {
                do {
                    try fm.moveItem(at: backup, to: target)
                } catch {
                    restoreFailed = true
                    detail += trf("；旧版备份保留在 {0}，可手动恢复",
                                  backup.path)
                }
            }
            if restoreFailed {
                throw AppUpdateError.replaceFailedBackupKept(detail: detail)
            }
            if let updateError = error as? AppUpdateError {
                throw updateError
            }
            throw AppUpdateError.replaceFailed(detail: detail)
        }
    }

    /// 新版启动失败回滚：新版与旧版备份原子交换（目标
    /// 任一时刻都有应用在），交换后备份路径里是新版，
    /// 删掉即完成；交换后被杀也只是新版以备份名残留、
    /// 目标已是旧版。文件系统不支持交换时改走
    /// replaceItemAt（新版挪到 failed 名保留、旧版落位，
    /// 成功后删 failed）。回滚本身失败时目标仍是新版、
    /// 备份原样保留，错误文案不宣称已恢复，并给出
    /// 备份路径供手动恢复。
    nonisolated static func rollbackReplacement(
        _ replacement: InstallReplacement
    ) throws {
        let fm = FileManager.default
        let target = replacement.targetAppURL
        guard let backup = replacement.backupAppURL else {
            // 本来就没有旧版：删掉启动不了的新版即回滚完成。
            try? fm.removeItem(at: target)
            return
        }
        guard fm.fileExists(atPath: backup.path) else {
            // 有备份记录但备份已丢失：绝不删新版（删了就
            // 一份应用都不剩），保留目标并报错。
            throw AppUpdateError.backupMissing(path: backup.path)
        }
        guard fm.fileExists(atPath: target.path) else {
            // 目标已不在（外部删掉）：单次改名把旧版放回。
            do {
                try fm.moveItem(at: backup, to: target)
            } catch {
                let detail = error.localizedDescription
                    + trf("；旧版备份保留在 {0}，可手动恢复", backup.path)
                throw AppUpdateError.replaceFailedBackupKept(detail: detail)
            }
            return
        }
        if atomicSwapItems(backup, target) {
            // 目标已是旧版，备份路径里是启动不了的新版。
            try? fm.removeItem(at: backup)
            return
        }
        let failed = target.deletingLastPathComponent()
            .appendingPathComponent(
                ".\(target.lastPathComponent).failed-t\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString)")
        do {
            _ = try fm.replaceItemAt(
                target, withItemAt: backup,
                backupItemName: failed.lastPathComponent,
                options: [.usingNewMetadataOnly,
                          .withoutDeletingBackupItem])
        } catch {
            if fm.fileExists(atPath: target.path),
               fm.fileExists(atPath: failed.path),
               !fm.fileExists(atPath: backup.path),
               appVersion(at: target) != nil {
                // 旧版已落位、新版在 failed 名下，只是
                // 收尾报错：删 failed，按回滚成功处理。
                try? fm.removeItem(at: failed)
                return
            }
            // 回滚没完成：目标与备份按现场如实报。目标
            // 缺失而备份还在就先挪回；挪不回才报保留路径。
            var detail = error.localizedDescription
            if !fm.fileExists(atPath: target.path),
               fm.fileExists(atPath: backup.path) {
                do {
                    try fm.moveItem(at: backup, to: target)
                    return
                } catch {
                    // 挪不回：走下方保留路径报错
                }
                detail += trf("；旧版备份保留在 {0}，可手动恢复",
                              backup.path)
            } else if fm.fileExists(atPath: backup.path) {
                detail += trf("；旧版备份保留在 {0}，可手动恢复",
                              backup.path)
            }
            throw AppUpdateError.replaceFailedBackupKept(detail: detail)
        }
        try? fm.removeItem(at: failed)
    }

    /// 备份/暂存残留的生成时间：优先解析名字编码的
    /// t<epoch>（生成时写入，见 replaceInstalledApp）；
    /// 无编码的旧格式备份回落目录 mtime。这些目录都是
    /// app 目录改名而来、mtime 保留旧值，只靠 mtime 会
    /// 让刚生成的年龄虚高、被年龄守卫提前放行删除。
    nonisolated static func backupCreationDate(
        name: String,
        modified: Date?
    ) -> Date? {
        for kind in ["backup", "update", "failed"] {
            let prefix = ".SWizardNeo.app.\(kind)-t"
            guard name.hasPrefix(prefix) else { continue }
            let digits = name.dropFirst(prefix.count)
                .prefix { $0.isNumber }
            // epoch 至少 10 位，与旧格式 UUID 首段（8 位）
            // 不会混淆；位数不够按无编码处理。
            if digits.count >= 10, let epoch = Double(String(digits)) {
                return Date(timeIntervalSince1970: epoch)
            }
        }
        return modified
    }

    /// 清理旧版备份与更新残留：只删本应用的备份/
    /// 暂存/回滚残留（名前缀 .SWizardNeo.app.backup- /
    /// .update- / .failed-）、版本低于当前运行版本、
    /// 且生成超过 minimumAge 的。版本守卫保证新版真
    /// 启动过才删，也保护进行中的更新暂存（里面是比
    /// 当前运行版更新的新版，绝不误删）；年龄守卫防止
    /// 更新流程中刚启动的新实例把旧实例启动确认窗口
    /// 内的备份提前删掉。年龄按名字编码的生成时间算。
    /// 这只是残留清理，绝不把残留「恢复」到目标位置：
    /// 原子交换后目标任一时刻都有应用，无需复活扫描，
    /// 误复活反而可能把陈年旧版降级盖回去。
    nonisolated static func cleanupStaleBackups(
        currentVersion: SemanticVersion,
        directories: [URL]? = nil,
        now: Date = Date(),
        minimumAge: TimeInterval = 300
    ) {
        let fm = FileManager.default
        let searchDirectories = directories ?? [
            Bundle.main.bundleURL.deletingLastPathComponent(),
            AppVersionInfo.installedAppURL.deletingLastPathComponent(),
        ]
        var seen: Set<String> = []
        for directory in searchDirectories
        where seen.insert(directory.standardizedFileURL.path).inserted {
            guard let children = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey])
            else { continue }
            for child in children {
                let name = child.lastPathComponent
                let modified = (try? child.resourceValues(
                    forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
                guard [".SWizardNeo.app.backup-",
                       ".SWizardNeo.app.update-",
                       ".SWizardNeo.app.failed-"].contains(
                        where: { name.hasPrefix($0)
                            && name.count > $0.count }),
                      let backupVersion = appVersion(at: child),
                      backupVersion < currentVersion,
                      let created = backupCreationDate(
                          name: name, modified: modified),
                      now.timeIntervalSince(created) > minimumAge
                else { continue }
                try? fm.removeItem(at: child)
            }
        }
    }

    /// 启动新版并确认它真活着：以新实例方式打开目标应用，
    /// 打开失败、返回的是旧进程自己、或进程在确认窗口内
    /// 退出，都算启动失败（调用方回滚且不退出旧版）。
    /// 不再用 /bin/sh 延迟重启辅助进程——它启动失败时
    /// 旧版照样退出、应用直接消失。
    @MainActor
    static func launchAndConfirmNewApp(at appURL: URL) async -> Bool {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = true
        let running: NSRunningApplication
        do {
            running = try await NSWorkspace.shared.openApplication(
                at: appURL, configuration: configuration)
        } catch {
            return false
        }
        guard running.processIdentifier
                != ProcessInfo.processInfo.processIdentifier else {
            return false
        }
        // 确认窗口：活满约 2 秒才算启动成功，中途退出即失败。
        for _ in 0..<20 {
            if running.isTerminated { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return !running.isTerminated
    }

    @discardableResult
    nonisolated static func runProcess(_ executable: String,
                                       _ arguments: [String],
                                       timeout: TimeInterval = 120) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        try process.run()

        final class WatchdogState: @unchecked Sendable {
            private let lock = NSLock()
            private var timedOut = false
            private let process: Process
            init(_ process: Process) { self.process = process }
            func triggerTerminate() -> Int32? {
                lock.withLock {
                    guard process.isRunning else { return nil }
                    timedOut = true
                    let pid = process.processIdentifier
                    process.terminate()
                    return pid
                }
            }
            func killIfStillRunning(pid: Int32) {
                lock.withLock {
                    guard process.isRunning else { return }
                    kill(pid, SIGKILL)
                }
            }
            func didTimeOut() -> Bool { lock.withLock { timedOut } }
        }
        let watchdog = WatchdogState(process)
        let queue = DispatchQueue.global(qos: .utility)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            guard let pid = watchdog.triggerTerminate() else { return }
            queue.asyncAfter(deadline: .now() + 2) {
                watchdog.killIfStillRunning(pid: pid)
            }
        }
        timer.resume()
        defer { timer.cancel() }

        let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if watchdog.didTimeOut() {
            throw AppUpdateError.operationFailed(
                detail: trf("{0} 执行超时（超过 {1} 秒）", executable, Int(timeout)))
        }
        let output = String(data: data, encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw AppUpdateError.operationFailed(
                detail: output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output
    }
}
