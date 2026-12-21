import XCTest
import DBIProtocol
import Installer
import Localization
@testable import SWizardNeo

final class PlainTextDiagnosticsFormatterTests: XCTestCase {

    // 报告文案（含日志级别标签）走本地化，断言按简体中文原文写，
    // 先钉住语言，免得受系统语言或其他用例改语言的影响。
    override func setUp() { super.setUp(); L10n.setCurrent(.zhHans) }

    func testReportIncludesMetadataAndLogs() {
        let formatter = PlainTextDiagnosticsFormatter(timestampFormatter: { _ in "TIME" })
        let context = DiagnosticsContext(
            generatedAt: Date(timeIntervalSince1970: 1000),
            appVersion: "1.2.3",
            transportMode: "MTP",
            installationState: "idle"
        )
        let entries = [
            LogEntry(message: "Started", level: .info),
            LogEntry(message: "Oops", level: .error)
        ]

        let report = formatter.makeReport(context: context, entries: entries)

        XCTAssertTrue(report.contains("SWizardNeo 诊断报告"))
        XCTAssertTrue(report.contains("生成时间：TIME"))
        XCTAssertTrue(report.contains("应用版本：1.2.3"))
        XCTAssertTrue(report.contains("传输模式：MTP"))
        XCTAssertTrue(report.contains("安装状态：idle"))
        XCTAssertTrue(report.contains("[TIME] [信息] Started"))
        XCTAssertTrue(report.contains("[TIME] [错误] Oops"))
    }

    func testReportMarksEmptyLogList() {
        let formatter = PlainTextDiagnosticsFormatter(timestampFormatter: { _ in "TIME" })
        let context = DiagnosticsContext(
            generatedAt: Date(),
            appVersion: "dev",
            transportMode: "Network",
            installationState: "connecting"
        )

        let report = formatter.makeReport(context: context, entries: [])

        XCTAssertTrue(report.contains("日志："))
        XCTAssertTrue(report.contains("（无日志条目）"))
    }

    func testReportEscapesMultilineMessages() {
        let formatter = PlainTextDiagnosticsFormatter(timestampFormatter: { _ in "TIME" })
        let context = DiagnosticsContext(
            generatedAt: Date(),
            appVersion: "dev",
            transportMode: "Network",
            installationState: "error(bad)"
        )
        let entries = [LogEntry(message: "line1\nline2", level: .warning)]

        let report = formatter.makeReport(context: context, entries: entries)

        XCTAssertTrue(report.contains("[TIME] [警告] line1\\nline2"))
    }
}
