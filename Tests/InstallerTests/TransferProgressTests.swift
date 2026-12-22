import XCTest
@testable import Installer

final class TransferProgressTests: XCTestCase {

    func testRegisterAddsFileWithZeroProgress() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)

        XCTAssertEqual(progress.files.count, 1)
        XCTAssertEqual(progress.files[0].name, "game.nsp")
        XCTAssertEqual(progress.files[0].totalBytes, 1000)
        XCTAssertEqual(progress.files[0].transferredBytes, 0)
        XCTAssertEqual(progress.files[0].fraction, 0)
        XCTAssertFalse(progress.files[0].isComplete)
    }

    func testUpdateProgressSetsTransferredBytes() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)

        progress.updateProgress(fileName: "game.nsp", transferredBytes: 500)

        XCTAssertEqual(progress.files[0].transferredBytes, 500)
        XCTAssertEqual(progress.files[0].fraction, 0.5)
        XCTAssertEqual(progress.currentFileName, "game.nsp")
    }

    func testFileMarkedCompleteWhenFullyTransferred() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)

        progress.updateProgress(fileName: "game.nsp", transferredBytes: 1000)

        XCTAssertTrue(progress.files[0].isComplete)
        XCTAssertEqual(progress.files[0].fraction, 1.0)
    }

    func testOverallFractionAcrossMultipleFiles() {
        let progress = TransferProgress()
        progress.register(name: "game1.nsp", totalBytes: 1000)
        progress.register(name: "game2.nsp", totalBytes: 1000)

        progress.updateProgress(fileName: "game1.nsp", transferredBytes: 1000) // 100%
        progress.updateProgress(fileName: "game2.nsp", transferredBytes: 500)  // 50%

        // Overall: 1500 of 2000 = 75%
        XCTAssertEqual(progress.overallFraction, 0.75)
    }

    func testOverallFractionIsZeroWithNoFiles() {
        let progress = TransferProgress()
        XCTAssertEqual(progress.overallFraction, 0)
    }

    func testClearRemovesAllFiles() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)
        progress.updateProgress(fileName: "game.nsp", transferredBytes: 500)

        progress.clear()

        XCTAssertTrue(progress.files.isEmpty)
        XCTAssertNil(progress.currentFileName)
    }

    func testUpdateProgressIgnoresUnknownFileName() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)

        progress.updateProgress(fileName: "unknown.nsp", transferredBytes: 999)

        // Should not crash, and game.nsp should be unaffected
        XCTAssertEqual(progress.files[0].transferredBytes, 0)
    }

    func testZeroTotalBytesProducesZeroFraction() {
        let progress = TransferProgress()
        progress.register(name: "empty.nsp", totalBytes: 0)

        XCTAssertEqual(progress.files[0].fraction, 0)
    }

    func testApplyChunkAddsBytesWithoutUsingAbsoluteOffset() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)

        progress.applyChunk(fileName: "game.nsp", bytesInChunk: 100)
        progress.applyChunk(fileName: "game.nsp", bytesInChunk: 100)

        XCTAssertEqual(progress.files[0].transferredBytes, 200)
        XCTAssertEqual(progress.files[0].fraction, 0.2)
    }

    func testApplyChunkCapsProgressAtTotalBytes() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)

        progress.applyChunk(fileName: "game.nsp", bytesInChunk: 900)
        progress.applyChunk(fileName: "game.nsp", bytesInChunk: 500)

        XCTAssertEqual(progress.files[0].transferredBytes, 1000)
        XCTAssertEqual(progress.files[0].fraction, 1.0)
        XCTAssertTrue(progress.files[0].isComplete)
    }

    // DBI 随机读：先读文件尾元数据，进度只算那一段，不跳 99%。
    func testRecordSentRangeTailFirstDoesNotJumpProgress() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)

        progress.recordSentRange(fileName: "game.nsp", offset: 990, length: 10)

        XCTAssertEqual(progress.files[0].transferredBytes, 10)
        XCTAssertEqual(progress.files[0].fraction, 0.01, accuracy: 0.0001)
    }

    func testRecordSentRangeDuplicateAndOverlapNotDoubleCounted() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)

        progress.recordSentRange(fileName: "game.nsp", offset: 0, length: 100)
        progress.recordSentRange(fileName: "game.nsp", offset: 0, length: 100)
        progress.recordSentRange(fileName: "game.nsp", offset: 50, length: 100)

        XCTAssertEqual(progress.files[0].transferredBytes, 150)
    }

    func testRecordSentRangeSequentialReachesTotalAndClamps() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)

        progress.recordSentRange(fileName: "game.nsp", offset: 0, length: 600)
        progress.recordSentRange(fileName: "game.nsp", offset: 600, length: 600)

        XCTAssertEqual(progress.files[0].transferredBytes, 1000)
        XCTAssertTrue(progress.files[0].isComplete)
    }

    func testResetProgressClearsSentRanges() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)
        progress.recordSentRange(fileName: "game.nsp", offset: 0, length: 100)
        XCTAssertEqual(progress.files[0].transferredBytes, 100)

        progress.resetProgress()
        XCTAssertEqual(progress.files[0].transferredBytes, 0)
        // 重置后记与旧区间不相交的新区间（08-11）：旧区间
        // 若残留，并集会是 200；正确清除后只有新区间 100。
        // （重置前后记同一区间时，清没清结果都是 100，
        // 区分不出来。）
        progress.recordSentRange(fileName: "game.nsp", offset: 500, length: 100)
        XCTAssertEqual(progress.files[0].transferredBytes, 100,
                       "旧区间 [0,100) 不得计入重置后的覆盖率")
        // 再记旧区间的一部分：只新增 50，总 150；残留旧
        // 区间时这里会是 200。
        progress.recordSentRange(fileName: "game.nsp", offset: 0, length: 50)
        XCTAssertEqual(progress.files[0].transferredBytes, 150)
    }

    func testUpdateProgressNeverRegressesOrExceedsTotal() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)

        progress.updateProgress(fileName: "game.nsp", transferredBytes: 500)
        progress.updateProgress(fileName: "game.nsp", transferredBytes: 300)
        XCTAssertEqual(progress.files[0].transferredBytes, 500)

        progress.updateProgress(fileName: "game.nsp", transferredBytes: 5000)
        XCTAssertEqual(progress.files[0].transferredBytes, 1000)
    }
}

