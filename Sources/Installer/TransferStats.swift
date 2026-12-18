import Foundation
import Localization

/// Immutable snapshot of transfer metrics (Value Object + Null Object pattern).
public struct TransferStats: Sendable, Equatable {
    /// 近窗口瞬时速度。
    public let bytesPerSecond: Double
    /// 全程平均速度（已传字节 / 已用时），实时更新。
    public let averageBytesPerSecond: Double
    public let estimatedTimeRemaining: TimeInterval?
    public let elapsedTime: TimeInterval

    public init(bytesPerSecond: Double, averageBytesPerSecond: Double = 0,
                estimatedTimeRemaining: TimeInterval?, elapsedTime: TimeInterval) {
        self.bytesPerSecond = bytesPerSecond
        self.averageBytesPerSecond = averageBytesPerSecond
        self.estimatedTimeRemaining = estimatedTimeRemaining
        self.elapsedTime = elapsedTime
    }

    /// Null Object: zero speed, no ETA, no elapsed time.
    public static let zero = TransferStats(bytesPerSecond: 0, estimatedTimeRemaining: nil, elapsedTime: 0)

    /// Formatted speed string (e.g., "12.3 MB/s").
    public var formattedSpeed: String {
        let mbPerSecond = bytesPerSecond / 1_000_000
        if mbPerSecond >= 1 {
            return String(format: "%.1f MB/s", mbPerSecond)
        } else {
            let kbPerSecond = bytesPerSecond / 1_000
            return String(format: "%.0f KB/s", kbPerSecond)
        }
    }

    public var formattedAverageSpeed: String {
        let mbPerSecond = averageBytesPerSecond / 1_000_000
        if mbPerSecond >= 1 {
            return String(format: tr("平均 %.1f MB/s"), mbPerSecond)
        }
        return String(format: tr("平均 %.0f KB/s"), averageBytesPerSecond / 1_000)
    }

    /// 总用时间（已用时），如「已用时 1 分 23 秒」。
    public var formattedElapsed: String {
        trf("已用时 {0}", Self.formatDuration(elapsedTime))
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded())
        if total >= 3600 {
            return trf("{0} 小时 {1} 分", total / 3600, total % 3600 / 60)
        }
        if total >= 60 {
            return trf("{0} 分 {1} 秒", total / 60, total % 60)
        }
        return trf("{0} 秒", total)
    }

    /// Formatted ETA string (e.g., "~2m 15s").
    public var formattedETA: String? {
        guard let eta = estimatedTimeRemaining, eta > 0 else { return nil }
        return trf("剩余约 {0}", Self.formatDuration(eta))
    }
}
