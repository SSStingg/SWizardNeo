import XCTest
@testable import Installer

/// 未修剪 XCI：尾部卡带填充 DBI 永不请求。真机实测
/// 1.996 GB 文件有效数据 1.543 GB，进度卡 77%、装完
/// 还报覆盖率不足——分母必须用有效数据长度。
final class XCIValidDataSizeTests: XCTestCase {

    // 合成 XCI：根 HFS0 在 0xF000，update + secure 两分区，
    // secure 末尾对齐有效数据末尾，之后是填充。
    private func makeXCI(
        validEnd: UInt64 = 0x2_0000,
        fileSize: Int = 170_000,
        magic: String = "HEAD",
        secureName: String = "secure",
        declaredValidEnd: UInt64? = nil
    ) -> Data {
        var data = Data(repeating: 0, count: fileSize)
        func put(_ bytes: Data, at offset: Int) {
            data.replaceSubrange(offset..<offset + bytes.count, with: bytes)
        }
        func putLE64(_ value: UInt64, at offset: Int) {
            var v = value.littleEndian
            put(Data(bytes: &v, count: 8), at: offset)
        }
        func putLE32(_ value: UInt32, at offset: Int) {
            var v = value.littleEndian
            put(Data(bytes: &v, count: 4), at: offset)
        }

        put(Data(magic.utf8), at: 0x100)
        putLE64((declaredValidEnd ?? validEnd) / 0x200, at: 0x118)
        let hfs0Offset = 0xF000
        putLE64(UInt64(hfs0Offset), at: 0x130)

        let names = ["update", secureName]
        var stringTable = Data()
        var nameOffsets: [Int] = []
        for name in names {
            nameOffsets.append(stringTable.count)
            stringTable.append(Data(name.utf8))
            stringTable.append(0)
        }
        while stringTable.count % 16 != 0 { stringTable.append(0) }

        put(Data("HFS0".utf8), at: hfs0Offset)
        putLE32(UInt32(names.count), at: hfs0Offset + 4)
        putLE32(UInt32(stringTable.count), at: hfs0Offset + 8)

        let dataOffset = hfs0Offset + 0x10 + names.count * 0x40
            + stringTable.count
        let updateSize: UInt64 = 0x8000
        let secureSize = validEnd - UInt64(dataOffset) - updateSize
        let partitions: [(offset: UInt64, size: UInt64)] = [
            (0, updateSize),
            (updateSize, secureSize),
        ]
        for (index, partition) in partitions.enumerated() {
            let entry = hfs0Offset + 0x10 + index * 0x40
            putLE64(partition.offset, at: entry)
            putLE64(partition.size, at: entry + 8)
            putLE32(UInt32(nameOffsets[index]), at: entry + 16)
        }
        put(stringTable, at: hfs0Offset + 0x10 + names.count * 0x40)
        return data
    }

    private func parse(_ data: Data) -> UInt64? {
        XCIValidDataSize.parse(fileSize: UInt64(data.count)) { offset, count in
            let start = Int(offset)
            guard start + count <= data.count else { return nil }
            return data[start..<start + count]
        }
    }

    func testUntrimmedXCIReturnsValidDataEnd() {
        let data = makeXCI()
        XCTAssertEqual(parse(data), 0x2_0000)
        // 有效数据只占文件约 77%，正是真机卡住的比例。
        XCTAssertEqual(Double(0x2_0000) / Double(data.count), 0.77,
                       accuracy: 0.01)
    }

    func testTrimmedXCIReturnsFileSize() {
        let data = makeXCI(validEnd: 0x2_0000, fileSize: 0x2_0000)
        XCTAssertEqual(parse(data), 0x2_0000)
    }

    func testBadMagicRejected() {
        XCTAssertNil(parse(makeXCI(magic: "XXXX")))
    }

    func testMissingSecurePartitionRejected() {
        XCTAssertNil(parse(makeXCI(secureName: "normal")))
    }

    func testDeclaredEndBeyondFileRejected() {
        XCTAssertNil(parse(makeXCI(declaredValidEnd: 0x4_0000)))
    }

    func testDeclaredEndMisalignedWithPartitionsRejected() {
        // 声明的有效末尾远超分区实际末尾：头不可信，回退。
        XCTAssertNil(parse(makeXCI(fileSize: 400_000,
                                   declaredValidEnd: 0x4_0000)))
    }

    func testNonXCIExtensionFallsBackToFileSize() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("game-\(UUID().uuidString).nsp")
        try makeXCI().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(
            XCIValidDataSize.effectiveBytes(url: url, fileSize: 170_000),
            170_000)
    }

    // 全流程：DBI 读满有效数据（文件覆盖率只有 77%）后
    // EXIT，必须判完成并清队列，不得报覆盖率不足。
    @MainActor
    func testDBIUntrimmedXCICompletesAtValidDataEnd() async throws {
        typealias Step = ScriptedSwitchTransport.Step
        let data = makeXCI()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("game-\(UUID().uuidString).xci")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let transport = ScriptedSwitchTransport(steps:
            Step.listExchange
            + Step.fileRange(url.lastPathComponent,
                             offset: 0, size: 0x2_0000)
            + [.exit])
        let coordinator = InstallationCoordinator(
            transport: transport, reconnectPolicy: .none)
        coordinator.transportMode = .dbiBackend
        coordinator.queueFiles([url])
        coordinator.startInstallation()
        await coordinator.waitForInstallToFinish()

        XCTAssertEqual(coordinator.state, .complete,
                       "读满有效数据应判完成，实际 \(coordinator.state)")
        XCTAssertTrue(coordinator.progress.files.isEmpty,
                      "完成自动清空队列")
    }

    // 只探一小块就 EXIT：仍报未完成，且进度分母已校准
    // 为有效数据（不是文件总大小）。
    @MainActor
    func testDBIProbeOnlyUntrimmedXCIStillIncomplete() async throws {
        typealias Step = ScriptedSwitchTransport.Step
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("probe-\(UUID().uuidString).xci")
        try makeXCI().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let transport = ScriptedSwitchTransport(steps:
            Step.listExchange
            + Step.fileRange(url.lastPathComponent,
                             offset: 0x1_F000, size: 0x1000)
            + [.exit])
        let coordinator = InstallationCoordinator(
            transport: transport, reconnectPolicy: .none)
        coordinator.transportMode = .dbiBackend
        coordinator.queueFiles([url])
        coordinator.startInstallation()
        await coordinator.waitForInstallToFinish()

        if case .error(let message) = coordinator.state {
            XCTAssertTrue(message.contains("未完成"), message)
        } else {
            XCTFail("Expected .error partial, got \(coordinator.state)")
        }
        XCTAssertEqual(coordinator.progress.files.first?.totalBytes,
                       0x2_0000, "DBI 进度分母应为有效数据长度")
    }
}