extension TransferProgressTests {
    // FTP 回归：beginTransfer 后首样本迟到带大字节，
    // 平均速度按真实用时算，不虚高。
    func testBeginTransferLateSampleAverageIsReal() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 8_910_000_000)
        let start = Date().addingTimeInterval(-53.4)
        progress.beginTransfer(at: start)
        progress.updateProgress(fileName: "game.nsp", transferredBytes: 267_200_000)
        XCTAssertEqual(progress.liveAverageBytesPerSecond, 5_000_000, accuracy: 200_000)
        XCTAssertEqual(progress.liveElapsedTime, 53.4, accuracy: 1)
    }
}

extension TransferProgressTests {
    // 停滞接线：进度回调停了以后，overallStats/stats(at:)
    // 按当前时间现算，瞬时速度归零、ETA 消失，不冻旧值。
    func testStatsShowStallAfterProgressStops() {
        let progress = TransferProgress()
        progress.register(name: "game.nsp", totalBytes: 1000)
        progress.beginTransfer(at: Date().addingTimeInterval(-10))
        progress.updateProgress(fileName: "game.nsp", transferredBytes: 500)

        let now = Date()
        XCTAssertGreaterThan(progress.stats(at: now).bytesPerSecond, 0)
        XCTAssertNotNil(progress.stats(at: now).estimatedTimeRemaining)
        XCTAssertGreaterThan(progress.overallStats.bytesPerSecond, 0)

        let stalled = progress.stats(at: now.addingTimeInterval(6))
        XCTAssertEqual(stalled.bytesPerSecond, 0)
        XCTAssertNil(stalled.estimatedTimeRemaining)
    }
}

extension TransferProgressTests {
    // DBI 传完等按 B：冻结后速度/用时不随等待漂移，
    // 解冻（又来请求）后恢复实时。
    func testFinishTransferFreezesStatsAndElapsed() {
        let progress = TransferProgress()
        progress.register(name: "game.xci", totalBytes: 1000)
        let start = Date().addingTimeInterval(-10)
        progress.beginTransfer(at: start)
        progress.updateProgress(fileName: "game.xci", transferredBytes: 1000)

        let finishedAt = start.addingTimeInterval(4)
        progress.finishTransfer(at: finishedAt)
        XCTAssertTrue(progress.isFinished)
        XCTAssertEqual(progress.liveElapsedTime, 4, accuracy: 0.01)
        XCTAssertEqual(progress.liveAverageBytesPerSecond, 250, accuracy: 1)
        let later = progress.stats(at: finishedAt.addingTimeInterval(600))
        XCTAssertEqual(later.elapsedTime, 4, accuracy: 0.01)
        XCTAssertEqual(later.averageBytesPerSecond, 250, accuracy: 1)

        progress.resumeTransfer()
        XCTAssertFalse(progress.isFinished)
        XCTAssertGreaterThan(progress.liveElapsedTime, 9)

        progress.finishTransfer(at: finishedAt)
        progress.resetProgress()
        XCTAssertFalse(progress.isFinished)
    }
}

extension TransferProgressTests {
    // 覆盖率 92% 冻结（DBI 传完等收尾、剩余 8% 永不
    // 请求）：冻结后瞬时速度归零、ETA 消失，不冻着旧
    // 值像还在传；平均速度与用时保留冻结值。
    func testFinishTransferAt92PercentClearsInstantSpeedAndETA() {
        let progress = TransferProgress()
        progress.register(name: "game.xci", totalBytes: 1000)
        let start = Date().addingTimeInterval(-10)
        progress.beginTransfer(at: start)
        progress.updateProgress(fileName: "game.xci", transferredBytes: 920)

        let moving = progress.stats(at: Date())
        XCTAssertGreaterThan(moving.bytesPerSecond, 0)
        XCTAssertNotNil(moving.estimatedTimeRemaining)

        progress.finishTransfer(at: Date())
        let frozen = progress.stats(at: Date().addingTimeInterval(600))
        XCTAssertEqual(frozen.bytesPerSecond, 0)
        XCTAssertNil(frozen.estimatedTimeRemaining)
        XCTAssertEqual(frozen.elapsedTime, 10, accuracy: 1)
        XCTAssertEqual(frozen.averageBytesPerSecond, 92, accuracy: 10)
        XCTAssertEqual(progress.overallStats.bytesPerSecond, 0)
        XCTAssertNil(progress.overallStats.estimatedTimeRemaining)
    }
}
