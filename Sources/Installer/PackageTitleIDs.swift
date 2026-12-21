import Foundation
import Localization

/// 游戏包内含的 Title ID 集合（读票据文件名，不解密）。
///
/// 合并包（本体+更新合一的 XCI/NSP）里同时有本体与
/// 更新两张票据；再单独拖一个同版本更新包，DBI 会
/// 确定性拒绝（PTP 2002，收完数据才回），重试多少次
/// 都一样（2026-12-21 真机：XCI 已含 v1.0.2 更新，
/// 单独 UPD NSZ 包本身完好却必失败）。入队前先认出
/// 「已被同批另一个包完全覆盖」的包，跳过并说明，
/// 不让用户对着失败猜。
///
/// 只读容器目录（PFS0 / HFS0 分区表，几 KB）：票据
/// 文件名即 Rights ID（32 位十六进制），前 16 位是
/// Title ID。结构对不上返回空集（不猜、不拦截）。
/// XCZ 是压缩 XCI，目录不可直接读，返回空集。
public enum PackageTitleIDs {
    public static func titleIDs(url: URL) -> Set<String> {
        let ext = url.pathExtension.lowercased()
        guard ext == "nsp" || ext == "nsz" || ext == "xci" else {
            return []
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return []
        }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        return parse(ext: ext, fileSize: fileSize) { offset, count in
            guard offset <= UInt64(Int64.max), count >= 0 else { return nil }
            do {
                try handle.seek(toOffset: offset)
                let data = try handle.read(upToCount: count) ?? Data()
                return data.count == count ? Data(data) : nil
            } catch {
                return nil
            }
        }
    }

    /// 纯解析（可测）。
    static func parse(
        ext: String, fileSize: UInt64,
        read: (UInt64, Int) -> Data?
    ) -> Set<String> {
        switch ext {
        case "nsp", "nsz":
            guard let names = pfs0Names(offset: 0, fileSize: fileSize,
                                        read: read)
            else { return [] }
            return titleIDs(fromEntryNames: names)
        case "xci":
            guard fileSize >= 0x200,
                  let header = read(0, 0x200),
                  header[0x100..<0x104] == Data("HEAD".utf8)
            else { return [] }
            let rootOffset = header.loadLEUInt64(at: 0x130)
            guard let root = hfs0Entries(offset: rootOffset,
                                         fileSize: fileSize, read: read),
                  let secure = root.first(where: { $0.name == "secure" }),
                  let entries = hfs0Entries(offset: secure.offset,
                                            fileSize: fileSize, read: read)
            else { return [] }
            return titleIDs(fromEntryNames: entries.map(\.name))
        default:
            return []
        }
    }

    /// 同批去重：某包的 Title 集合被另一个包完全覆盖
    /// （严格子集，或集合相同但排在后面）即多余。
    /// 空集（认不出）永不判多余。
    public static func redundantIndices(
        titleSets: [Set<String>]
    ) -> Set<Int> {
        var redundant: Set<Int> = []
        for index in titleSets.indices where !titleSets[index].isEmpty {
            for other in titleSets.indices where other != index {
                let mine = titleSets[index]
                let theirs = titleSets[other]
                if mine.isStrictSubset(of: theirs)
                    || (mine == theirs && other < index) {
                    redundant.insert(index)
                    break
                }
            }
        }
        return redundant
    }

    /// 跳过原因写清且只按票据核对结果说：更新被含
    /// 本体的合并包覆盖才说「主程序包内已包含此更新」，
    /// DLC / 相同包 / 其余子集各说各的，不拿更新文案
    /// 冒充所有重复包。name 只用于拼完整一句。
    public static func redundantReason(
        name: String, titleSet: Set<String>,
        titleSets: [Set<String>]
    ) -> String {
        let strictContainers = titleSets.filter {
            titleSet.isStrictSubset(of: $0)
        }
        if !titleSet.isEmpty,
           titleSet.allSatisfy({ $0.hasSuffix("800") }),
           strictContainers.contains(where: { container in
               titleSet.allSatisfy {
                   container.contains(String($0.prefix(13)) + "000")
               }
           }) {
            return trf(
                "已跳过 {0}：主程序包内已包含此更新（已读包内票据核对），重复安装会被 DBI 拒绝。",
                name)
        }
        if !titleSet.isEmpty,
           titleSet.allSatisfy({
               !$0.hasSuffix("000") && !$0.hasSuffix("800")
           }),
           !strictContainers.isEmpty {
            return trf(
                "已跳过 {0}：同批另一个包已包含此 DLC（已读包内票据核对），重复安装会被 DBI 拒绝。",
                name)
        }
        if titleSets.filter({ $0 == titleSet }).count > 1 {
            return trf(
                "已跳过 {0}：同批已有相同游戏包，重复安装会被 DBI 拒绝。",
                name)
        }
        return trf(
            "跳过 {0}：同批另一个包已包含它（合并包常已含更新），重复安装会被 DBI 拒绝。",
            name)
    }

