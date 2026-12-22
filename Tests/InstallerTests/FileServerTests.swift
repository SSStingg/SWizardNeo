import XCTest
@testable import Installer

final class FileServerTests: XCTestCase {

    func testFileListReturnsSortedNames() throws {
        let server = FileServer()
        let (url1, url2) = try createTempFiles(["zebra.nsp": 10, "alpha.xci": 20])

        server.register(files: [url1, url2])
        XCTAssertEqual(server.fileList(), "alpha.xci\nzebra.nsp\n")
    }

    func testReadRangeReturnsCorrectBytes() throws {
        let content = Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77])
        let url = try createTempFile(name: "test.nsp", content: content)

        let server = FileServer()
        server.register(files: [url])

        // Read 3 bytes starting at offset 2
        let data = try server.readRange(fileName: "test.nsp", offset: 2, size: 3)
        XCTAssertEqual(data, Data([0x22, 0x33, 0x44]))
    }

    func testReadRangeAtOffset() throws {
        var content = Data(repeating: 0x00, count: 100)
        content.append(Data(repeating: 0xFF, count: 50))
        let url = try createTempFile(name: "offset.nsp", content: content)

        let server = FileServer()
        server.register(files: [url])

        let data = try server.readRange(fileName: "offset.nsp", offset: 100, size: 50)
        XCTAssertEqual(data, Data(repeating: 0xFF, count: 50))
    }

    func testReadRangeThrowsForUnknownFile() throws {
        let server = FileServer()

        XCTAssertThrowsError(try server.readRange(fileName: "missing.nsp", offset: 0, size: 10))
    }

    func testEmptyFileList() {
        let server = FileServer()
        XCTAssertEqual(server.fileList(), "")
        XCTAssertEqual(server.fileCount, 0)
    }

    func testDuplicateRegistrationUsesLastURL() throws {
        // 真同名（08-8）：两个目录下同为 update.nsp、内容
        // 不同。FileServer 按文件名键控，后注册的 URL 覆盖
        // 先注册的——文件数只剩 1，读到的必须是后者字节。
        // （旧测试用 dup_v1/dup_v2 两个不同名，什么都验不到。）
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let dirA = root.appendingPathComponent("a")
        let dirB = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(
            at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: dirB, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let first = dirA.appendingPathComponent("update.nsp")
        let second = dirB.appendingPathComponent("update.nsp")
        let firstContent = Data(repeating: 0xAA, count: 64)
        let secondContent = Data(repeating: 0xBB, count: 32)
        try firstContent.write(to: first)
        try secondContent.write(to: second)
        XCTAssertEqual(first.lastPathComponent, second.lastPathComponent)
        XCTAssertNotEqual(first, second)

        let server = FileServer()
        server.register(files: [first])
        XCTAssertEqual(
            try server.readRange(fileName: "update.nsp", offset: 0, size: 64),
            firstContent)

        server.register(files: [second])
        XCTAssertEqual(server.fileCount, 1, "同名只保留一份注册")
        XCTAssertEqual(server.fileList(), "update.nsp\n")
        XCTAssertEqual(
            try server.readRange(fileName: "update.nsp", offset: 0, size: 64),
            secondContent, "后注册的同名 URL 覆盖先注册的")
        XCTAssertEqual(try server.totalSize(), 32)

        // 一次批量注册同名两个：同样后者胜出。
        let batch = FileServer()
        batch.register(files: [first, second])
        XCTAssertEqual(batch.fileCount, 1)
        XCTAssertEqual(
            try batch.readRange(fileName: "update.nsp", offset: 0, size: 64),
            secondContent)
    }

    func testTotalSizeCalculation() throws {
        let url1 = try createTempFile(name: "size1.nsp", content: Data(repeating: 0, count: 100))
        let url2 = try createTempFile(name: "size2.nsp", content: Data(repeating: 0, count: 200))

        let server = FileServer()
        server.register(files: [url1, url2])

        let total = try server.totalSize()
        XCTAssertEqual(total, 300)
    }

    func testReadRangeAtEndOfFile() throws {
        let content = Data(repeating: 0xCC, count: 50)
        let url = try createTempFile(name: "eof.nsp", content: content)

        let server = FileServer()
        server.register(files: [url])

        // Request more bytes than available at offset 40 — should return only 10 bytes
        let data = try server.readRange(fileName: "eof.nsp", offset: 40, size: 100)
        XCTAssertEqual(data.count, 10)
        XCTAssertEqual(data, Data(repeating: 0xCC, count: 10))
    }

    // MARK: - Helpers

    private func createTempFile(name: String, content: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try content.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func createTempFiles(_ files: [String: Int]) throws -> (URL, URL) {
        let sorted = files.sorted { $0.key < $1.key }
        let url1 = try createTempFile(name: sorted[0].key, content: Data(repeating: 0, count: sorted[0].value))
        let url2 = try createTempFile(name: sorted[1].key, content: Data(repeating: 0, count: sorted[1].value))
        return (url1, url2)
    }
}
