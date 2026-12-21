import XCTest
@testable import Installer

final class PackageTitleIDsTests: XCTestCase {
    private func pfs0(names: [String]) -> Data {
        var strings = Data()
        var offsets: [Int] = []
        for name in names {
            offsets.append(strings.count)
            strings.append(Data(name.utf8))
            strings.append(0)
        }
        var data = Data("PFS0".utf8)
        data.appendLE(UInt32(names.count))
        data.appendLE(UInt32(strings.count))
        data.appendLE(UInt32(0))
        var offset: UInt64 = 0
        for (index, _) in names.enumerated() {
            data.appendLE(offset)
            data.appendLE(UInt64(16))
            data.appendLE(UInt32(offsets[index]))
            data.appendLE(UInt32(0))
            offset += 16
        }
        data.append(strings)
        data.append(Data(count: names.count * 16))
        return data
    }

    private func hfs0(entries: [(name: String, size: Int)]) -> Data {
        var strings = Data()
        var offsets: [Int] = []
        for entry in entries {
            offsets.append(strings.count)
            strings.append(Data(entry.name.utf8))
            strings.append(0)
        }
        var data = Data("HFS0".utf8)
        data.appendLE(UInt32(entries.count))
        data.appendLE(UInt32(strings.count))
        data.appendLE(UInt32(0))
        var offset: UInt64 = 0
        for (index, entry) in entries.enumerated() {
            data.appendLE(offset)
            data.appendLE(UInt64(entry.size))
            data.appendLE(UInt32(offsets[index]))
            data.appendLE(UInt32(0))
            data.append(Data(count: 40))
            offset += UInt64(entry.size)
        }
        data.append(strings)
        return data
    }

    func testNSZUpdateTitleID() {
        let data = pfs0(names: [
            "35f6d9a0f7b617be8528e94e318363fb.ncz",
            "010061701db388000000000000000011.tik",
            "010061701db388000000000000000011.cert",
        ])
        let ids = PackageTitleIDs.parse(
            ext: "nsz", fileSize: UInt64(data.count)) { offset, count in
            let start = Int(offset)
            guard start + count <= data.count else { return nil }
            return Data(data[start..<(start + count)])
        }
        XCTAssertEqual(ids, ["010061701db38800"])
    }

    func testMergedXCIContainsBaseAndUpdate() {
        // 真机合并 XCI：本体无票据，secure 分区只有
        // 更新票据，但本体+更新各一份 CNMT（共 2 份）
        let secure = hfs0(entries: [
            ("aaaa.cnmt.nca", 16),
            ("bbbb.cnmt.nca", 16),
            ("010061701db388000000000000000011.tik", 16),
        ])
        let secureData = secure + Data(count: 48)
        let root = hfs0(entries: [("secure", secureData.count)])
        var header = Data(count: 0x200)
        header.replaceSubrange(0x100..<0x104, with: Data("HEAD".utf8))
        let rootOffset = 0x200
        header.replaceLE(at: 0x130, value: UInt64(rootOffset))
        var data = header
        data.append(root)
        data.append(secureData)
        let ids = PackageTitleIDs.parse(
            ext: "xci", fileSize: UInt64(data.count)) { offset, count in
            let start = Int(offset)
            guard start + count <= data.count else { return nil }
            return Data(data[start..<(start + count)])
        }
        XCTAssertEqual(ids, ["010061701db38800"])
        let info = PackageTitleIDs.parseInfo(
            ext: "xci", fileSize: UInt64(data.count)) { offset, count in
            let start = Int(offset)
            guard start + count <= data.count else { return nil }
            return Data(data[start..<(start + count)])
        }
        XCTAssertEqual(info.contentMetaCount, 2)
        XCTAssertTrue(info.isCartridgeImage)
    }

