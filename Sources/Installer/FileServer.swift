import Foundation
import DBIProtocol

/// Serves file chunks to DBI during installation.
/// Maps file names to local URLs and reads byte ranges on demand.
public final class FileServer: FileServing, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: URL] = [:]

    public init() {}

    public func register(files urls: [URL]) {
        lock.withLock {
            for url in urls {
                files[url.lastPathComponent] = url
            }
        }
    }

    public func removeAll() {
        lock.withLock { files.removeAll() }
    }

    public func remove(fileName: String) {
        lock.withLock { files[fileName] = nil }
    }

    public func fileList() -> String {
        let names = lock.withLock { files.keys.sorted() }
        guard !names.isEmpty else { return "" }
        return names.map { $0 + "\n" }.joined()
    }

    public func readRange(fileName: String, offset: UInt64, size: UInt32) throws -> Data {
        guard let url = lock.withLock({ files[fileName] }) else {
            throw InstallError.fileNotFound(fileName)
        }

        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }

            // throwing 版 seek/read：旧版非 throwing API 出错
            // 抛 ObjC 异常直接崩进程，没法转成 InstallError。
            // EOF 语义不变：offset 在文件尾/尾后或 size 超出
            // 剩余时，read(upToCount:) 回 nil/短数据，照旧
            // 返回短读（DBI 靠应答头实际长度判断）。
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: Int(size)) ?? Data()
        } catch {
            throw InstallError.fileReadFailed(fileName, error)
        }
    }

    public var fileCount: Int { lock.withLock { files.count } }

    public func totalSize() throws -> UInt64 {
        let urls = lock.withLock { Array(files.values) }
        return try urls.reduce(0) { total, url in
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = attrs[.size] as? UInt64 ?? 0
            return total + size
        }
    }
}
