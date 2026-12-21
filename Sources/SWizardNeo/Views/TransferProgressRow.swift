import SwiftUI
import Localization
import Installer

/// Full-width progress readout shown above the install controls while bytes are moving.
/// 三个模式共用：进度、平均速度（实时）、已用时、剩余时间。
struct TransferProgressRow: View {
    let progress: TransferProgress

    var body: some View {
        // 每秒重绘：平均速度与已用时实时走，不等进度回调
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let stats = progress.overallStats
            HStack(spacing: 14) {
                ProgressView(value: progress.overallFraction)
                    .tint(SWTheme.accent)
                    .scaleEffect(y: 2.0)

                Text("\(Int(progress.overallFraction * 100))%")
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))

                if progress.liveAverageBytesPerSecond > 0 {
                    Text(averageSpeedText)
                        .font(.system(size: 26, weight: .bold).monospacedDigit())
                        .foregroundStyle(SWTheme.textPrimary)
                        .fixedSize()
                }

                // 已传完等收尾：瞬时速度是旧值，隐藏；
                // 大字是冻结的全程平均速度、用时也冻结。
                if !progress.isFinished, stats.bytesPerSecond > 0 {
                    Text(trf("瞬时 {0}", speedText(stats.bytesPerSecond)))
                        .font(.system(size: 14, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }

                Text(trf("已用时 {0}", TransferStats.formatDuration(progress.liveElapsedTime)))
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize()

                if let eta = stats.formattedETA {
                    Text(eta)
                        .font(.system(size: 14, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var averageSpeedText: String {
        speedText(progress.liveAverageBytesPerSecond)
    }

    private func speedText(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1_000_000 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
        }
        return String(format: "%.0f KB/s", bytesPerSecond / 1_000)
    }
}
