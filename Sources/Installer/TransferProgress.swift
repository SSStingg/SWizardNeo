import Foundation

/// Tracks per-file and overall transfer progress with speed/ETA.
@Observable
public final class TransferProgress: @unchecked Sendable {
    public struct FileProgress: Identifiable, Sendable {
        public let id: String
        public let name: String
        public var totalBytes: UInt64
        public var transferredBytes: UInt64 = 0

        public var fraction: Double {
            guard totalBytes > 0 else { return 0 }
            return Double(transferredBytes) / Double(totalBytes)
        }

        public var isComplete: Bool { transferredBytes >= totalBytes }
    }

    public var files: [FileProgress] = []
    public var currentFileName: String?
    /// 实时统计：每次读都按当前时间现算。旧版是刷新时存下的
    /// 快照，进度回调一停（停滞/断流）瞬时速度与 ETA 就冻在
    /// 旧值上，SpeedCalculator 的停滞判定永远没人轮询到。
    /// 界面 TimelineView 每秒重绘读这里，停滞超窗口后瞬时
    /// 速度归零、ETA 消失。
    public var overallStats: TransferStats { stats() }

    public func stats(at date: Date = Date()) -> TransferStats {
        guard let speedCalculator else { return .zero }
        let date = transferFinishedAt.map { min(date, $0) } ?? date
        let totalTransferred = files.reduce(0) { $0 + $1.transferredBytes }
        let totalBytes = files.reduce(0) { $0 + $1.totalBytes }
        let remaining = totalBytes > totalTransferred
            ? totalBytes - totalTransferred : 0
        let stats = speedCalculator.currentStats(
            totalBytes: totalTransferred,
            remainingBytes: remaining,
            at: date
        )
        // 冻结（数据传完等收尾）后不再传输：瞬时速度归零、
        // ETA 消失。覆盖率未满（如 92%）时冻结时刻钳住了
        // 统计时间，停滞判定永远触发不了，不在这里清掉
        // 就会冻着旧瞬时速度与 ETA 像还在传。平均速度与
        // 用时保留冻结值。
        guard transferFinishedAt != nil else { return stats }
        return TransferStats(
            bytesPerSecond: 0,
            averageBytesPerSecond: stats.averageBytesPerSecond,
            estimatedTimeRemaining: nil,
            elapsedTime: stats.elapsedTime
        )
    }

    private var speedCalculator: SpeedCalculator?
    /// 每文件已实际发送的字节区间（合并后）。DBIbackend 是随机读：
    /// Switch 先读文件尾部元数据，请求偏移会直接跳到 99%，
    /// 进度只能按实际发出的唯一字节算，重复请求同一段不重复计数。
    private var sentRanges: [String: [(start: UInt64, end: UInt64)]] = [:]
    /// 本次传输开始时间：FTP 在上传开始时记，平均速度 =
    /// 实际已发送字节 / 真实用时；其余模式首个进度样本时记。
    public private(set) var transferStartedAt: Date?
    /// 数据已传完、等对端收尾的冻结时刻：之后速度/用时
    /// 不再随等待时间漂移（DBI 传完等按 B 退出期间，
    /// 平均速度被等待稀释、瞬时速度冻在旧值像还在传）。
    public private(set) var transferFinishedAt: Date?
    public var isFinished: Bool { transferFinishedAt != nil }
    /// 计时起点已传字节，平均速度只算起点后新增。
    private var baselineTransferred: UInt64 = 0

    /// 传输真正开始时调用：时钟与基线一起定，之后迟到的
    /// 首个样本带多少字节，平均速度都是已传/真实用时。
    public func beginTransfer(at date: Date = Date()) {
        transferStartedAt = date
        transferFinishedAt = nil
        baselineTransferred = files.reduce(0) { $0 + $1.transferredBytes }
        speedCalculator = SpeedCalculator(startTime: date,
                                          baselineBytes: baselineTransferred)
        speedCalculator?.addSample(totalBytes: baselineTransferred, at: date)
    }

    public var liveElapsedTime: TimeInterval {
        guard let transferStartedAt else { return overallStats.elapsedTime }
        let end = transferFinishedAt ?? Date()
        return max(overallStats.elapsedTime,
                   end.timeIntervalSince(transferStartedAt))
    }

    /// 数据传完冻结统计（时刻取最后一块到达时，不含
    /// 判定收尾的静默等待）；对端又来请求时 resume 解冻。
    public func finishTransfer(at date: Date = Date()) {
        if transferFinishedAt == nil { transferFinishedAt = date }
    }

    public func resumeTransfer() {
        transferFinishedAt = nil
    }

    public var liveAverageBytesPerSecond: Double {
        let elapsed = liveElapsedTime
        guard elapsed > 0.2 else { return overallStats.averageBytesPerSecond }
        let transferred = files.reduce(0) { $0 + $1.transferredBytes }
        return max(Double(transferred) - Double(baselineTransferred), 0) / elapsed
    }

