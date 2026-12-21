import XCTest
@testable import Installer

final class SpeedCalculatorTests: XCTestCase {

    func testSpeedFromTwoSamples() {
        let start = Date(timeIntervalSince1970: 1000)
        let calc = SpeedCalculator(startTime: start)

        calc.addSample(totalBytes: 0, at: start)
        calc.addSample(totalBytes: 10_000_000, at: start.addingTimeInterval(1.0)) // 10MB in 1s

        let stats = calc.currentStats(totalBytes: 10_000_000, remainingBytes: 10_000_000)

        XCTAssertEqual(stats.bytesPerSecond, 10_000_000, accuracy: 100)
    }

    func testAverageSpeedAndElapsedFormatting() {
        let start = Date(timeIntervalSince1970: 1000)
        let calc = SpeedCalculator(startTime: start)
        calc.addSample(totalBytes: 0, at: start)
        calc.addSample(totalBytes: 30_000_000, at: start.addingTimeInterval(2.0))
        let stats = calc.currentStats(totalBytes: 30_000_000, remainingBytes: 30_000_000)
        XCTAssertEqual(stats.averageBytesPerSecond, 15_000_000, accuracy: 100)
        XCTAssertEqual(stats.formattedAverageSpeed, "平均 15.0 MB/s")
        XCTAssertEqual(stats.formattedElapsed, "已用时 2 秒")
        XCTAssertEqual(TransferStats.formatDuration(83), "1 分 23 秒")
    }

    func testETACalculation() {
        let start = Date(timeIntervalSince1970: 1000)
        let calc = SpeedCalculator(startTime: start)

        calc.addSample(totalBytes: 0, at: start)
        calc.addSample(totalBytes: 5_000_000, at: start.addingTimeInterval(1.0)) // 5MB/s

        // 10MB remaining at 5MB/s = 2 seconds ETA
        let stats = calc.currentStats(totalBytes: 5_000_000, remainingBytes: 10_000_000)

        XCTAssertNotNil(stats.estimatedTimeRemaining)
        XCTAssertEqual(stats.estimatedTimeRemaining!, 2.0, accuracy: 0.1)
    }

    func testElapsedTime() {
        let start = Date(timeIntervalSince1970: 1000)
        let now = start.addingTimeInterval(5.0)
        let calc = SpeedCalculator(startTime: start)

        calc.addSample(totalBytes: 100, at: now)

        let stats = calc.currentStats(totalBytes: 100, remainingBytes: 0)

        XCTAssertEqual(stats.elapsedTime, 5.0, accuracy: 0.5)
    }

    func testSlidingWindowIgnoresOldSamples() {
        let start = Date(timeIntervalSince1970: 1000)
        let calc = SpeedCalculator(startTime: start, windowSize: 3.0)

        // Old sample: 1MB at t=0
        calc.addSample(totalBytes: 1_000_000, at: start)
        // Old sample: 2MB at t=1 (will be outside 3s window relative to t=10)
        calc.addSample(totalBytes: 2_000_000, at: start.addingTimeInterval(1.0))

        // Recent samples within window
        calc.addSample(totalBytes: 50_000_000, at: start.addingTimeInterval(8.0))
        calc.addSample(totalBytes: 60_000_000, at: start.addingTimeInterval(10.0))

        let stats = calc.currentStats(totalBytes: 60_000_000, remainingBytes: 0)

        // Speed should be based on recent window: 10MB in 2s = 5MB/s
        XCTAssertEqual(stats.bytesPerSecond, 5_000_000, accuracy: 500_000)
    }

    func testZeroStatsWhenNoSamples() {
        let calc = SpeedCalculator(startTime: Date())

        let stats = calc.currentStats(totalBytes: 0, remainingBytes: 100)

        XCTAssertEqual(stats.bytesPerSecond, 0)
        XCTAssertNil(stats.estimatedTimeRemaining)
    }

    func testZeroStatsWhenOnlyOneSample() {
        let calc = SpeedCalculator(startTime: Date())
        calc.addSample(totalBytes: 1000, at: Date())

        let stats = calc.currentStats(totalBytes: 1000, remainingBytes: 500)

        // Can't compute speed from a single sample
        XCTAssertEqual(stats.bytesPerSecond, 0)
    }

