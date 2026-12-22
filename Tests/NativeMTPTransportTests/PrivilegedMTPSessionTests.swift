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
        let script = PrivilegedMTPSession.buildScript(
            vendorID: 0x057E, productID: 0x201D,
            files: [.init(path: "/tmp/game.nsp", name: "game.nsp", size: 100)])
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
        let script = PrivilegedMTPSession.buildScript(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: []
        )

        XCTAssertTrue(script.contains("#include <libmtp.h>"), "Should include libmtp header")
        XCTAssertTrue(script.contains("int main()"), "Should have main function")
        XCTAssertTrue(script.contains("LIBMTP_Init()"), "Should initialize libmtp")
        XCTAssertTrue(script.contains("LIBMTP_Send_File_From_File"), "Should use libmtp's proven send function")
    }

    func testScriptIncludesFilePaths() {
        let files = [
            PrivilegedMTPSession.FileToInstall(path: "/tmp/game1.nsp", name: "game1.nsp", size: 1000),
            PrivilegedMTPSession.FileToInstall(path: "/tmp/game2.xci", name: "game2.xci", size: 2000),
        ]

        let script = PrivilegedMTPSession.buildScript(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: files
        )

        XCTAssertTrue(script.contains("game1.nsp"))
        XCTAssertTrue(script.contains("game2.xci"))
        XCTAssertTrue(script.contains("/tmp/game1.nsp"))
    }

    func testScriptWithEmptyFilesCompiles() {
        let script = PrivilegedMTPSession.buildScript(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: []
        )

        XCTAssertTrue(script.contains("int file_count = 0"))
    }

    func testScriptUsesHasSuffixForInstallMatch() {
        let script = PrivilegedMTPSession.buildScript(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: []
        )

        // C code should match storage names ending with "install"
        XCTAssertTrue(script.contains("strcasecmp") || script.contains("install"),
                       "Should search for install storage by name")
    }

    func testScriptHandlesStorageOverride() {
        let script = PrivilegedMTPSession.buildScript(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: [],
            targetStorageID: 65541
        )

        XCTAssertTrue(script.contains("65541"))
        XCTAssertTrue(script.contains("has_override = 1"))
    }

    func testScriptWithoutOverride() {
        let script = PrivilegedMTPSession.buildScript(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: [],
            targetStorageID: nil
        )

        XCTAssertTrue(script.contains("has_override = 0"))
    }

    func testScriptSetsParentIDToRoot() {
        let script = PrivilegedMTPSession.buildScript(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: [PrivilegedMTPSession.FileToInstall(path: "/tmp/t.nsp", name: "t.nsp", size: 100)]
        )

        // parent_id must be 0xFFFFFFFF (root of install storage), not 0
        XCTAssertTrue(script.contains("0xFFFFFFFF"), "parent_id must be root (0xFFFFFFFF)")
        XCTAssertFalse(script.contains("parent_id = 0;"), "parent_id must NOT be 0")
    }

    func testScriptDetachesKernelDriverBeforeLibmtp() {
        let script = PrivilegedMTPSession.buildScript(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: []
        )

        // Must detach kernel driver with libusb before libmtp opens
        XCTAssertTrue(script.contains("libusb_set_auto_detach_kernel_driver"))
        XCTAssertTrue(script.contains("libusb_detach_kernel_driver"))

        // libusb detach must come BEFORE LIBMTP_Init
        let detachPos = script.range(of: "libusb_detach_kernel_driver")!.lowerBound
        let initPos = script.range(of: "LIBMTP_Init")!.lowerBound
        XCTAssertTrue(detachPos < initPos, "Kernel driver detach must happen before libmtp init")
    }

    func testScriptUsesLibmtpNotIOUSBHost() {
        let script = PrivilegedMTPSession.buildScript(
            vendorID: NintendoSwitchUSB.vendorID,
            productID: NintendoSwitchUSB.mtpProductID,
            files: []
        )

        XCTAssertTrue(script.contains("LIBMTP_"), "Should use libmtp (proven reference implementation)")
        XCTAssertFalse(script.contains("IOUSBHost"), "Should NOT use IOUSBHost (broken pipe issue)")
    }
    // MARK: - 取消 / 转义 / 选设备 / 指定存储回归

    func testScriptEscapesFileNameAgainstCInjection() {
        let evil = "\"; system(\"touch /tmp/pwned\");//.nsp"
        let script = PrivilegedMTPSession.buildScript(
            vendorID: 0x057E, productID: 0x201D,
            files: [.init(path: "/tmp/\\evil\npath.nsp", name: evil, size: 1)])
        // 原始注入串不得原样出现在 C 源码里，引号必须被转义。
        XCTAssertTrue(script.contains("\\\"; system(\\\"touch /tmp/pwned\\\");//.nsp"))
        XCTAssertFalse(script.contains("/tmp/\\evil\npath"))
    }

    func testCStringLiteralEscapesControlAndNonASCII() {
        XCTAssertEqual(PrivilegedMTPSession.cStringLiteral("a\"b\\c"),
                       "\"a\\\"b\\\\c\"")
        // 换行与中文走八进制，字节原样保留不破字符串。
        let literal = PrivilegedMTPSession.cStringLiteral("x\ny")
        XCTAssertEqual(literal, "\"x\\012y\"")
        XCTAssertFalse(PrivilegedMTPSession.cStringLiteral("游戏.nsp")
            .contains("游戏"))
    }

    func testStagedFileNameIsUUID() {
        let a = PrivilegedMTPSession.stagedFileName()
        let b = PrivilegedMTPSession.stagedFileName()
        XCTAssertNotNil(UUID(uuidString: a))
        XCTAssertNotEqual(a, b)
    }

    func testScriptSelectsDeviceByVendorAndProductID() {
        let script = PrivilegedMTPSession.buildScript(
            vendorID: 0x1234, productID: 0xABCD, files: [])
        XCTAssertTrue(script.contains("0x1234"))
        XCTAssertTrue(script.contains("0xABCD"))
        XCTAssertTrue(script.contains("device_entry.vendor_id == g_vendor_id"))
        XCTAssertTrue(script.contains("device_entry.product_id == g_product_id"))
        XCTAssertFalse(script.contains("&rawdevs[0]"),
                       "不得无条件开第一个 MTP 设备")
    }

    func testScriptSpecifiedStorageMissingErrorsWithoutFallback() {
        let script = PrivilegedMTPSession.buildScript(
            vendorID: 0x057E, productID: 0x201D, files: [],
            targetStorageID: 65541)
        XCTAssertTrue(script.contains("has_override = 1"))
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
        let script = PrivilegedMTPSession.buildScript(
            vendorID: 0x057E, productID: 0x201D,
            files: [.init(path: "/tmp/g.nsp", name: "g.nsp", size: 1)],
            cancelFilePath: "/tmp/swizardneo_cancel_test")
        XCTAssertTrue(script.contains("/tmp/swizardneo_cancel_test"))
        XCTAssertTrue(script.contains("if (cancel_requested()) return 1;"),
                      "进度回调查到取消标志必须中止传输")
        XCTAssertTrue(script.contains("cancel_watchdog"),
                      "无进度回调的阻塞点靠看门狗强退 helper")
        XCTAssertTrue(script.contains("_exit(70)"))
    }
}
