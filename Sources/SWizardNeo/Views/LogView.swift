import SwiftUI
import Localization
import Installer
import DBIProtocol

struct LogView: View {
    let entries: [LogEntry]
    @State private var minimumLevel: LogLevel = .debug

    private var filteredEntries: [LogEntry] {
        entries.filter { $0.level >= minimumLevel }
    }

    var body: some View {
        VStack(spacing: 0) {
            levelFilterBar
            Divider()
            logContent
        }
    }

    // MARK: - Filter Bar

    private var levelFilterBar: some View {
        Picker(tr("级别"), selection: $minimumLevel) {
            Text(tr("全部")).tag(LogLevel.debug)
            Text(tr("信息")).tag(LogLevel.info)
            Text(tr("警告")).tag(LogLevel.warning)
            Text(tr("错误")).tag(LogLevel.error)
        }
        .pickerStyle(.segmented)
        .controlSize(.large)
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: - Log Content

    private var logContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(filteredEntries) { entry in
                        logRow(entry)
                            .id(entry.id)
                    }
                }
                .padding(12)
            }
            // 监听末条 id 而非 count：日志达上限截断后 count 不变，
            // 新日志进来也要滚动到底。
            .onChange(of: entries.last?.id) {
                if let last = filteredEntries.last {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func logRow(_ entry: LogEntry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(entry.timestamp, format: .dateTime.hour().minute().second())
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(SWTheme.textTertiary)
            Image(systemName: symbolForLevel(entry.level))
                .font(.system(size: 13))
                .foregroundStyle(colorForLevel(entry.level))

            Text(entry.message)
                .font(.system(size: 13))
                .lineSpacing(1)
                .foregroundStyle(colorForLevel(entry.level))
                .textSelection(.enabled)
        }
    }

    private func symbolForLevel(_ level: LogLevel) -> String {
        switch level {
        case .debug: "circle.fill"
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.circle.fill"
        }
    }

    private func colorForLevel(_ level: LogLevel) -> Color {
        switch level {
        case .debug: SWTheme.textSecondary
        case .info: SWTheme.textPrimary
        case .warning: SWTheme.warning
        case .error: SWTheme.danger
        }
    }
}
