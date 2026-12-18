import Foundation
import Localization
import AppKit
import Installer
import DBIProtocol

struct DiagnosticsContext {
    let generatedAt: Date
    let appVersion: String
    let transportMode: String
    let installationState: String
}

struct DiagnosticsExportRequest {
    let appVersion: String
    let transportMode: String
    let installationState: String
}

protocol DiagnosticsReportFormatting {
    func makeReport(context: DiagnosticsContext, entries: [LogEntry]) -> String
}

protocol DiagnosticsExporting {
    @MainActor
    func export(report: String, suggestedFileName: String) throws -> URL?
}

protocol DiagnosticsExportRunning {
    @MainActor
    func export(request: DiagnosticsExportRequest, entries: [LogEntry]) throws -> URL?
}

struct PlainTextDiagnosticsFormatter: DiagnosticsReportFormatting {
    private let timestampFormatter: (Date) -> String

    init(timestampFormatter: @escaping (Date) -> String = PlainTextDiagnosticsFormatter.defaultTimestampString) {
        self.timestampFormatter = timestampFormatter
    }

    func makeReport(context: DiagnosticsContext, entries: [LogEntry]) -> String {
        var lines: [String] = []
        lines.append(tr("SWizardNeo 诊断报告"))
        lines.append(trf("生成时间：{0}", timestampFormatter(context.generatedAt)))
        lines.append(trf("应用版本：{0}", context.appVersion))
        lines.append(trf("传输模式：{0}", context.transportMode))
        lines.append(trf("安装状态：{0}", context.installationState))
        lines.append("")
        lines.append(tr("日志："))

        if entries.isEmpty {
            lines.append(tr("（无日志条目）"))
        } else {
            for entry in entries {
                let message = entry.message.replacingOccurrences(of: "\n", with: "\\n")
                lines.append("[\(timestampFormatter(entry.timestamp))] [\(label(for: entry.level))] \(message)")
            }
        }

        return lines.joined(separator: "\n")
    }

    private func label(for level: LogLevel) -> String {
        switch level {
        case .debug: tr("调试")
        case .info: tr("信息")
        case .warning: tr("警告")
        case .error: tr("错误")
        }
    }

    private static func defaultTimestampString(from date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }
}

struct SavePanelDiagnosticsExporter: DiagnosticsExporting {
    @MainActor
    func export(report: String, suggestedFileName: String) throws -> URL? {
        let panel = NSSavePanel()
        panel.title = tr("导出诊断日志")
        panel.nameFieldStringValue = suggestedFileName
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }

        try report.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

struct DiagnosticsExportUseCase: DiagnosticsExportRunning {
    private let formatter: any DiagnosticsReportFormatting
    private let exporter: any DiagnosticsExporting
    private let now: () -> Date
    private let fileNameTimestampFormatter: (Date) -> String

    init(
        formatter: any DiagnosticsReportFormatting,
        exporter: any DiagnosticsExporting,
        now: @escaping () -> Date = Date.init,
        fileNameTimestampFormatter: @escaping (Date) -> String = DiagnosticsExportUseCase.defaultFileNameTimestamp
    ) {
        self.formatter = formatter
        self.exporter = exporter
        self.now = now
        self.fileNameTimestampFormatter = fileNameTimestampFormatter
    }

    @MainActor
    func export(request: DiagnosticsExportRequest, entries: [LogEntry]) throws -> URL? {
        let generatedAt = now()
        let context = DiagnosticsContext(
            generatedAt: generatedAt,
            appVersion: request.appVersion,
            transportMode: request.transportMode,
            installationState: request.installationState
        )
        let report = formatter.makeReport(context: context, entries: entries)
        let fileName = "SWizardNeo-diagnostics-\(fileNameTimestampFormatter(generatedAt)).log"
        return try exporter.export(report: report, suggestedFileName: fileName)
    }

    static func defaultFileNameTimestamp(from date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.string(from: date)
    }
}