    private static func titleIDs(
        fromEntryNames names: [String]
    ) -> Set<String> {
        var result: Set<String> = []
        for name in names {
            let lower = name.lowercased()
            guard lower.hasSuffix(".tik") else { continue }
            let stem = lower.dropLast(4)
            guard stem.count == 32,
                  stem.allSatisfy(\.isHexDigit)
            else { continue }
            result.insert(String(stem.prefix(16)))
        }
        return result
    }

    private static func pfs0Names(
        offset: UInt64, fileSize: UInt64,
        read: (UInt64, Int) -> Data?
    ) -> [String]? {
        guard let header = read(offset, 0x10),
              header[0..<4] == Data("PFS0".utf8)
        else { return nil }
        let count = Int(header.loadLEUInt32(at: 4))
        let stringSize = Int(header.loadLEUInt32(at: 8))
        guard (1...256).contains(count),
              stringSize >= 0, stringSize <= 1 << 20
        else { return nil }
        let tableSize = 0x10 + count * 0x18 + stringSize
        guard offset + UInt64(tableSize) <= fileSize,
              let table = read(offset, tableSize)
        else { return nil }
        let stringsStart = 0x10 + count * 0x18
        var names: [String] = []
        for index in 0..<count {
            let entry = 0x10 + index * 0x18
            let nameOffset = Int(table.loadLEUInt32(at: entry + 16))
            guard nameOffset >= 0, nameOffset < stringSize,
                  let name = table.cString(
                      at: stringsStart + nameOffset,
                      limit: stringsStart + stringSize)
            else { return nil }
            names.append(name)
        }
        return names
    }

    private static func hfs0Entries(
        offset: UInt64, fileSize: UInt64,
        read: (UInt64, Int) -> Data?
    ) -> [(name: String, offset: UInt64, size: UInt64)]? {
        guard offset < fileSize,
              let header = read(offset, 0x10),
              header[0..<4] == Data("HFS0".utf8)
        else { return nil }
        let count = Int(header.loadLEUInt32(at: 4))
        let stringSize = Int(header.loadLEUInt32(at: 8))
        guard (1...256).contains(count),
              stringSize >= 0, stringSize <= 1 << 20
        else { return nil }
        let tableSize = 0x10 + count * 0x40 + stringSize
        guard offset + UInt64(tableSize) <= fileSize,
              let table = read(offset, tableSize)
        else { return nil }
        let dataOffset = offset + UInt64(tableSize)
        let stringsStart = 0x10 + count * 0x40
        var entries: [(name: String, offset: UInt64, size: UInt64)] = []
        for index in 0..<count {
            let entry = 0x10 + index * 0x40
            let relative = table.loadLEUInt64(at: entry)
            let size = table.loadLEUInt64(at: entry + 8)
            let nameOffset = Int(table.loadLEUInt32(at: entry + 16))
            guard nameOffset >= 0, nameOffset < stringSize,
                  let name = table.cString(
                      at: stringsStart + nameOffset,
                      limit: stringsStart + stringSize),
                  dataOffset + relative + size <= fileSize
            else { return nil }
            entries.append((name, dataOffset + relative, size))
        }
        return entries
    }
}

private extension Data {
    func loadLEUInt32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<4 {
            value |= UInt32(self[startIndex + offset + i]) << (8 * i)
        }
        return value
    }

    func loadLEUInt64(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(self[startIndex + offset + i]) << (8 * i)
        }
        return value
    }

    func cString(at start: Int, limit: Int) -> String? {
        var end = start
        while end < limit, self[startIndex + end] != 0 { end += 1 }
        guard end < limit else { return nil }
        return String(
            decoding: self[(startIndex + start)..<(startIndex + end)],
            as: UTF8.self)
    }
}
