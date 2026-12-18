import XCTest
@testable import NativeMTPTransport

final class MTPDaemonProtocolTests: XCTestCase {

    // MARK: - 字段编解码

    func testFieldRoundTripChineseAndSpaces() {
        let original = "金手指 文件: 测试.txt"
        let encoded = MTPDaemonCodec.encodeField(original)
        XCTAssertFalse(encoded.contains(" "))
        XCTAssertFalse(encoded.contains(":"))
        XCTAssertEqual(MTPDaemonCodec.decodeField(encoded), original)
    }

    func testEmptyFieldUsesDash() {
        XCTAssertEqual(MTPDaemonCodec.encodeField(""), "-")
        XCTAssertEqual(MTPDaemonCodec.decodeField("-"), "")
    }

    func testDecodeInvalidFieldReturnsNil() {
        XCTAssertNil(MTPDaemonCodec.decodeField("!!!not-base64!!!"))
    }

    // MARK: - 请求编码

    func testUploadRequestEncoding() {
        let line = MTPDaemonCodec.upload(
            id: 7, storageID: 65537, parentID: 0xFFFF_FFFF,
            name: "探针测试.txt", stagingName: "stage-1", size: 42,
            overwrite: .replace)
        let parts = line.split(separator: " ").map(String.init)
        XCTAssertEqual(parts.count, 8)
        XCTAssertEqual(parts[0], "7")
        XCTAssertEqual(parts[1], "UPLOAD")
        XCTAssertEqual(parts[2], "65537")
        XCTAssertEqual(parts[3], "4294967295")
        XCTAssertEqual(MTPDaemonCodec.decodeField(parts[4]), "探针测试.txt")
        XCTAssertEqual(MTPDaemonCodec.decodeField(parts[5]), "stage-1")
        XCTAssertEqual(parts[6], "42")
        XCTAssertEqual(parts[7], "1")
    }

    func testHelloRequestEncoding() {
        XCTAssertEqual(MTPDaemonCodec.hello(id: 1, token: "abc123"), "1 HELLO abc123 1")
    }

    // MARK: - 响应解析

    func testParseOKWithFields() {
        XCTAssertEqual(MTPDaemonCodec.parse(line: "3 OK 17 0"),
                       .ok(id: 3, fields: ["17", "0"]))
    }

    func testParseOKWithoutFields() {
        XCTAssertEqual(MTPDaemonCodec.parse(line: "3 OK"),
                       .ok(id: 3, fields: []))
    }

    func testParseErrorDecodesChineseMessage() {
        let encoded = MTPDaemonCodec.encodeField("同名文件已存在")
        XCTAssertEqual(MTPDaemonCodec.parse(line: "9 ERR EXISTS \(encoded)"),
                       .error(id: 9, code: "EXISTS", message: "同名文件已存在"))
    }

    func testParseProgressEvent() {
        XCTAssertEqual(MTPDaemonCodec.parse(line: "5 EVT PROGRESS 524288 1048576"),
                       .progress(id: 5, sent: 524_288, total: 1_048_576))
    }

    func testParseLogEvent() {
        let encoded = MTPDaemonCodec.encodeField("守护进程日志")
        XCTAssertEqual(MTPDaemonCodec.parse(line: "0 EVT LOG \(encoded)"),
                       .log(message: "守护进程日志"))
    }

    func testParseGarbageReturnsNil() {
        let gone = MTPDaemonCodec.encodeField("Switch 已断开")
        XCTAssertEqual(MTPDaemonCodec.parse(line: "0 EVT DEVICE_GONE \(gone)"),
                       .deviceGone(message: "Switch 已断开"))
        XCTAssertNil(MTPDaemonCodec.parse(line: ""))
        XCTAssertNil(MTPDaemonCodec.parse(line: "hello world"))
        XCTAssertNil(MTPDaemonCodec.parse(line: "1 WHAT ever"))
    }

    func testParseStorageItem() {
        let fields = ["65537", "0", "103079215104", "42949672960",
                      MTPDaemonCodec.encodeField("1: SD Card"),
                      MTPDaemonCodec.encodeField("")]
        let storage = MTPDaemonCodec.parseStorage(fields: fields)
        XCTAssertEqual(storage?.id, 65537)
        XCTAssertEqual(storage?.number, 1)
        XCTAssertEqual(storage?.kind, .sdCard)
        XCTAssertEqual(storage?.displayTitle, "1 · SD 卡")
        XCTAssertEqual(storage?.badgeText, "读写")
    }

