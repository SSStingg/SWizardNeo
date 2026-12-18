import XCTest
@testable import SWizardNeo

final class MenuLocalizationTests: XCTestCase {
    func testTopLevelMenus() {
        XCTAssertEqual(AppDelegate.chineseTitle(for: "File"), "文件")
        XCTAssertEqual(AppDelegate.chineseTitle(for: "Edit"), "编辑")
        XCTAssertEqual(AppDelegate.chineseTitle(for: "View"), "查看")
        XCTAssertEqual(AppDelegate.chineseTitle(for: "Window"), "窗口")
        XCTAssertEqual(AppDelegate.chineseTitle(for: "Help"), "帮助")
    }

    func testAppMenuWithAppName() {
        XCTAssertEqual(AppDelegate.chineseTitle(for: "About SWizardNeo"), "关于 SWizardNeo")
        XCTAssertEqual(AppDelegate.chineseTitle(for: "Hide SWizardNeo"), "隐藏 SWizardNeo")
        XCTAssertEqual(AppDelegate.chineseTitle(for: "Quit SWizardNeo"), "退出 SWizardNeo")
        XCTAssertEqual(AppDelegate.chineseTitle(for: "Services"), "服务")
        XCTAssertEqual(AppDelegate.chineseTitle(for: "Hide Others"), "隐藏其他")
        XCTAssertEqual(AppDelegate.chineseTitle(for: "Show All"), "全部显示")
    }

    func testUnknownTitleUnchanged() {
        XCTAssertEqual(AppDelegate.chineseTitle(for: "SWizardNeo"), "SWizardNeo")
        XCTAssertEqual(AppDelegate.chineseTitle(for: "自定义条目"), "自定义条目")
    }
}