    // FTP 真机回归：curl 进度缓冲成批迟到，首样本已传 267MB，
    // 平均速度必须是已传/真实用时（约 5MB/s），不是 34MB/s。
    func testLateFirstSampleAverageUsesRealElapsed() {
        let start = Date(timeIntervalSince1970: 1000)
        let calc = SpeedCalculator(startTime: start)
        calc.addSample(totalBytes: 0, at: start)
        calc.addSample(totalBytes: 267_200_000, at: start.addingTimeInterval(53.4))
        let stats = calc.currentStats(totalBytes: 267_200_000,
                                      remainingBytes: 8_600_000_000)
        XCTAssertEqual(stats.averageBytesPerSecond, 5_000_000, accuracy: 100_000)
        XCTAssertEqual(stats.bytesPerSecond, 5_000_000, accuracy: 100_000)
    }

    // 成批样本挤在同一毫秒不许把瞬时速度顶爆。
    func testBurstSamplesDoNotInflateInstantSpeed() {
        let start = Date(timeIntervalSince1970: 1000)
        let calc = SpeedCalculator(startTime: start)
        calc.addSample(totalBytes: 0, at: start)
        calc.addSample(totalBytes: 5_000_000, at: start.addingTimeInterval(1))
        for i in 1...20 {
            calc.addSample(totalBytes: 5_000_000 + UInt64(i) * 1_000_000,
                           at: start.addingTimeInterval(1.001))
        }
        let stats = calc.currentStats(totalBytes: 25_000_000, remainingBytes: 0)
        XCTAssertLessThan(stats.bytesPerSecond, 20_000_000)
    }

    // 基线字节不计入平均：重试跳过已装文件不冒充速率。
    func testBaselineBytesExcludedFromAverage() {
        let start = Date(timeIntervalSince1970: 1000)
        let calc = SpeedCalculator(startTime: start, baselineBytes: 100_000_000)
        calc.addSample(totalBytes: 100_000_000, at: start)
        calc.addSample(totalBytes: 110_000_000, at: start.addingTimeInterval(2))
        let stats = calc.currentStats(totalBytes: 110_000_000, remainingBytes: 0)
        XCTAssertEqual(stats.averageBytesPerSecond, 5_000_000, accuracy: 100)
    }

    func testETAIsNilWhenTransferComplete() {
        let start = Date(timeIntervalSince1970: 1000)
        let calc = SpeedCalculator(startTime: start)

        calc.addSample(totalBytes: 0, at: start)
        calc.addSample(totalBytes: 100, at: start.addingTimeInterval(1.0))

        let stats = calc.currentStats(totalBytes: 100, remainingBytes: 0)

        // No remaining bytes → no ETA needed
        XCTAssertEqual(stats.estimatedTimeRemaining, 0)
    }
}

extension SpeedCalculatorTests {
    // 停滞判定：字节超一个窗口没增长，轮询读（传真实当前
    // 时间）必须看到瞬时速度归零、ETA 消失，不能冻在旧值。
    func testStalledWhenPolledAfterWindowWithoutIncrease() {
        let start = Date(timeIntervalSince1970: 1000)
        let calc = SpeedCalculator(startTime: start, windowSize: 5.0)
        calc.addSample(totalBytes: 0, at: start)
        calc.addSample(totalBytes: 5_000_000, at: start.addingTimeInterval(1))

        let moving = calc.currentStats(totalBytes: 5_000_000,
                                       remainingBytes: 5_000_000,
                                       at: start.addingTimeInterval(3))
        XCTAssertGreaterThan(moving.bytesPerSecond, 0)
        XCTAssertNotNil(moving.estimatedTimeRemaining)

        let stalled = calc.currentStats(totalBytes: 5_000_000,
                                        remainingBytes: 5_000_000,
                                        at: start.addingTimeInterval(7))
        XCTAssertEqual(stalled.bytesPerSecond, 0)
        XCTAssertNil(stalled.estimatedTimeRemaining)
    }

    // 已传完不算停滞：收尾统计保持 ETA 0。
    func testCompletedIsNotStalled() {
        let start = Date(timeIntervalSince1970: 1000)
        let calc = SpeedCalculator(startTime: start, windowSize: 5.0)
        calc.addSample(totalBytes: 0, at: start)
        calc.addSample(totalBytes: 5_000_000, at: start.addingTimeInterval(1))

        let done = calc.currentStats(totalBytes: 5_000_000,
                                     remainingBytes: 0,
                                     at: start.addingTimeInterval(60))
        XCTAssertEqual(done.estimatedTimeRemaining, 0)
    }
}
