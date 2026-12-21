import Foundation
import Localization

/// 游戏包内含的 Title ID 集合（读票据文件名，不解密）。
///
/// 合并包（本体+更新合一的 XCI/NSP）里同时有本体与
/// 更新两套内容，但本体未必有票据：真机合并 XCI 的
/// secure 分区只有更新票据，本体靠卡带内容存在，
/// 票据集合与单独更新包完全相同。只比票据会把两包
/// 当相同包、按入队顺序留先到的那个——DBIbackend
/// 拖文件夹时更新包先入队，就把含本体的 XCI 跳了、
/// 只留更新包（2026-12-21 真机）。所以还要数包内
/// CNMT（每个 Title 一份内容元数据）：合并包 2 份、
/// 单独更新包 1 份，内容多的那个包含内容少的。
/// 再单独拖一个同版本更新包，DBI 会
/// 确定性拒绝（PTP 2002，收完数据才回），重试多少次
/// 都一样（2026-12-21 真机：XCI 已含 v1.0.2 更新，
/// 单独 UPD NSZ 包本身完好却必失败）。但不预先拒绝：
/// 包照常入队先装，装失败了再用这份核对结果提示
/// 原因（2026-12-21 他令：不预先拒绝，先装失败再
/// 提示原因）——预判错了会把主程序跳掉，代价更大。
///
/// 只读容器目录（PFS0 / HFS0 分区表，几 KB）：票据
/// 文件名即 Rights ID（32 位十六进制），前 16 位是
/// Title ID。结构对不上返回空集（不猜、不拦截）。
/// XCZ 是压缩 XCI，目录不可直接读，返回空集。
public enum PackageTitleIDs {
    /// 一个包的可比信息：票据 Title ID 集合 + CNMT
    /// 份数（包内 Title 个数）+ 是否卡带镜像（XCI
    /// 必含本体）。票据相同而 CNMT 更多 = 还含别的
    /// Title（如无票据的本体），是包含关系不是相同包。
    public struct PackageInfo: Equatable {
        public var titleIDs: Set<String>
        public var contentMetaCount: Int
        public var isCartridgeImage: Bool
        public init(titleIDs: Set<String>,
                    contentMetaCount: Int = 0,
                    isCartridgeImage: Bool = false) {
            self.titleIDs = titleIDs
            self.contentMetaCount = contentMetaCount
            self.isCartridgeImage = isCartridgeImage
        }
        /// 相同票据时谁包含谁：CNMT 多者胜；CNMT
        /// 相同则卡带镜像（含本体）胜普通包。
        var containmentScore: (Int, Int) {
            (contentMetaCount, isCartridgeImage ? 1 : 0)
        }
    }

