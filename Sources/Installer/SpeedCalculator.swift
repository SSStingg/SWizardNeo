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
    /// 字节最后一次增长的采样时刻：停滞判据。
    private var lastIncreaseAt: Date?
    /// 采样在传输线程、停滞轮询读在 UI 线程，读写全走锁。
    private let lock = NSLock()

    public init(startTime: Date = Date(), windowSize: TimeInterval = 5.0,
                baselineBytes: UInt64 = 0) {
        self.startTime = startTime
        self.windowSize = windowSize
        self.baselineBytes = baselineBytes
    }

    public func addSample(totalBytes: UInt64, at timestamp: Date = Date()) {
        lock.withLock { addSampleLocked(totalBytes: totalBytes, at: timestamp) }
    }

    private func addSampleLocked(totalBytes: UInt64, at timestamp: Date) {
        // 与上一采样间隔太短（成批到达）只更新字节不算瞬时速率，
        // 否则几十 MB 除以毫秒级间隔，速度直接爆表。
        if let last = samples.last {
            let dt = timestamp.timeIntervalSince(last.timestamp)
            if dt < 0.25 {
                // 批量到达：不更新瞬时速率（避免几十 MB 除以毫秒
                // 级间隔爆表），但时间戳必须前进到本样本时刻，
                // lastIncreaseAt 同理。旧实现把合并样本冻结在链首
                // 时刻：DBI 1MB 块 ×25 次/秒的高频回调下全部样本
                // 挤在同一时间戳上，停滞判据 5 秒后恒真——传输
                // 全速进行，界面却显示 0 速度、ETA 消失。
                if totalBytes > last.totalBytes {
                    lastIncreaseAt = timestamp
                }
                samples[samples.count - 1] = (timestamp: timestamp,
                                              totalBytes: max(last.totalBytes, totalBytes))
                pruneOldSamples(relativeTo: timestamp)
                return
            }
            if totalBytes > last.totalBytes {
                lastIncreaseAt = timestamp
            }
            let rate = max(Double(totalBytes) - Double(last.totalBytes), 0) / dt
            smoothedSpeed = smoothedSpeed == 0 ? rate
                : 0.3 * rate + 0.7 * smoothedSpeed
        } else {
            lastIncreaseAt = timestamp
        }
        samples.append((timestamp: timestamp, totalBytes: totalBytes))
        pruneOldSamples(relativeTo: timestamp)
    }

    /// at 缺省用最后采样时刻（旧行为，合成时间测试兼容）；
    /// 轮询方传真实当前时间，停滞才能在无新样本时被看见。
    public func currentStats(totalBytes: UInt64, remainingBytes: UInt64,
                             at timestamp: Date? = nil) -> TransferStats {
        lock.withLock {
            currentStatsLocked(totalBytes: totalBytes,
                               remainingBytes: remainingBytes, at: timestamp)
        }
    }

    private func currentStatsLocked(totalBytes: UInt64, remainingBytes: UInt64,
                                    at timestamp: Date?) -> TransferStats {
        let now = timestamp ?? samples.last?.timestamp ?? Date()
        let elapsed = max(now.timeIntervalSince(startTime), 0)
        // 停滞：超过一个窗口字节没增长。瞬时速度归零、
        // ETA 置 nil——旧版平滑值/平均值会把停滞显示成
        // 还在以旧速度传输、ETA 照常倒数。平均速度保留
        // （它本来就是全程均值），已传完（remaining=0）
        // 不算停滞，收尾统计不变。
        let stalled = remainingBytes > 0
            && lastIncreaseAt.map { now.timeIntervalSince($0) >= windowSize } == true
        let speed = stalled ? 0 : computeSpeed()

        let average = elapsed > 0.2
            ? max(Double(totalBytes) - Double(baselineBytes), 0) / elapsed : speed
        // 瞬时与平均各半：瞬时太抖、平均太迟钝，ETA 用两者折中。
        let etaSpeed = speed > 0 && average > 0 ? (speed + average) / 2
            : max(speed, average)
        let eta: TimeInterval?
        if remainingBytes == 0 {
            eta = 0
        } else if stalled {
            eta = nil
        } else if etaSpeed > 0 {
            eta = Double(remainingBytes) / etaSpeed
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
