import Foundation

/// Sliding-window speed calculator (SRP: only computes rates, no IO).
/// Keeps samples from the last N seconds and computes deltaBytes/deltaTime.
public final class SpeedCalculator: @unchecked Sendable {
    private var samples: [(timestamp: Date, totalBytes: UInt64)] = []
    private let windowSize: TimeInterval
    private let startTime: Date
    /// 计时起点已传字节：平均速度只算起点之后新增字节，
    /// 首个样本迟到时不虚高。
    private let baselineBytes: UInt64
    /// 瞬时速度指数平滑值，突发样本不顶飞显示。
    private var smoothedSpeed: Double = 0

    public init(startTime: Date = Date(), windowSize: TimeInterval = 5.0,
                baselineBytes: UInt64 = 0) {
        self.startTime = startTime
        self.windowSize = windowSize
        self.baselineBytes = baselineBytes
    }

    public func addSample(totalBytes: UInt64, at timestamp: Date = Date()) {
        // 与上一采样间隔太短（成批到达）只更新字节不算瞬时速率，
        // 否则几十 MB 除以毫秒级间隔，速度直接爆表。
        if let last = samples.last {
            let dt = timestamp.timeIntervalSince(last.timestamp)
            if dt < 0.25 {
                samples[samples.count - 1] = (timestamp: last.timestamp,
                                              totalBytes: max(last.totalBytes, totalBytes))
                return
            }
            let rate = max(Double(totalBytes) - Double(last.totalBytes), 0) / dt
            smoothedSpeed = smoothedSpeed == 0 ? rate
                : 0.3 * rate + 0.7 * smoothedSpeed
        }
        samples.append((timestamp: timestamp, totalBytes: totalBytes))
        pruneOldSamples(relativeTo: timestamp)
    }

    public func currentStats(totalBytes: UInt64, remainingBytes: UInt64) -> TransferStats {
        let now = samples.last?.timestamp ?? Date()
        let elapsed = now.timeIntervalSince(startTime)
        let speed = computeSpeed()

        let average = elapsed > 0.2
            ? max(Double(totalBytes) - Double(baselineBytes), 0) / elapsed : speed
        // 瞬时与平均各半：瞬时太抖、平均太迟钝，ETA 用两者折中。
        let etaSpeed = speed > 0 && average > 0 ? (speed + average) / 2
            : max(speed, average)
        let eta: TimeInterval?
        if etaSpeed > 0 && remainingBytes > 0 {
            eta = Double(remainingBytes) / etaSpeed
        } else if remainingBytes == 0 {
            eta = 0
        } else {
            eta = nil
        }

        return TransferStats(
            bytesPerSecond: speed,
            averageBytesPerSecond: average,
            estimatedTimeRemaining: eta,
            elapsedTime: elapsed
        )
    }

    // MARK: - Private

    private func computeSpeed() -> Double {
        // 窗口速率与平滑速率取折中；窗口跨度不足 1 秒时
        // 只信平滑值，避免短间隔放大噪声。
        guard samples.count >= 2 else { return smoothedSpeed }
        let oldest = samples.first!
        let newest = samples.last!
        let deltaTime = newest.timestamp.timeIntervalSince(oldest.timestamp)
        guard deltaTime >= 1.0 else { return smoothedSpeed }
        let deltaBytes = Double(newest.totalBytes) - Double(oldest.totalBytes)
        let windowSpeed = max(deltaBytes / deltaTime, 0)
        return smoothedSpeed > 0 ? (windowSpeed + smoothedSpeed) / 2 : windowSpeed
    }

    private func pruneOldSamples(relativeTo now: Date) {
        // 保留窗口外最后一个采样作锚点，窗口速率跨度才够长。
        let cutoff = now.addingTimeInterval(-windowSize)
        while samples.count > 2, samples[1].timestamp < cutoff {
            samples.removeFirst()
        }
    }
}
