import Foundation

/// 预编译特权助手（mtpd / mtp-install）的定位与校验。
///
/// 助手随 App 打包在 Contents/Helpers，libusb/libmtp 在
/// Contents/Frameworks（rpath @executable_path/../Frameworks），
/// 运行时不再现编译、不依赖 Homebrew 与 Xcode 命令行工具。
/// 提权以 root 启动前必须过两关：
/// 1. 路径校验：解析符号链接后必须位于 App 包内
///    （或开发用环境变量指定目录），防包外同名文件冒充；
/// 2. 签名校验：整包 codesign --verify --deep --strict 通过
///    才许提权（助手与 Frameworks 里的库一并验，库被换掉
///    也拦得住），包被篡改时拒绝以 root 运行。开发用
///    环境变量目录不在包内，退回只验助手本身。
public enum MTPHelperLocator {

    public struct HelperError: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    /// 定位并校验助手，返回可直接拼进提权 shell 命令的路径。
    public static func verifiedHelperPath(named name: String) throws -> String {
        let candidate = try locate(named: name)
        let resolved = candidate.resolvingSymlinksInPath()
        guard FileManager.default.isExecutableFile(atPath: resolved.path) else {
            throw HelperError(message: "特权助手不可执行：\(name)，请重新安装 SWizardNeo。")
        }
        guard isAllowedLocation(resolved) else {
            throw HelperError(message: "特权助手路径异常，已拒绝提权启动：\(resolved.path)")
        }
        stripQuarantineIfInBundle(resolved)
        try verifySignature(of: resolved)
        return resolved.path
    }

    private static func locate(named name: String) throws -> URL {
        var searchDirs: [URL] = []
        #if DEBUG
        if let override = ProcessInfo.processInfo
            .environment["SWIZARDNEO_HELPERS_DIR"], !override.isEmpty {
            searchDirs.append(URL(fileURLWithPath: override))
        }
        #endif
        searchDirs.append(Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers"))
        if let executable = Bundle.main.executableURL {
            searchDirs.append(executable
                .deletingLastPathComponent()
                .appendingPathComponent("../Helpers")
                .standardizedFileURL)
        }
        for dir in searchDirs {
            let candidate = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        throw HelperError(
            message: "找不到特权助手 \(name)，App 包不完整，请重新下载安装 SWizardNeo。")
    }

    private static func isAllowedLocation(_ url: URL) -> Bool {
        #if DEBUG
        if let override = ProcessInfo.processInfo
            .environment["SWIZARDNEO_HELPERS_DIR"], !override.isEmpty {
            let base = URL(fileURLWithPath: override)
                .resolvingSymlinksInPath().path
            if url.path.hasPrefix(base + "/") { return true }
        }
        #endif
        let bundle = Bundle.main.bundleURL
            .resolvingSymlinksInPath().path
        return url.path.hasPrefix(bundle + "/Contents/Helpers/")
    }

    /// 下载的 App 带隔离属性时，用户批准打开主程序后，
    /// 包内助手直接执行仍会被 Gatekeeper 杀掉（SIGKILL）。
    /// 主程序已获用户批准运行，清掉自家包内助手与库的
    /// 隔离属性不扩大信任范围；清不掉也不拦，后续签名
    /// 校验与启动失败会如实报错。
    private static func stripQuarantineIfInBundle(_ url: URL) {
        let bundle = Bundle.main.bundleURL
            .resolvingSymlinksInPath().path
        guard url.path.hasPrefix(bundle + "/Contents/Helpers/") else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        // 必须整包清：只清助手与库目录，Gatekeeper 仍按
        // 包上残留的隔离属性杀助手（实测 SIGKILL）。
        process.arguments = ["-dr", "com.apple.quarantine", bundle]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    private static func verifySignature(of url: URL) throws {
        // 包内助手：整包深验（助手+库+资源封印一并查）；
        // 开发用环境变量目录：只验助手本身。
        let bundle = Bundle.main.bundleURL
            .resolvingSymlinksInPath().path
        let inBundle = url.path.hasPrefix(bundle + "/Contents/Helpers/")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = inBundle
            ? ["--verify", "--deep", "--strict", bundle]
            : ["--verify", "--strict", url.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw HelperError(message: "无法校验特权助手签名，已拒绝提权启动。")
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw HelperError(
                message: "特权助手签名校验失败，App 可能已损坏，请重新下载安装 SWizardNeo。")
        }
    }

    /// shell 单引号引用：内部单引号用 '\'' 断开重连。
    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
