import Foundation
import Observation

/// 支持的界面语言。简体中文为源语言，文案表以简体原文为 key。
public enum AppLanguage: String, CaseIterable, Sendable {
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en, ja, ko, fr, es, hi, ar, de, it, pt, nl, ru

    /// 语言选择菜单里显示的母语名（不随界面语言变化）。
    public var nativeName: String {
        switch self {
        case .zhHans: "简体中文"
        case .zhHant: "繁體中文"
        case .en: "English"
        case .ja: "日本語"
        case .ko: "한국어"
        case .fr: "Français"
        case .es: "Español"
        case .hi: "हिन्दी"
        case .ar: "العربية"
        case .de: "Deutsch"
        case .it: "Italiano"
        case .pt: "Português"
        case .nl: "Nederlands"
        case .ru: "Русский"
        }
    }

    public var isRightToLeft: Bool { self == .ar }

    /// 按系统偏好语言列表匹配，匹配不到回英文。
    public static func systemDefault(preferred: [String] = Locale.preferredLanguages) -> AppLanguage {
        for tag in preferred {
            // 按完整语言子标签匹配，绝不截前两个字符：
            // kok（Konkani）截断成 ko 会误判韩语；显式
            // 脚本标记 Hans/Hant 优先于地区标记，zh-Hans-HK
            // 是简体、zh-Hant-CN 是繁体。
            let subtags = tag.lowercased()
                .split(whereSeparator: { $0 == "-" || $0 == "_" })
                .map(String.init)
            guard let primary = subtags.first else { continue }
            if primary == "zh" {
                if subtags.contains("hans") { return .zhHans }
                if subtags.contains("hant")
                    || subtags.contains("tw")
                    || subtags.contains("hk")
                    || subtags.contains("mo") {
                    return .zhHant
                }
                return .zhHans
            }
            if let match = AppLanguage(rawValue: primary) { return match }
        }
        return .en
    }

    var table: [String: String] {
        switch self {
        case .zhHans: [:]
        case .zhHant: L10nTable.zhHant
        case .en: L10nTable.en
        case .ja: L10nTable.ja
        case .ko: L10nTable.ko
        case .fr: L10nTable.fr
        case .es: L10nTable.es
        case .hi: L10nTable.hi
        case .ar: L10nTable.ar
        case .de: L10nTable.de
        case .it: L10nTable.it
        case .pt: L10nTable.pt
        case .nl: L10nTable.nl
        case .ru: L10nTable.ru
        }
    }
}

/// 当前语言的唯一状态源。切换即时生效并存偏好；
/// nil 表示跟随系统。
@MainActor
@Observable
public final class LanguageStore {
    public static let shared = LanguageStore()
    private static let defaultsKey = "swizard.language"

    public var selection: AppLanguage? {
        didSet {
            if let selection {
                UserDefaults.standard.set(selection.rawValue, forKey: Self.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
            }
            L10n.setCurrent(current)
            NotificationCenter.default.post(name: .swizardLanguageChanged, object: nil)
        }
    }

    public var current: AppLanguage { selection ?? .systemDefault() }

    private init() {
        if let raw = UserDefaults.standard.string(forKey: Self.defaultsKey) {
            selection = AppLanguage(rawValue: raw)
        } else {
            selection = nil
        }
        L10n.setCurrent(current)
    }
}

public extension Notification.Name {
    static let swizardLanguageChanged = Notification.Name("swizard.languageChanged")
}

/// 非主线程也能读的当前语言快照（日志/错误在后台生成）。
/// LanguageStore 在主线程切换时同步更新。
public enum L10n {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var cached: AppLanguage = .zhHans

    public static var current: AppLanguage {
        lock.lock(); defer { lock.unlock() }
        return cached
    }

    public static func setCurrent(_ language: AppLanguage) {
        lock.lock(); cached = language; lock.unlock()
    }

    public static func translate(_ zh: String, language: AppLanguage) -> String {
        if language == .zhHans { return zh }
        return language.table[zh] ?? zh
    }

    /// 守护进程等外部返回的中文消息：先精确匹配，再按 {0} 模板匹配。
    public static func translateDynamic(_ message: String, language: AppLanguage) -> String {
        if language == .zhHans { return message }
        let table = language.table
        if let exact = table[message] { return exact }
        for (key, value) in table where key.contains("{") {
            if let args = matchTemplate(key, message) {
                // 单次扫描替换（与 trf 同一实现）：参数本身
                // 含 {1} 等字样（文件名/路径常见）不会被
                // 后续轮次的顺序替换二次污染。
                return substitute(template: value, args: args)
            }
        }
        return message
    }

    /// 单次扫描占位符替换：只扫模板一遍，参数原样拼入
    /// 不再回扫。占位符下标越界或非数字时保留原样
    /// （只吐出 "{" 继续扫，与旧 trf 行为一致）。
    static func substitute(template: String, args: [String]) -> String {
        var result = ""
        var rest = Substring(template)
        while let open = rest.firstIndex(of: "{") {
            result += rest[..<open]
            let afterOpen = rest.index(after: open)
            guard let close = rest[afterOpen...].firstIndex(of: "}"),
                  let index = Int(rest[afterOpen..<close]),
                  args.indices.contains(index) else {
                result += "{"
                rest = rest[afterOpen...]
                continue
            }
            result += args[index]
            rest = rest[rest.index(after: close)...]
        }
        result += rest
        return result
    }

