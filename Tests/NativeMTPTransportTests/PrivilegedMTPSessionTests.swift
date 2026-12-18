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
        XCTAssertFalse(script.contains("\"; system("))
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
        XCTAssertTrue(script.contains("指定存储 %u 不存在"))
        // 指定存储找不到的报错必须出现在自动判定 5: 之前，
        // 且报错后 return，不回退自动存储。
        let errorPos = script.range(of: "指定存储 %u 不存在")!.lowerBound
        let autoPos = script.range(of: "strncmp(desc, \"5:\"")!.lowerBound
        XCTAssertTrue(errorPos < autoPos)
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
