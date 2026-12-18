import XCTest
import SwiftUI
@testable import SWizardNeo

final class ThemeTests: XCTestCase {
    /// 深色令牌齐全且模式色互不相同（蓝/绿/橙/青区分四模式）。
    func testModeColorsDistinct() {
        XCTAssertNotEqual(SWTheme.modeGreen, SWTheme.accent)
        XCTAssertNotEqual(SWTheme.accent, SWTheme.modeOrange)
        XCTAssertNotEqual(SWTheme.modeCyan, SWTheme.accent)
        XCTAssertNotEqual(SWTheme.modeCyan, SWTheme.modeGreen)
        XCTAssertNotEqual(SWTheme.modeCyan, SWTheme.modeOrange)
        XCTAssertNotEqual(SWTheme.background, SWTheme.panel)
        XCTAssertNotEqual(SWTheme.panel, SWTheme.elevated)
    }

    func testCardRadiusPositive() {
        XCTAssertGreaterThan(SWTheme.cardRadius, 0)
        XCTAssertGreaterThan(SWTheme.controlRadius, 0)
    }
}