    func testParseDeviceInfo() {
        let fields = ["Nintendo", "Nintendo Switch Lite", "23.6.0",
                      "TESTSERIAL0001", ""].map(MTPDaemonCodec.encodeField)
        let info = MTPDaemonCodec.parseDeviceInfo(fields: fields)
        XCTAssertEqual(info?.manufacturer, "Nintendo")
        XCTAssertEqual(info?.model, "Nintendo Switch Lite")
        XCTAssertEqual(info?.deviceVersion, "23.6.0")
        XCTAssertEqual(info?.serialNumber, "TESTSERIAL0001")
        XCTAssertEqual(info?.friendlyName, "")
        XCTAssertEqual(info?.isEmpty, false)
        XCTAssertNil(MTPDaemonCodec.parseDeviceInfo(fields: []))
    }

    func testParseDeviceInfoPerFieldTolerance() {
        // 缺字段：有的照常返回，缺的按未报告
        let partial = MTPDaemonCodec.parseDeviceInfo(fields: [
            MTPDaemonCodec.encodeField("Nintendo"),
            MTPDaemonCodec.encodeField("Nintendo Switch"),
        ])
        XCTAssertEqual(partial?.manufacturer, "Nintendo")
        XCTAssertEqual(partial?.model, "Nintendo Switch")
        XCTAssertEqual(partial?.serialNumber, "")
        // 单个字段解不开只丢该字段，不整包丢弃
        let broken = MTPDaemonCodec.parseDeviceInfo(fields: [
            "!!!not-base64!!!",
            MTPDaemonCodec.encodeField("Nintendo Switch Lite"),
            MTPDaemonCodec.encodeField("23.6.0"),
            MTPDaemonCodec.encodeField("TESTSERIAL0001"),
            "-",
        ])
        XCTAssertEqual(broken?.manufacturer, "")
        XCTAssertEqual(broken?.model, "Nintendo Switch Lite")
        XCTAssertEqual(broken?.serialNumber, "TESTSERIAL0001")
        XCTAssertEqual(broken?.friendlyName, "")
    }

    func testParseFileItemWithZeroMtime() {
        let fields = ["123", "4294967295", "65537", "0", "2048", "0", "0",
                      MTPDaemonCodec.encodeField("探针测试.txt")]
        let item = MTPDaemonCodec.parseItem(fields: fields)
        XCTAssertEqual(item?.name, "探针测试.txt")
        XCTAssertEqual(item?.isDirectory, false)
        XCTAssertEqual(item?.modificationDate, 0)
    }

    // MARK: - 存储分类与策略

    private func storage(_ description: String, capability: UInt16 = 0) -> MTPDaemonStorage {
        MTPDaemonStorage(id: 1, accessCapability: capability, capacity: 100,
                         freeSpace: 40, rawDescription: description,
                         volumeIdentifier: "")
    }

    func testStorageKindsByNumberPrefix() {
        XCTAssertEqual(storage("1: SD Card").kind, .sdCard)
        XCTAssertEqual(storage("2: Nand USER").kind, .nandUser)
        XCTAssertEqual(storage("4: Installed games").kind, .installedGames)
        XCTAssertEqual(storage("5: SD Card install").kind, .sdInstall)
        XCTAssertEqual(storage("7: Saves").kind, .saves)
        XCTAssertEqual(storage("8: Album").kind, .album)
        XCTAssertEqual(storage("DBILogs").kind, .custom)
        XCTAssertEqual(storage("DBILogs").displayTitle, "DBILogs")
    }

    func testReadOnlyStoragesRejectWrites() {
        for description in ["2: Nand USER", "3: Nand SYSTEM", "8: Album", "9: Gamecard"] {
            let target = storage(description, capability: 2)
            XCTAssertFalse(target.canUpload(path: []), description)
            XCTAssertFalse(target.canDelete(path: []), description)
            XCTAssertFalse(target.canCreateFolder(path: []), description)
            XCTAssertFalse(target.canRename(path: []), description)
            XCTAssertTrue(target.canDownload, description)
        }
    }

    func testInstallEntranceOnlyUploadsAtRoot() {
        let target = storage("5: SD Card install")
        XCTAssertTrue(target.canUpload(path: []))
        XCTAssertFalse(target.canUpload(path: ["sub"]))
        XCTAssertFalse(target.canDelete(path: []))
        XCTAssertFalse(target.canDownload)
    }

