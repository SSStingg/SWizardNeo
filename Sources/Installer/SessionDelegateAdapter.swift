import Foundation
import DBIProtocol

/// Bridges DBISessionDelegate (called from background) to MainActor coordinator.
/// Uses closures to avoid direct cross-actor references.
final class SessionDelegateAdapter: DBISessionDelegate, @unchecked Sendable {
    var onLog: ((String, LogLevel) -> Void)?
    var onFileChunk: ((String, UInt32, UInt64) -> Void)?
    var onExit: (() -> Void)?

    /// 本轮实际发过 chunk 的文件名。同步记录（不走 MainActor
    /// 回调队列）：EXIT 到达时据此判定哪些文件真装了，
    /// 零 chunk 的文件不能跟着报完成。
    private let chunkLock = NSLock()
    private var chunkedNames: Set<String> = []

    var chunkedFileNames: Set<String> {
        chunkLock.withLock { chunkedNames }
    }

    func resetChunkedFileNames() {
        chunkLock.withLock { chunkedNames = [] }
    }

    func sessionDidLog(_ message: String, level: LogLevel) {
        onLog?(message, level)
    }

    func sessionDidSendFileChunk(fileName: String, bytesInChunk: UInt32, totalOffset: UInt64) {
        if bytesInChunk > 0 {
            chunkLock.withLock { _ = chunkedNames.insert(fileName) }
        }
        onFileChunk?(fileName, bytesInChunk, totalOffset)
    }

    func sessionDidReceiveExit() {
        onExit?()
    }
}
