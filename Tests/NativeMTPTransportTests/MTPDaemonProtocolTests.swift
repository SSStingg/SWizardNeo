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
        let source = Self.helperSource("mtpd.c")
        XCTAssertTrue(source.contains("AF_UNIX"))
        XCTAssertTrue(source.contains("LIBMTP_Open_Raw_Device_Uncached"))
        XCTAssertTrue(source.contains("LIBMTP_Send_File_From_File"))
        XCTAssertTrue(source.contains("LIBMTP_Get_File_To_File"))
        XCTAssertFalse(source.contains("\\("))
    }

    func testDaemonLogOpenedWithNoFollowNotShellRedirect() {
        let source = Self.helperSource("mtpd.c")
        XCTAssertTrue(source.contains("open_daemon_log"),
                      "daemon.log 必须由 mtpd 自己打开")
        XCTAssertTrue(source.contains("O_NOFOLLOW"),
                      "打开日志不跟随符号链接")
        XCTAssertTrue(source.contains("O_EXCL"),
                      "日志预先存在即异常，独占新建")
        XCTAssertTrue(source.contains("st.st_nlink != 1"),
                      "防硬链接指向系统文件")
        // 校验工作目录在开日志之前：目录不合规时绝不碰日志路径
        let checkPos = source.range(
            of: "check_private_dir(g_base_dir)")!.lowerBound
        let logPos = source.range(
            of: "if (!open_daemon_log())")!.lowerBound
        XCTAssertTrue(checkPos < logPos)
    }

    func testDaemonSourceCancelAndWritePolicyGuards() {
        let source = Self.helperSource("mtpd.c")
        // 未知存储编号 fail-closed 只读
        XCTAssertTrue(source.contains("该存储编号无法识别，已按只读处理"))
        // 4 号仅 Mods & Cheats 子树可写，守护进程沿 parent 链判定
        XCTAssertTrue(source.contains("in_mods_and_cheats_subtree"))
        XCTAssertTrue(source.contains("\"Mods & Cheats\""))
    }

    /// CANCEL 竞态（08-5）：不能只查字符串存在——初始化
    /// 时序回归（先清标志再读）字符串照样都在。按函数
    /// 作用域 + 语句顺序验：dispatch 初始化必须在同一把
    /// 队列锁内先认领已到达的取消（precancel / target id
    /// 匹配），再把认领结果写回 g_cancel_requested，绝不
    /// 无条件清零覆盖；读线程 CANCEL 分支必须先记 target
    /// id 再置取消标志，pending 命令走 precancel。
    func testDaemonCancelRaceInitializationOrder() {
        let source = Self.helperSource("mtpd.c")

        guard let dispatch = Self.bracedBlock(
            in: source, startingAt: "static int dispatch_line") else {
            XCTFail("找不到 dispatch_line")
            return
        }
        // 初始化段：函数头到 g_session_interrupted 清零
        // （此后才按命令分发执行）。
        guard let initEnd = dispatch.range(
            of: "g_session_interrupted = 0;") else {
            XCTFail("dispatch_line 缺初始化段终点")
            return
        }
        let initSegment = String(dispatch[..<initEnd.lowerBound])
        Self.assertOrder(in: initSegment, [
            "pthread_mutex_lock(&g_queue_mutex);",
            "if (g_precancel_id == id)",
            "precancelled = 1;",
            // 认领已到达取消：标志+target id 双条件，读在写前
            "int arrived = (g_cancel_requested || g_client_gone) &&",
            "g_cancel_target_id == id;",
            "if (arrived) precancelled = 1;",
            // 写回认领结果，不是无条件清零
            "g_cancel_requested = precancelled;",
            "g_cancel_target_id = id;",
            "pthread_mutex_unlock(&g_queue_mutex);",
        ])
        XCTAssertFalse(initSegment.contains("g_cancel_requested = 0;"),
                       "dispatch 初始化不得无条件清取消标志")
        XCTAssertFalse(initSegment.contains("g_cancel_target_id = 0;"),
                       "dispatch 初始化不得清 target id 抹掉已到达取消")

        // 读线程 CANCEL：进行中命令先记 target 再置标志
        // （dispatch 凭 target 认领）；pending 命令记
        // precancel，轮到时直接取消；全程在队列锁内。
        guard let reader = Self.bracedBlock(
            in: source, startingAt: "static void reader_handle_line") else {
            XCTFail("找不到 reader_handle_line")
            return
        }
        Self.assertOrder(in: reader, [
            "pthread_mutex_lock(&g_queue_mutex);",
            "g_cancel_target_id = g_current_cmd;",
            "g_cancel_requested = 1;",
            "g_precancel_id = target;",
            "pthread_mutex_unlock(&g_queue_mutex);",
        ])
    }

    /// 取 marker 处第一个 `{` 起大括号配平的整块（含
    /// marker）。守护进程源码相关函数字符串里无大括号，
    /// 配平计数即真实函数作用域。
    private static func bracedBlock(
        in source: String, startingAt marker: String
    ) -> String? {
        guard let markerRange = source.range(of: marker),
              let open = source[markerRange.upperBound...]
                .firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < source.endIndex {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" {
                depth -= 1
                if depth == 0 {
                    return String(source[markerRange.lowerBound...index])
                }
            }
            index = source.index(after: index)
        }
        return nil
    }

    /// 断言各子串在文本中按给定顺序出现。
    private static func assertOrder(
        in text: String, _ parts: [String],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        var cursor = text.startIndex
        for part in parts {
            guard let range = text.range(
                of: part, range: cursor..<text.endIndex) else {
                XCTFail("缺少或顺序不对：\(part)", file: file, line: line)
                return
            }
            cursor = range.upperBound
        }
    }

    /// 预编译助手 C 源码（Helpers/ 下，构建时编译进 App）。
    static func helperSource(_ name: String) -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Helpers/\(name)")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }
}
