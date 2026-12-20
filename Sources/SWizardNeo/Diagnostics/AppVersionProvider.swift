import Foundation

protocol AppVersionProviding {
    var displayVersion: String { get }
}

/// 版本号只认 Info.plist（构建脚本写入，与 AppVersionInfo.current 同源）；
/// 无 bundle 信息时（如 swift run）回退到代码内唯一真源 1.0.1，
/// 不再从 git tag 推版本号，避免界面冒出与发布不一致的版本。
struct BundleAppVersionProvider: AppVersionProviding {
    private let infoDictionaryProvider: () -> [String: Any]?

    init(infoDictionaryProvider: @escaping () -> [String: Any]? = { Bundle.main.infoDictionary }) {
        self.infoDictionaryProvider = infoDictionaryProvider
    }

    var displayVersion: String {
        let info = infoDictionaryProvider()
        let shortVersion = sanitized(info?["CFBundleShortVersionString"] as? String)
        let buildVersion = sanitized(info?["CFBundleVersion"] as? String)

        switch (shortVersion, buildVersion) {
        case let (.some(short), .some(build)) where short == build:
            return short
        case let (.some(short), .some(build)):
            return "\(short) (\(build))"
        case let (.some(short), _):
            return short
        case let (_, .some(build)):
            return build
        default:
            return AppVersionInfo.current
        }
    }

    private func sanitized(_ rawValue: String?) -> String? {
        guard let rawValue else { return nil }
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

struct DefaultAppVersionProvider: AppVersionProviding {
    private let bundleProvider: any AppVersionProviding

    init(bundleProvider: any AppVersionProviding = BundleAppVersionProvider()) {
        self.bundleProvider = bundleProvider
    }

    var displayVersion: String {
        bundleProvider.displayVersion
    }
}