    /// 回归（2026-12-21 真机 DBIbackend）：合并 XCI
    /// 与单独更新包票据集合相同，更新包先入队时旧
    /// 逻辑按顺序留更新包、把含本体的 XCI 跳了。
    /// 内容多者（CNMT 2 份的卡带镜像）必须胜出，
    /// 与入队顺序无关，原因明说主程序包已包含更新。
    func testMergedCartridgeWinsOverUpdateOnlyRegardlessOfOrder() {
        let update = PackageTitleIDs.PackageInfo(
            titleIDs: ["010061701db38800"], contentMetaCount: 1)
        let merged = PackageTitleIDs.PackageInfo(
            titleIDs: ["010061701db38800"], contentMetaCount: 2,
            isCartridgeImage: true)
        XCTAssertEqual(
            PackageTitleIDs.redundantIndices(infos: [update, merged]),
            [0])
        XCTAssertEqual(
            PackageTitleIDs.redundantIndices(infos: [merged, update]),
            [1])
        XCTAssertTrue(PackageTitleIDs.failureReason(
            name: "upd.nsz", info: update, infos: [update, merged])?
            .contains("主程序包内已包含此更新") == true)
        // 没被包含的包不给原因，不猜
        XCTAssertNil(PackageTitleIDs.failureReason(
            name: "merged.xci", info: merged, infos: [update, merged]))
        // 真相同包仍只留先到的一个
        XCTAssertEqual(
            PackageTitleIDs.redundantIndices(infos: [update, update]),
            [1])
    }

    func testRedundantSubsetAndEqual() {
        let merged: Set<String> = ["010061701db38000", "010061701db38800"]
        let update: Set<String> = ["010061701db38800"]
        XCTAssertEqual(
            PackageTitleIDs.redundantIndices(titleSets: [merged, update]),
            [1])
        XCTAssertEqual(
            PackageTitleIDs.redundantIndices(titleSets: [update, merged]),
            [0])
        XCTAssertEqual(
            PackageTitleIDs.redundantIndices(titleSets: [update, update]),
            [1])
        XCTAssertEqual(
            PackageTitleIDs.redundantIndices(titleSets: [[], update]),
            [])
        XCTAssertEqual(
            PackageTitleIDs.redundantIndices(
                titleSets: [["010061701db38000"], update]),
            [])
    }

    func testRedundantReasonWordingByTicketKind() {
        let base = "010061701db38000"
        let update = "010061701db38800"
        let dlc = "010061701db38801"
        // 更新被含本体的合并包覆盖：明说主程序包内已包含
        XCTAssertTrue(PackageTitleIDs.redundantReason(
            name: "upd.nsz", titleSet: [update],
            titleSets: [[base, update], [update]])
            .contains("主程序包内已包含此更新"))
        // DLC / 相同包各说各的，不冒充更新
        XCTAssertTrue(PackageTitleIDs.redundantReason(
            name: "dlc.nsp", titleSet: [dlc],
            titleSets: [[base, dlc], [dlc]])
            .contains("已包含此 DLC"))
        XCTAssertTrue(PackageTitleIDs.redundantReason(
            name: "same.nsp", titleSet: [base],
            titleSets: [[base], [base]])
            .contains("同批已有相同游戏包"))
        // 更新被不含本体的包覆盖：不许说主程序包
        let generic = PackageTitleIDs.redundantReason(
            name: "upd.nsz", titleSet: [update],
            titleSets: [[update, dlc], [update]])
        XCTAssertFalse(generic.contains("主程序包内已包含此更新"))
        XCTAssertTrue(generic.contains("同批另一个包已包含它"))
    }

    func testGarbageReturnsEmpty() {
        let data = Data(count: 1024)
        let ids = PackageTitleIDs.parse(
            ext: "nsz", fileSize: UInt64(data.count)) { offset, count in
            let start = Int(offset)
            guard start + count <= data.count else { return nil }
            return Data(data[start..<(start + count)])
        }
        XCTAssertTrue(ids.isEmpty)
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt32) {
        for i in 0..<4 { append(UInt8((value >> (8 * i)) & 0xff)) }
    }

    mutating func appendLE(_ value: UInt64) {
        for i in 0..<8 { append(UInt8((value >> (8 * i)) & 0xff)) }
    }

    mutating func replaceLE(at offset: Int, value: UInt64) {
        for i in 0..<8 {
            self[offset + i] = UInt8((value >> (8 * i)) & 0xff)
        }
    }
}