    private static let regexCacheLock = NSLock()
    private nonisolated(unsafe) static var regexCache: [String: (regex: NSRegularExpression, count: Int)?] = [:]

    private static func cachedTemplateRegex(_ template: String) -> (regex: NSRegularExpression, count: Int)? {
        regexCacheLock.lock()
        if let hit = regexCache[template] {
            regexCacheLock.unlock()
            return hit
        }
        regexCacheLock.unlock()

        // 把模板按 {n} 切开，编译为严格锚定正则（\A...\z），支持相邻占位符 {0}{1} 与重复分隔符。
        var pattern = "\\A"
        var rest = Substring(template)
        var placeholderCount = 0
        while let open = rest.firstIndex(of: "{"),
              let close = rest[open...].firstIndex(of: "}") {
            pattern += NSRegularExpression.escapedPattern(for: String(rest[..<open]))
            pattern += "(.*?)"
            placeholderCount += 1
            rest = rest[rest.index(after: close)...]
        }
        let compiled: (regex: NSRegularExpression, count: Int)?
        if placeholderCount == 0 {
            compiled = nil
        } else {
            pattern += NSRegularExpression.escapedPattern(for: String(rest)) + "\\z"
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) {
                compiled = (regex, placeholderCount)
            } else {
                compiled = nil
            }
        }
        regexCacheLock.lock()
        regexCache[template] = compiled
        regexCacheLock.unlock()
        return compiled
    }

    static func matchTemplate(_ template: String, _ message: String) -> [String]? {
        guard let (regex, placeholderCount) = cachedTemplateRegex(template) else {
            return nil
        }
        let nsRange = NSRange(message.startIndex..., in: message)
        guard let match = regex.firstMatch(in: message, range: nsRange),
              match.numberOfRanges == placeholderCount + 1 else {
            return nil
        }
        var args: [String] = []
        args.reserveCapacity(placeholderCount)
        for i in 1...placeholderCount {
            guard let r = Range(match.range(at: i), in: message) else { return nil }
            args.append(String(message[r]))
        }
        return args
    }
}

/// 界面文案：参数是简体中文原文。
public func tr(_ zh: String) -> String {
    L10n.translate(zh, language: L10n.current)
}

/// 带占位符的文案：原文里 {0} {1} 依次替换为参数。
public func trf(_ zh: String, _ args: Any...) -> String {
    // 单次扫描替换：参数本身含 {1} 等字样不会被二次替换污染。
    L10n.substitute(template: tr(zh),
                    args: args.map { String(describing: $0) })
}

/// DBI 安装前提示：相册模式内存不足，须完整高内存模式（Title Mode）启动。
public var dbiTitleModeSetupHint: String {
    tr("重要：DBI 必须用完整高内存模式（Title Mode）启动：按住 R 不放，随便选一个已安装程序按 A 启动（R 一直按住），进入相册页面后选择 DBI；不要直接从相册启动 DBI。")
}

/// DBI 安装失败提示：先排除未用完整高内存模式（Title Mode）启动这一真因。
public var dbiTitleModeFailureHint: String {
    tr("安装失败先按完整高内存模式（Title Mode）流程重试：① 退出 DBI；② 按住 R 不放，随便选一个已安装程序按 A 启动（R 一直按住）；③ 进入相册页面后选择 DBI；④ 重新选择 MTP / DBIbackend / FTP 后再装。不要直接从相册启动 DBI。")
}

/// 顶部小框大标题。
public var dbiTitleModeTitle: String {
    tr("建议使用完整高内存模式（Title Mode）开启 DBI 传输安装游戏")
}

/// 顶部小框小字教程。
public var dbiTitleModeTutorialBody: String {
    tr("① 返回 Switch 主页面，按住 R 键不松手 → ② 保持按住 R，点击任意已安装游戏并按 A 启动 → ③ 进入 Homebrew Menu 页面后打开 DBI → ④ 再选 MTP / DBIbackend / FTP。不要直接双击相册启动 DBI：相册模式内存不足，可能会导致安装报错。")
}

/// 顶部教程全文（无障碍朗读）。
public var dbiTitleModeTutorial: String {
    tr("建议使用完整高内存模式（Title Mode）开启 DBI 传输安装游戏：① 返回 Switch 主页面，按住 R 键不松手 → ② 保持按住 R，点击任意已安装游戏并按 A 启动 → ③ 进入 Homebrew Menu 页面后打开 DBI → ④ 再选 MTP / DBIbackend / FTP。不要直接双击相册启动 DBI：相册模式内存不足，可能会导致安装报错。")
}

/// 关闭顶部提示弹窗里的再次提醒。
public var dbiTitleModeCloseWarning: String {
    tr("如直接双击相册启动 DBI，可能会导致安装报错。建议使用完整高内存模式（Title Mode）开启 DBI 传输安装游戏。")
}

/// 本次关闭顶部提示：下次打开还会显示。
public var dbiTitleModeCloseOnce: String {
    tr("本次关闭（下次打开还会显示）")
}

/// 永久关闭顶部提示：以后不再显示。
public var dbiTitleModeCloseForever: String {
    tr("永久关闭（以后不再显示）")
}

/// 外部（守护进程）返回的中文消息翻译。
public func trDynamic(_ message: String) -> String {
    L10n.translateDynamic(message, language: L10n.current)
}
