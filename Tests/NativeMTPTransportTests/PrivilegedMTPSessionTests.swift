import XCTest
@testable import NativeMTPTransport
import DBIProtocol

final class PrivilegedMTPSessionTests: XCTestCase {

    // MARK: - Output parsing

    func testParsesProgressLine() {
        let line = "PROGRESS:game.nsp:5242880:10485760"
        let parsed = PrivilegedMTPOutput.parse(line)

        if case .progress(let fileName, let sent, let total) = parsed {
            XCTAssertEqual(fileName, "game.nsp")
            XCTAssertEqual(sent, 5_242_880)
            XCTAssertEqual(total, 10_485_760)
        } else {
            XCTFail("Expected .progress, got \(parsed)")
        }
    }

    func testParsesProgressLineWithColonInFileName() {
        let parsed = PrivilegedMTPOutput.parse("PROGRESS:game:v1.nsp:100:200")
        if case .progress(let fileName, let sent, let total) = parsed {
            XCTAssertEqual(fileName, "game:v1.nsp")
            XCTAssertEqual(sent, 100)
            XCTAssertEqual(total, 200)
        } else {
            XCTFail("Expected .progress, got \(parsed)")
        }
    }

    func testScriptReportsProgressDuringTransfer() {
        let script = Self.helperSource("mtp-install.c")
        XCTAssertTrue(script.contains("progress_callback"))
        XCTAssertFalse(script.contains("NULL, // progress callback"))
    }

    func testParsesOKLine() {
        let parsed = PrivilegedMTPOutput.parse("OK")
        XCTAssertEqual(parsed, .success)
    }

    func testParsesErrorLine() {
        let parsed = PrivilegedMTPOutput.parse("ERROR:Device disconnected")
        if case .error(let msg) = parsed {
            XCTAssertEqual(msg, "Device disconnected")
        } else {
            XCTFail("Expected .error")
        }
    }

    func testParsesLogLine() {
        let parsed = PrivilegedMTPOutput.parse("LOG:Opening session...")
        if case .log(let msg) = parsed {
            XCTAssertEqual(msg, "Opening session...")
        } else {
            XCTFail("Expected .log")
        }
    }

    func testParsesUnknownLineAsLog() {
        let parsed = PrivilegedMTPOutput.parse("some random output")
        if case .log(let msg) = parsed {
            XCTAssertEqual(msg, "some random output")
        } else {
            XCTFail("Expected .log for unknown format")
        }
    }

    // MARK: - C script generation

    func testScriptIsValidCProgram() {
        let script = Self.helperSource("mtp-install.c")

        XCTAssertTrue(script.contains("#include <libmtp.h>"), "Should include libmtp header")
        XCTAssertTrue(script.contains("int main(int argc"), "Should have main function")
        XCTAssertTrue(script.contains("LIBMTP_Init()"), "Should initialize libmtp")
        XCTAssertTrue(script.contains("LIBMTP_Send_File_From_File"), "Should use libmtp's proven send function")
    }

    func testScriptIncludesFilePaths() {
        let files = [
            PrivilegedMTPSession.FileToInstall(path: "/tmp/game1.nsp", name: "game1.nsp", size: 1000),
            PrivilegedMTPSession.FileToInstall(path: "/tmp/game2.xci", name: "game2.xci", size: 2000),
        ]

        let script = PrivilegedMTPSession.buildManifest(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: files
        )

        XCTAssertTrue(script.contains("game1.nsp"))
        XCTAssertTrue(script.contains("game2.xci"))
        XCTAssertTrue(script.contains("/tmp/game1.nsp"))
    }

    func testScriptWithEmptyFilesCompiles() {
        let script = PrivilegedMTPSession.buildManifest(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: []
        )

        XCTAssertEqual(script, "057e 201d 0 0\n\n", "空清单只有表头与空取消路径两行")
    }

    func testScriptUsesHasSuffixForInstallMatch() {
        let script = Self.helperSource("mtp-install.c")

        // C code should match storage names ending with "install"
        XCTAssertTrue(script.contains("strcasecmp") || script.contains("install"),
                       "Should search for install storage by name")
    }

    func testScriptHandlesStorageOverride() {
        let script = PrivilegedMTPSession.buildManifest(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: [],
            targetStorageID: 65541
        )

        XCTAssertTrue(script.contains("65541"))
        XCTAssertTrue(script.hasPrefix("057e 201d 65541 1\n"))
    }

    func testScriptWithoutOverride() {
        let script = PrivilegedMTPSession.buildManifest(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: [],
            targetStorageID: nil
        )

        XCTAssertTrue(script.hasPrefix("057e 201d 0 0\n"))
    }

