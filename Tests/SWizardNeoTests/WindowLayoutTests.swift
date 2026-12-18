import XCTest
@testable import SWizardNeo

final class WindowLayoutTests: XCTestCase {
    /// 默认宽幅 1280x820（参考图 16:10），最小尺寸统一、切换不跳变。
    func testUnifiedMinimumFitsDefaultWindow() {
        XCTAssertEqual(WindowLayout.defaultWidth, 1280)
        XCTAssertEqual(WindowLayout.defaultHeight, 820)
        XCTAssertLessThanOrEqual(WindowLayout.minWidth, WindowLayout.defaultWidth)
        XCTAssertLessThanOrEqual(WindowLayout.minHeight, WindowLayout.defaultHeight)
        // 主区 + 日志栏最小宽（含分隔线余量）放得进默认窗口宽。
        XCTAssertLessThanOrEqual(
            WindowLayout.mainPanelMinWidth + WindowLayout.logPanelMinWidth + 10,
            WindowLayout.defaultWidth)
        // 三栏比例：侧边栏 256（分区名完整可见）、日志约 300。
        XCTAssertEqual(WindowLayout.fileSidebarWidth, 256)
        XCTAssertEqual(WindowLayout.logPanelIdealWidth, 300)
    }

    /// 文件管理两栏（侧边栏 + 列表）在主区最小宽内放得下。
    func testFileManagerColumnsFitMainPanel() {
        XCTAssertLessThanOrEqual(
            WindowLayout.fileSidebarWidth + 1 + WindowLayout.fileListMinWidth,
            WindowLayout.mainPanelMinWidth)
    }
}
