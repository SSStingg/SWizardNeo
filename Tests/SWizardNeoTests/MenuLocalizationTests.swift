import XCTest
@testable import SWizardNeo

final class MenuLocalizationTests: XCTestCase {
    func testTopLevelMenus() {
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "File"), "文件")
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "Edit"), "编辑")
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "View"), "查看")
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "Window"), "窗口")
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "Help"), "帮助")
    }

    func testAppMenuWithAppName() {
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "About SWizardNeo"), "关于 SWizardNeo")
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "Hide SWizardNeo"), "隐藏 SWizardNeo")
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "Quit SWizardNeo"), "退出 SWizardNeo")
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "Services"), "服务")
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "Hide Others"), "隐藏其他")
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "Show All"), "全部显示")
    }

    func testUnknownTitleUnchanged() {
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "SWizardNeo"), "SWizardNeo")
        XCTAssertEqual(AppDelegate.localizedTitle(originalEnglish: "自定义条目"), "自定义条目")
    }
}