    func testScriptSetsParentIDToRoot() {
        let script = Self.helperSource("mtp-install.c")

        // parent_id must be 0xFFFFFFFF (root of install storage), not 0
        XCTAssertTrue(script.contains("0xFFFFFFFF"), "parent_id must be root (0xFFFFFFFF)")
        XCTAssertFalse(script.contains("parent_id = 0;"), "parent_id must NOT be 0")
    }

    func testScriptDetachesKernelDriverBeforeLibmtp() {
        let script = Self.helperSource("mtp-install.c")

        // Must detach kernel driver with libusb before libmtp opens
        XCTAssertTrue(script.contains("libusb_set_auto_detach_kernel_driver"))
        XCTAssertTrue(script.contains("libusb_detach_kernel_driver"))

        // libusb detach must come BEFORE LIBMTP_Init
        let detachPos = script.range(of: "libusb_detach_kernel_driver")!.lowerBound
        let initPos = script.range(of: "LIBMTP_Init")!.lowerBound
        XCTAssertTrue(detachPos < initPos, "Kernel driver detach must happen before libmtp init")
    }

    func testScriptUsesLibmtpNotIOUSBHost() {
        let script = Self.helperSource("mtp-install.c")

        XCTAssertTrue(script.contains("LIBMTP_"), "Should use libmtp (proven reference implementation)")
        XCTAssertFalse(script.contains("IOUSBHost"), "Should NOT use IOUSBHost (broken pipe issue)")
    }
    // MARK: - 取消 / 转义 / 选设备 / 指定存储回归

    func testManifestCarriesFileNameVerbatim() {
        // 参数走清单文件不拼 C 源码：引号/反斜杠原样进清单，
        // 无注入面。控制字符（含 TAB/换行）入口已拒绝。
        let evil = "\"; system(\"touch /tmp/pwned\");//.nsp"
        let manifest = PrivilegedMTPSession.buildManifest(
            vendorID: 0x057E, productID: 0x201D,
            files: [.init(path: "/tmp/staged1", name: evil, size: 1)])
        XCTAssertTrue(manifest.contains("1\t/tmp/staged1\t\(evil)"))
    }

    func testManifestHeaderAndCancelPath() {
        let manifest = PrivilegedMTPSession.buildManifest(
            vendorID: 0x057E, productID: 0x201D,
            files: [.init(path: "/tmp/游戏.nsp", name: "游戏.nsp", size: 42)],
            cancelFilePath: "/tmp/cancel")
        XCTAssertEqual(manifest,
                       "057e 201d 0 0\n/tmp/cancel\n42\t/tmp/游戏.nsp\t游戏.nsp\n")
    }

    func testStagedFileNameIsUUID() {
        let a = PrivilegedMTPSession.stagedFileName()
        let b = PrivilegedMTPSession.stagedFileName()
        XCTAssertNotNil(UUID(uuidString: a))
        XCTAssertNotEqual(a, b)
    }

    func testScriptSelectsDeviceByVendorAndProductID() {
        let manifest = PrivilegedMTPSession.buildManifest(
            vendorID: 0x1234, productID: 0xABCD, files: [])
        XCTAssertTrue(manifest.hasPrefix("1234 abcd "))
        let script = Self.helperSource("mtp-install.c")
        XCTAssertTrue(script.contains("device_entry.vendor_id == g_vendor_id"))
        XCTAssertTrue(script.contains("device_entry.product_id == g_product_id"))
        XCTAssertFalse(script.contains("&rawdevs[0]"),
                       "不得无条件开第一个 MTP 设备")
    }