    func testInstalledGamesOnlyModsAndCheatsWritable() {
        let target = storage("4: Installed games")
        XCTAssertFalse(target.canUpload(path: []))
        XCTAssertFalse(target.canUpload(path: ["某游戏"]))
        XCTAssertTrue(target.canUpload(path: ["某游戏", "Mods & Cheats"]))
        XCTAssertTrue(target.canDelete(path: ["某游戏", "Mods & Cheats", "cheats"]))
        XCTAssertFalse(target.canRename(path: ["某游戏", "Mods & Cheats"]))
    }

    func testSavesUploadDeleteButNoRenameOrMkdir() {
        let target = storage("7: Saves")
        XCTAssertTrue(target.canUpload(path: ["游戏", "账号"]))
        XCTAssertTrue(target.canDelete(path: ["游戏"]))
        XCTAssertFalse(target.canCreateFolder(path: []))
        XCTAssertFalse(target.canRename(path: []))
    }

    func testCustomStorageSortsLastAndInstallDestinationsUseRealIDs() {
        let storages = [
            MTPDaemonStorage(id: 900, accessCapability: 0, capacity: 0, freeSpace: 0,
                             rawDescription: "DBILogs", volumeIdentifier: ""),
            MTPDaemonStorage(id: 65542, accessCapability: 0, capacity: 0, freeSpace: 0,
                             rawDescription: "6: NAND install", volumeIdentifier: ""),
            MTPDaemonStorage(id: 65541, accessCapability: 0, capacity: 0, freeSpace: 0,
                             rawDescription: "5: SD Card install", volumeIdentifier: ""),
            MTPDaemonStorage(id: 65537, accessCapability: 0, capacity: 0, freeSpace: 0,
                             rawDescription: "1: SD Card", volumeIdentifier: ""),
        ]
        XCTAssertEqual(storages.sortedForDisplay().map(\.id),
                       [65537, 65541, 65542, 900])
        let destinations = storages.installDestinations
        XCTAssertEqual(destinations.map(\.storageID), [65542, 65541])
        XCTAssertEqual(MTPInstallDestination.defaultDestination(from: destinations)?.storageID,
                       65541)
    }

    // MARK: - 名字校验与包格式

    func testFileNameValidation() {
        XCTAssertNil(MTPFileNameValidator.validate("探针测试.txt"))
        XCTAssertNil(MTPFileNameValidator.validate("0100ABCDEF012345.txt"))
        XCTAssertNotNil(MTPFileNameValidator.validate(""))
        XCTAssertNotNil(MTPFileNameValidator.validate(".."))
        XCTAssertNotNil(MTPFileNameValidator.validate("a/b.txt"))
        XCTAssertNotNil(MTPFileNameValidator.validate("a:b.txt"))
        XCTAssertNotNil(MTPFileNameValidator.validate("trailing."))
        XCTAssertNotNil(MTPFileNameValidator.validate("trailing "))
    }

    func testInstallPackageExtensions() {
        XCTAssertTrue(MTPInstallPackage.isPackage(fileName: "game.NSP"))
        XCTAssertTrue(MTPInstallPackage.isPackage(fileName: "game.xcz"))
        XCTAssertFalse(MTPInstallPackage.isPackage(fileName: "cheat.txt"))
        XCTAssertFalse(MTPInstallPackage.isPackage(fileName: "noext"))
    }

    func testDaemonSourceContainsSocketAndNoInterpolation() {
        let source = MTPDaemonSource.source
        XCTAssertTrue(source.contains("AF_UNIX"))
        XCTAssertTrue(source.contains("LIBMTP_Open_Raw_Device_Uncached"))
        XCTAssertTrue(source.contains("LIBMTP_Send_File_From_File"))
        XCTAssertTrue(source.contains("LIBMTP_Get_File_To_File"))
        XCTAssertFalse(source.contains("\\("))
    }

    func testDaemonSourceCancelAndWritePolicyGuards() {
        let source = MTPDaemonSource.source
        // CANCEL dispatch 竞态：取消标志带目标命令 id，
        // dispatch 初始化不覆盖已到达的取消
        XCTAssertTrue(source.contains("g_cancel_target_id"))
        XCTAssertTrue(source.contains("g_cancel_target_id == id"))
        // 未知存储编号 fail-closed 只读
        XCTAssertTrue(source.contains("该存储编号无法识别，已按只读处理"))
        // 4 号仅 Mods & Cheats 子树可写，守护进程沿 parent 链判定
        XCTAssertTrue(source.contains("in_mods_and_cheats_subtree"))
        XCTAssertTrue(source.contains("\"Mods & Cheats\""))
    }
}
