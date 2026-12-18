import SwiftUI
import AppKit
import Localization

@main
struct SWizardNeoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    init() {
        // SPM executables launch as background processes by default.
        // This makes the app a proper foreground GUI app with Dock icon.
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        // 语言：读偏好或跟随系统，同步到文案表。
        _ = LanguageStore.shared
    }

    var body: some Scene {
        WindowGroup {
            // 深色主题（参考图）：强制深色，浅色系统下也是这套炭灰配色，
            // 不做双主题，避免浅色下卡片/柔光失效。
            ContentView(appState: appState)
                .preferredColorScheme(.dark)
        }
        // contentMinSize：切换页面不按内容重排窗口尺寸，只守统一最小值，
        // 用户拉好的窗口大小在各模式间保持不变。
        .windowResizability(.contentMinSize)
        .defaultSize(width: WindowLayout.defaultWidth,
                     height: WindowLayout.defaultHeight)
    }
}

/// 主菜单多语言：SwiftUI 默认菜单（应用菜单、File/Edit/View/Window/Help）
/// 由 AppKit 生成且不随界面文案走，启动后递归把已知英文标题译成当前语言。
/// 「服务」子菜单的条目由系统动态提供，改不了，只汉化「服务」标题本身。
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        localizeMainMenu()
        // SwiftUI 可能在启动后重建菜单，稍后再补一次。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.localizeMainMenu()
        }
        NotificationCenter.default.addObserver(
            forName: .swizardLanguageChanged, object: nil, queue: .main
        ) { [weak self] _ in
            self?.localizeMainMenu()
        }
    }

    private func localizeMainMenu() {
        guard let mainMenu = NSApp.mainMenu else { return }
        localize(menu: mainMenu)
    }

    private func localize(menu: NSMenu) {
        for item in menu.items {
            item.title = Self.localizedTitle(for: item)
            if let submenu = item.submenu {
                submenu.title = item.title
                localize(menu: submenu)
            }
        }
    }

    /// 英文原标题 -> 简体 key -> 当前语言。已翻译过的标题靠
    /// originalTitles 记录原英文，切换语言时重新翻译不串。
    // 只在主线程菜单本地化时访问（启动/语言切换通知均在主队列）。
    private nonisolated(unsafe) static var originalTitles: [ObjectIdentifier: String] = [:]

    static func localizedTitle(for item: NSMenuItem) -> String {
        let id = ObjectIdentifier(item)
        let original = originalTitles[id] ?? item.title
        originalTitles[id] = original
        return localizedTitle(originalEnglish: original)
    }

    static func localizedTitle(originalEnglish title: String) -> String {
        if let zh = exactTitles[title] { return tr(zh) }
        for (prefix, zhTemplate) in appNamePrefixes where title.hasPrefix(prefix) {
            return trf(zhTemplate, String(title.dropFirst(prefix.count)))
        }
        return title
    }

    private static let exactTitles: [String: String] = [
        // 顶层菜单
        "File": "文件",
        "Edit": "编辑",
        "View": "查看",
        "Window": "窗口",
        "Help": "帮助",
        // 应用菜单
        "Services": "服务",
        "Hide Others": "隐藏其他",
        "Show All": "全部显示",
        "Settings…": "设置…",
        "Preferences…": "设置…",
        // 文件
        "New Window": "新建窗口",
        "Close": "关闭",
        "Close Window": "关闭窗口",
        // 编辑
        "Undo": "撤销",
        "Redo": "重做",
        "Cut": "剪切",
        "Copy": "拷贝",
        "Paste": "粘贴",
        "Delete": "删除",
        "Select All": "全选",
        "Find": "查找",
        "Find…": "查找…",
        "Spelling and Grammar": "拼写和语法",
        "Substitutions": "替换",
        "Transformations": "转换",
        "Speech": "语音",
        // 查看
        "Show Toolbar": "显示工具栏",
        "Hide Toolbar": "隐藏工具栏",
        "Customize Toolbar…": "自定工具栏…",
        "Show Sidebar": "显示边栏",
        "Hide Sidebar": "隐藏边栏",
        "Enter Full Screen": "进入全屏幕",
        "Exit Full Screen": "退出全屏幕",
        // 窗口
        "Minimize": "最小化",
        "Zoom": "缩放",
        "Fill": "填充",
        "Center": "居中",
        "Bring All to Front": "前置全部窗口",
        // 帮助
        "SWizardNeo Help": "SWizardNeo 帮助",
    ]

    private static let appNamePrefixes: [(String, String)] = [
        ("About ", "关于 {0}"),
        ("Hide ", "隐藏 {0}"),
        ("Quit ", "退出 {0}"),
    ]
}
