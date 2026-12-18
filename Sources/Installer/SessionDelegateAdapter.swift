import Foundation
import DBIProtocol

/// Bridges DBISessionDelegate (called from background) to MainActor coordinator.
/// Uses closures to avoid direct cross-actor references.
final class SessionDelegateAdapter: DBISessionDelegate, @unchecked Sendable {
    var onLog: ((String, LogLevel) -> Void)?
    var onFileChunk: ((String, UInt32, UInt64) -> Void)?
    var onExit: (() -> Void)?

    /// 本轮每文件实际发出的字节区间（合并后）。同步记录
    /// （不走 MainActor 回调队列）：EXIT 到达时据此判定
    /// 哪些文件真装了——只看「有没有 chunk」会把 DBI
    /// 探尾部元数据的一小块也算装完，必须结合区间
    /// 覆盖率（覆盖字节/文件大小）判定。
    private let chunkLock = NSLock()
    private var sentRanges: [String: [(start: UInt64, end: UInt64)]] = [:]

    var chunkedFileNames: Set<String> {
        chunkLock.withLock { Set(sentRanges.keys) }
    }

    /// 某文件已发送区间的并集长度（重复请求不重复计）。
    func coverageBytes(fileName: String) -> UInt64 {
        chunkLock.withLock {
            (sentRanges[fileName] ?? []).reduce(0) { $0 + ($1.end - $1.start) }
        }
    }

    func resetChunkedFileNames() {
        chunkLock.withLock { sentRanges = [:] }
    }

    func sessionDidLog(_ message: String, level: LogLevel) {
        onLog?(message, level)
    }

    func sessionDidSendFileChunk(fileName: String, bytesInChunk: UInt32, totalOffset: UInt64) {
        if bytesInChunk > 0 {
            // totalOffset 是区间末端（rangeOffset + 本块字节）。
            let length = UInt64(bytesInChunk)
            let start = totalOffset >= length ? totalOffset - length : 0
            chunkLock.withLock {
                var ranges = sentRanges[fileName] ?? []
                var newStart = start
                var newEnd = totalOffset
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
            }
        }
        onFileChunk?(fileName, bytesInChunk, totalOffset)
    }

    func sessionDidReceiveExit() {
        onExit?()
    }
}