    public static func info(url: URL) -> PackageInfo {
        let ext = url.pathExtension.lowercased()
        guard ext == "nsp" || ext == "nsz" || ext == "xci" else {
            return PackageInfo(titleIDs: [])
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return PackageInfo(titleIDs: [])
        }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        return parseInfo(ext: ext, fileSize: fileSize) { offset, count in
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

    public static func titleIDs(url: URL) -> Set<String> {
        info(url: url).titleIDs
    }

    /// 纯解析（可测）。
    static func parseInfo(
        ext: String, fileSize: UInt64,
        read: (UInt64, Int) -> Data?
    ) -> PackageInfo {
        switch ext {
        case "nsp", "nsz":
            guard let names = pfs0Names(offset: 0, fileSize: fileSize,
                                        read: read)
            else { return PackageInfo(titleIDs: []) }
            return PackageInfo(
                titleIDs: titleIDs(fromEntryNames: names),
                contentMetaCount: contentMetaCount(names))
        case "xci":
            guard fileSize >= 0x200,
                  let header = read(0, 0x200),
                  header[0x100..<0x104] == Data("HEAD".utf8)
            else { return PackageInfo(titleIDs: []) }
            let rootOffset = header.loadLEUInt64(at: 0x130)
            guard let root = hfs0Entries(offset: rootOffset,
                                         fileSize: fileSize, read: read),
                  let secure = root.first(where: { $0.name == "secure" }),
                  let entries = hfs0Entries(offset: secure.offset,
                                            fileSize: fileSize, read: read)
            else { return PackageInfo(titleIDs: []) }
            let names = entries.map(\.name)
            return PackageInfo(
                titleIDs: titleIDs(fromEntryNames: names),
                contentMetaCount: contentMetaCount(names),
                isCartridgeImage: true)
        default:
            return PackageInfo(titleIDs: [])
        }
    }

    static func parse(
        ext: String, fileSize: UInt64,
        read: (UInt64, Int) -> Data?
    ) -> Set<String> {
        parseInfo(ext: ext, fileSize: fileSize, read: read).titleIDs
    }

    private static func contentMetaCount(_ names: [String]) -> Int {
        names.filter { $0.lowercased().hasSuffix(".cnmt.nca") }.count
    }

    /// 同批包含判定：某包被另一个包完全覆盖——
    /// 票据严格子集，或票据相同但对方内容更多
    /// （CNMT 更多 / 卡带镜像含本体），或票据与内容
    /// 都相同但排在后面。空票据（认不出）永不判被包含。
    /// 只用于失败后解释原因，不用于入队时跳过。
    public static func redundantIndices(
        infos: [PackageInfo]
    ) -> Set<Int> {
        var redundant: Set<Int> = []
        for index in infos.indices where !infos[index].titleIDs.isEmpty {
            for other in infos.indices where other != index {
                let mine = infos[index]
                let theirs = infos[other]
                guard mine.titleIDs.isSubset(of: theirs.titleIDs)
                else { continue }
                if mine.titleIDs.isStrictSubset(of: theirs.titleIDs)
                    || theirs.containmentScore > mine.containmentScore
                    || (theirs.containmentScore == mine.containmentScore
                        && other < index) {
                    redundant.insert(index)
                    break
                }
            }
        }
        return redundant
    }

    public static func redundantIndices(
        titleSets: [Set<String>]
    ) -> Set<Int> {
        redundantIndices(infos: titleSets.map {
            PackageInfo(titleIDs: $0)
        })
    }

    /// 跳过原因写清且只按包内核对结果说：更新被含
    /// 本体的合并包覆盖才说「主程序包内已包含此更新」
    /// （容器有本体票据，或容器是卡带镜像且内容比
    /// 更新包多），DLC / 相同包 / 其余子集各说各的，
    /// 不拿更新文案冒充所有重复包。name 只用于拼
    /// 完整一句。
    public static func redundantReason(
        name: String, info: PackageInfo,
        infos: [PackageInfo]
    ) -> String {
        let containers = infos.filter {
            $0 != info
                && info.titleIDs.isSubset(of: $0.titleIDs)
                && (info.titleIDs.isStrictSubset(of: $0.titleIDs)
                    || $0.containmentScore > info.containmentScore)
        }
        if !info.titleIDs.isEmpty,
           info.titleIDs.allSatisfy({ $0.hasSuffix("800") }),
           containers.contains(where: { container in
               info.titleIDs.allSatisfy {
                   container.titleIDs.contains(
                       String($0.prefix(13)) + "000")
               } || (container.isCartridgeImage
                     && container.contentMetaCount
                         > info.contentMetaCount)
           }) {
            return trf(
                "已跳过 {0}：主程序包内已包含此更新（已读包内票据核对），重复安装会被 DBI 拒绝。",
                name)
        }
        if !info.titleIDs.isEmpty,
           info.titleIDs.allSatisfy({
               !$0.hasSuffix("000") && !$0.hasSuffix("800")
           }),
           !containers.isEmpty {
            return trf(
                "已跳过 {0}：同批另一个包已包含此 DLC（已读包内票据核对），重复安装会被 DBI 拒绝。",
                name)
        }
        if infos.filter({
            $0.titleIDs == info.titleIDs
                && $0.containmentScore == info.containmentScore
        }).count > 1 {
            return trf(
                "已跳过 {0}：同批已有相同游戏包，重复安装会被 DBI 拒绝。",
                name)
        }
        return trf(
            "跳过 {0}：同批另一个包已包含它（合并包常已含更新），重复安装会被 DBI 拒绝。",
            name)
    }

    public static func redundantReason(
        name: String, titleSet: Set<String>,
        titleSets: [Set<String>]
    ) -> String {
        redundantReason(
            name: name,
            info: PackageInfo(titleIDs: titleSet),
            infos: titleSets.map { PackageInfo(titleIDs: $0) })
    }

    /// 安装顺序等级：本体 0、更新 1、DLC 2、认不出 3。
    /// XCI/XCZ 是卡带镜像必含本体，哪怕文件名里写的是
    /// 更新 Title ID（合并包常见）也按本体排最前；
    /// 其余看文件名 16 位 Title ID 尾三位与 [UPD] 标记。
    public static func installRank(fileName: String) -> Int {
        let upper = fileName.uppercased()
        if upper.contains("[UPD]") { return 1 }
        if upper.hasSuffix(".XCI") || upper.hasSuffix(".XCZ") {
            return 0
        }
        var hexRun = ""
        for character in upper {
            if character.isHexDigit {
                hexRun.append(character)
                if hexRun.count == 16 {
                    switch hexRun.suffix(3) {
                    case "000": return 0
                    case "800": return 1
                    default: return 2
                    }
                }
            } else {
                hexRun = ""
            }
        }
        return 3
    }

    /// 被同批另一个包包含的包下标（失败解释用）。
    public static func containedIndices(
        infos: [PackageInfo]
    ) -> Set<Int> {
        redundantIndices(infos: infos)
    }

    /// 安装失败后的原因提示：只有包内核对确证被同批
    /// 另一个包包含才给具体原因，否则返回 nil 让调用
    /// 方用通用失败文案，不猜。
    public static func failureReason(
        name: String, info: PackageInfo,
        infos: [PackageInfo]
    ) -> String? {
        let containers = infos.filter {
            $0 != info
                && info.titleIDs.isSubset(of: $0.titleIDs)
                && (info.titleIDs.isStrictSubset(of: $0.titleIDs)
                    || $0.containmentScore > info.containmentScore)
        }
        let identical = infos.filter {
            $0.titleIDs == info.titleIDs
                && $0.containmentScore == info.containmentScore
        }.count > 1
        guard !containers.isEmpty || identical,
              !info.titleIDs.isEmpty else { return nil }
        if info.titleIDs.allSatisfy({ $0.hasSuffix("800") }),
           containers.contains(where: { container in
               info.titleIDs.allSatisfy {
                   container.titleIDs.contains(
                       String($0.prefix(13)) + "000")
               } || (container.isCartridgeImage
                     && container.contentMetaCount
                         > info.contentMetaCount)
           }) {
            return trf(
                "{0} 未能安装：主程序包内已包含此更新（已读包内票据核对），重复安装被 DBI 拒绝。",
                name)
        }
        if info.titleIDs.allSatisfy({
               !$0.hasSuffix("000") && !$0.hasSuffix("800")
           }),
           !containers.isEmpty {
            return trf(
                "{0} 未能安装：同批另一个包已包含此 DLC（已读包内票据核对），重复安装被 DBI 拒绝。",
                name)
        }
        if identical, containers.isEmpty {
            return trf(
                "{0} 未能安装：同批已有相同游戏包，重复安装被 DBI 拒绝。",
                name)
        }
        return trf(
            "{0} 未能安装：同批另一个包已包含它（合并包常已含更新），重复安装被 DBI 拒绝。",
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
