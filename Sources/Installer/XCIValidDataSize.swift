import Foundation

/// XCI/XCZ 有效数据长度（DBIbackend 随机读的实际传输量）。
///
/// 未修剪的 XCI 是整张卡带镜像：文件尾部有大段填充
/// （卡带容量对齐），DBI 只读到卡带头里声明的有效
/// 数据末尾（0x118 处以 0x200 字节为单位），填充区
/// 永远不会请求。拿文件总大小当进度分母/完成判定
/// 分母，未修剪 XCI 永远停在填充比例处（真机实测：
/// 1.996 GB 文件有效数据 1.543 GB，进度卡 77%，
/// Switch 已装完这边还报「覆盖率不足」）。
///
/// 解析只读卡带头与根 HFS0 分区表（几 KB），结构
/// 对不上（魔数/分区越界/secure 缺失/分区末尾与
/// 有效末尾对不齐）一律回退文件总大小，宁可沿用
/// 旧口径也不拿可疑的小分母冒充装完。
enum XCIValidDataSize {
    /// DBIbackend 下该文件实际会被请求的字节数。
    /// 非 XCI/XCZ 或结构校验不过时返回文件总大小。
    static func effectiveBytes(url: URL, fileSize: UInt64) -> UInt64 {
        // 保留队列中的文件名和扩展名，分母按实际读取的链接目标计算。
        let target = url.resolvingSymlinksInPath()
        var fileSize = fileSize
        if target.path != url.path {
            fileSize = (try? FileManager.default
                .attributesOfItem(atPath: target.path)[.size] as? UInt64) ?? 0
        }
        let ext = url.pathExtension.lowercased()
        guard ext == "xci" || ext == "xcz" else { return fileSize }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return fileSize
        }
        defer { try? handle.close() }
        return parse(fileSize: fileSize) { offset, count in
            guard offset <= UInt64(Int64.max) else { return nil }
            do {
                try handle.seek(toOffset: offset)
                let data = try handle.read(upToCount: count) ?? Data()
                return data.count == count ? data : nil
            } catch {
                return nil
            }
        } ?? fileSize
    }

    /// 纯解析（可测）：read(offset, count) 读不到返回 nil。
    static func parse(
        fileSize: UInt64,
        read: (UInt64, Int) -> Data?
    ) -> UInt64? {
        // 卡带头 0x200 字节：0x100 魔数 HEAD，
        // 0x118 有效数据末尾（0x200 字节为单位），
        // 0x130 根 HFS0 分区偏移。
        guard fileSize >= 0x1_0000,
              let header = read(0, 0x200).map({ Data($0) }),
              header[0x100..<0x104] == Data("HEAD".utf8)
        else { return nil }

        let validEndUnits = header.loadLEUInt64(at: 0x118)
        let (validEnd, overflow) = validEndUnits
            .multipliedReportingOverflow(by: 0x200)
        guard !overflow, validEnd > 0, validEnd <= fileSize else {
            return nil
        }
        // 已修剪（有效末尾即文件末尾）不用改口径。
        if validEnd == fileSize { return fileSize }

        let hfs0Offset = header.loadLEUInt64(at: 0x130)
        guard hfs0Offset >= 0x200, hfs0Offset < validEnd,
              let rootHeader = read(hfs0Offset, 0x10).map({ Data($0) }),
              rootHeader[0..<4] == Data("HFS0".utf8)
        else { return nil }

        let entryCount = Int(rootHeader.loadLEUInt32(at: 4))
        let stringTableSize = Int(rootHeader.loadLEUInt32(at: 8))
        guard (1...32).contains(entryCount),
              stringTableSize >= 0, stringTableSize <= 1 << 20
        else { return nil }

        // HFS0：头 0x10 + 每条目 0x40 + 字符串表，之后是数据区；
        // 条目偏移相对数据区起点。
        let tableSize = 0x10 + entryCount * 0x40 + stringTableSize
        // Data 切片 startIndex 可能非零，归一化后下标才对齐。
        guard let table = read(hfs0Offset, tableSize).map({ Data($0) })
        else { return nil }
        let dataOffset = hfs0Offset + UInt64(tableSize)
        let stringsStart = 0x10 + entryCount * 0x40

        var hasSecure = false
        var maxPartitionEnd: UInt64 = 0
        for index in 0..<entryCount {
            let entry = 0x10 + index * 0x40
            let relativeOffset = table.loadLEUInt64(at: entry)
            let size = table.loadLEUInt64(at: entry + 8)
            let nameOffset = Int(table.loadLEUInt32(at: entry + 16))
            guard nameOffset >= 0, nameOffset < stringTableSize else {
                return nil
            }
            let nameStart = stringsStart + nameOffset
            let nameEndLimit = stringsStart + stringTableSize
            var nameEnd = nameStart
            while nameEnd < nameEndLimit, table[nameEnd] != 0 {
                nameEnd += 1
            }
            let name = String(
                decoding: table[nameStart..<nameEnd], as: UTF8.self)

            let (partitionStart, startOverflow) = dataOffset
                .addingReportingOverflow(relativeOffset)
            let (partitionEnd, endOverflow) = partitionStart
                .addingReportingOverflow(size)
            guard !startOverflow, !endOverflow,
                  partitionEnd <= fileSize
            else { return nil }
            if name == "secure", size > 0 { hasSecure = true }
            maxPartitionEnd = max(maxPartitionEnd, partitionEnd)
        }

        // 分区末尾必须与有效数据末尾对齐（容 64 KiB 对齐差）：
        // 对不齐说明头字段不可信，回退文件总大小。
        let slack: UInt64 = 1 << 16
        guard hasSecure,
              maxPartitionEnd <= validEnd + slack,
              maxPartitionEnd + slack >= validEnd
        else { return nil }

        return validEnd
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
}