    public var overallFraction: Double {
        let totalBytes = files.reduce(0) { $0 + $1.totalBytes }
        let transferred = files.reduce(0) { $0 + $1.transferredBytes }
        guard totalBytes > 0 else { return 0 }
        return Double(transferred) / Double(totalBytes)
    }

    public init() {}

    public func register(name: String, totalBytes: UInt64) {
        files.append(FileProgress(id: name, name: name, totalBytes: totalBytes))
    }

    /// 按本轮模式调整进度分母：DBIbackend 随机读只请求
    /// 有效数据（未修剪 XCI 尾部填充永不传输），分母用
    /// 有效字节；MTP/FTP 整文件发送，分母恢复文件总大小。
    /// 已传字节封顶到新分母，进度不超 100%。
    public func updateTotalBytes(fileName: String, totalBytes: UInt64) {
        guard let index = files.firstIndex(where: { $0.name == fileName })
        else { return }
        files[index].totalBytes = totalBytes
        files[index].transferredBytes = min(
            files[index].transferredBytes, totalBytes)
    }

    public func updateProgress(fileName: String, transferredBytes: UInt64) {
        guard let index = files.firstIndex(where: { $0.name == fileName }) else { return }
        // 只进不退、封顶总量：FTP 百分比抖动/MTP 迟到回调不许把进度拉回去。
        let clamped = min(transferredBytes, files[index].totalBytes)
        files[index].transferredBytes = max(files[index].transferredBytes, clamped)
        currentFileName = fileName

        refreshStats()
    }

    /// 记录一段实际发送的字节区间，进度 = 已发送区间的并集长度。
    /// 随机读跳到文件尾只算那一段的字节，不会把进度顶到 99%。
    public func recordSentRange(fileName: String, offset: UInt64, length: UInt64) {
        guard length > 0,
              let index = files.firstIndex(where: { $0.name == fileName }) else { return }
        let total = files[index].totalBytes
        guard offset < total else { return }
        let end = min(offset + length, total)

        var ranges = sentRanges[fileName] ?? []
        var newStart = offset
        var newEnd = end
        var merged: [(start: UInt64, end: UInt64)] = []
        merged.reserveCapacity(ranges.count + 1)
        for range in ranges {
            if range.end < newStart || range.start > newEnd {
                merged.append(range)
            } else {
                newStart = min(newStart, range.start)
                newEnd = max(newEnd, range.end)
            }
        }
        merged.append((start: newStart, end: newEnd))
        merged.sort { $0.start < $1.start }
        sentRanges[fileName] = merged

        files[index].transferredBytes = merged.reduce(0) { $0 + ($1.end - $1.start) }
        currentFileName = fileName
        refreshStats()
    }

    /// 安装会话正常结束即全部装完：随机读可能没请求每个字节
    /// （填充区），收尾把进度补满，不停在 9x%。
    public func markAllComplete() {
        for index in files.indices {
            files[index].transferredBytes = files[index].totalBytes
        }
        refreshStats()
    }

    /// 只把指定文件补满（部分完成时已传输的那些），
    /// 未被 Switch 请求的文件保持原进度，不冒充装完。
    public func markComplete(fileNames: Set<String>) {
        for index in files.indices where fileNames.contains(files[index].name) {
            files[index].transferredBytes = files[index].totalBytes
        }
        refreshStats()
    }

    public func applyChunk(fileName: String, bytesInChunk: UInt32) {
        guard let index = files.firstIndex(where: { $0.name == fileName }) else { return }

        let current = files[index].transferredBytes
        let next = current + UInt64(bytesInChunk)
        files[index].transferredBytes = min(next, files[index].totalBytes)
        currentFileName = fileName

        refreshStats()
    }

    private func refreshStats() {
        // Update speed calculator
        if speedCalculator == nil {
            // 未显式 beginTransfer 的模式（DBIbackend 等 Switch
            // 请求、MTP 等输密码）：首样本定基线，等待时间不
            // 计入平均速度，首样本已传字节也不冒充瞬时速率。
            let now = Date()
            transferStartedAt = now
            baselineTransferred = files.reduce(0) { $0 + $1.transferredBytes }
            speedCalculator = SpeedCalculator(startTime: now,
                                              baselineBytes: baselineTransferred)
            speedCalculator?.addSample(totalBytes: baselineTransferred, at: now)
        }

        let totalTransferred = files.reduce(0) { $0 + $1.transferredBytes }
        speedCalculator?.addSample(totalBytes: totalTransferred)
    }

    /// Keeps the queued files but starts every one from 0% (used when retrying).
    public func resetProgress() {
        for index in files.indices {
            files[index].transferredBytes = 0
        }
        currentFileName = nil
        speedCalculator = nil
        sentRanges.removeAll()
        transferStartedAt = nil
        transferFinishedAt = nil
        baselineTransferred = 0
    }

    public func clear() {
        files.removeAll()
        currentFileName = nil
        speedCalculator = nil
        sentRanges.removeAll()
        transferStartedAt = nil
        transferFinishedAt = nil
        baselineTransferred = 0
    }
}