    func testScriptSpecifiedStorageMissingErrorsWithoutFallback() {
        let script = Self.helperSource("mtp-install.c")
        let manifest = PrivilegedMTPSession.buildManifest(
            vendorID: 0x057E, productID: 0x201D, files: [],
            targetStorageID: 65541)
        XCTAssertTrue(manifest.hasPrefix("057e 201d 65541 1\n"))
        XCTAssertTrue(script.contains("指定存储 %u 不存在"))

        // 不能只比字符串先后（08-1）：删掉报错后的 return、
        // 继续回退自动选盘，位置关系照样成立。必须按大括
        // 号作用域验控制流：override 块内「找不到」子块里
        // 报错后紧跟释放设备 + return 1，自动判定 5:/6:
        // 只能在 override 块之外、且被 !install_storage
        // 守卫——指定了却没找到时根本走不到自动选盘。
        guard let overrideBlock = Self.bracedBlock(
            in: script, startingAt: "if (has_override)") else {
            XCTFail("找不到 has_override 块")
            return
        }
        guard let missingBlock = Self.bracedBlock(
            in: overrideBlock, startingAt: "if (!install_storage)") else {
            XCTFail("override 块内找不到 if (!install_storage) 子块")
            return
        }
        // 子块内顺序：报错 → 释放设备 → return 1。
        Self.assertOrder(
            in: missingBlock,
            ["指定存储 %u 不存在",
             "LIBMTP_Release_Device(device);",
             "return 1;"])
        // override 块内不许出现自动判定/回退赋值。
        XCTAssertFalse(overrideBlock.contains("strncmp(desc,"),
                       "override 块内不得做 5:/6: 自动判定")
        XCTAssertFalse(overrideBlock.contains("fallback_storage"),
                       "override 块内不得回退到 fallback 存储")
        XCTAssertFalse(overrideBlock.contains("install_storage = fallback"),
                       "指定存储找不到不得赋 fallback 继续装")

        // 自动选盘在 override 块之后，且整段被
        // if (!install_storage) 守卫：override 找到时跳过，
        // 没找到时已在上面 return，两种情况都不会误装。
        let overrideEnd = script.range(of: overrideBlock)!.upperBound
        let autoPos = script.range(of: "strncmp(desc, \"5:\"")!.lowerBound
        XCTAssertTrue(overrideEnd <= autoPos,
                      "自动判定必须在 override 块之外")
        let afterOverride = String(script[overrideEnd...])
        guard let autoBlock = Self.bracedBlock(
            in: afterOverride, startingAt: "if (!install_storage)") else {
            XCTFail("找不到自动选盘的 if (!install_storage) 守卫块")
            return
        }
        XCTAssertTrue(autoBlock.contains("strncmp(desc, \"5:\""))
        XCTAssertTrue(autoBlock.contains("strncmp(desc, \"6:\""))
    }

    /// 取 marker 处第一个 `{` 起大括号配平的整块（含
    /// marker）。生成脚本该段字符串/注释里无大括号，
    /// 配平计数即真实作用域。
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

    func testScriptProgressCallbackAbortsOnCancel() {
        let manifest = PrivilegedMTPSession.buildManifest(
            vendorID: 0x057E, productID: 0x201D,
            files: [.init(path: "/tmp/g.nsp", name: "g.nsp", size: 1)],
            cancelFilePath: "/tmp/swizardneo_cancel_test")
        XCTAssertTrue(manifest.contains("/tmp/swizardneo_cancel_test"))
        let script = Self.helperSource("mtp-install.c")
        XCTAssertTrue(script.contains("if (cancel_requested()) return 1;"),
                      "进度回调查到取消标志必须中止传输")
        XCTAssertTrue(script.contains("cancel_watchdog"),
                      "无进度回调的阻塞点靠看门狗强退 helper")
        XCTAssertTrue(script.contains("_exit(70)"))
    }

    // MARK: - 权限 / 僵尸回收 / 清单校验回归

    func testPrivateDirectoryIs0700() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swizardneo_test_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try PrivilegedMTPSession.createPrivateDirectory(at: dir)
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(mode, 0o700)
    }

    func testReapProcessKillsAndReapsOnTimeout() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        await PrivilegedMTPSession.reapProcess(process, timeout: 0.2)
        XCTAssertFalse(process.isRunning, "超时必须杀掉并回收，不留僵尸")
    }

    func testReapProcessSigkillsTermIgnoringProcess() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; exec sleep 30"]
        try process.run()
        // 给 sh 时间装好 trap，否则 SIGTERM 先到测不到 SIGKILL 路径
        try await Task.sleep(for: .milliseconds(300))
        await PrivilegedMTPSession.reapProcess(process, timeout: 0.2)
        XCTAssertFalse(process.isRunning, "不理 SIGTERM 的进程必须 SIGKILL 回收")
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
    }

    func testHelperValidatesManifestSizeAgainstStagedFile() {
        let script = Self.helperSource("mtp-install.c")
        XCTAssertTrue(script.contains("parse_size_strict"),
                      "size 必须严格解析（查 end/errno）")
        XCTAssertTrue(script.contains("errno == ERANGE"))
        XCTAssertTrue(script.contains("staged_file_matches"),
                      "声明 size 必须与暂存文件实际大小复核")
        XCTAssertTrue(script.contains("lstat("),
                      "复核不跟随符号链接")
        XCTAssertFalse(script.contains("strtoull(line, NULL"),
                       "不得无校验 strtoull 清单 size")
        // 全量校验在打开设备之前：load_manifest 先于 libusb 打开
        let loadPos = script.range(of: "load_manifest(argv[1]")!.lowerBound
        let openPos = script.range(of: "libusb_detach_kernel_driver")!.lowerBound
        XCTAssertTrue(loadPos < openPos)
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
