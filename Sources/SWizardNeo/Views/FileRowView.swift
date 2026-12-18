import SwiftUI
import Localization
import Installer

struct FileRowView: View {
    let file: TransferProgress.FileProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "gamecontroller.fill")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 14))

                Text(file.name)
                    .font(.system(size: 15, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                Text(statusText)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }

            if file.fraction > 0 && !file.isComplete {
                ProgressView(value: file.fraction)
                    .tint(SWTheme.accent)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(SWTheme.panel,
                    in: RoundedRectangle(cornerRadius: SWTheme.controlRadius))
        .overlay(
            RoundedRectangle(cornerRadius: SWTheme.controlRadius)
                .strokeBorder(SWTheme.border, lineWidth: 1)
        )
    }

    private var statusText: String {
        if file.isComplete {
            return tr("完成")
        } else if file.transferredBytes > 0 {
            return "\(Int(file.fraction * 100))% · \(formatBytes(file.transferredBytes))"
        } else {
            return formatBytes(file.totalBytes)
        }
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }
}
