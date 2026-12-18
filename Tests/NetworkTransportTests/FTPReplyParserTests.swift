import XCTest
@testable import NetworkTransport

final class FTPReplyParserTests: XCTestCase {

    // 真实 FTP 应答样本（DBI / 通用 FTP 服务器格式）
    func testParsesFinalReplyLine() {
        let parsed = FTPReplyParser.parseLine("220 DBI FTP server ready")
        XCTAssertEqual(parsed?.code, 220)
        XCTAssertEqual(parsed?.isFinal, true)
    }

    func testParsesMultilineReplyLine() {
        let parsed = FTPReplyParser.parseLine("220-Welcome to DBI")
        XCTAssertEqual(parsed?.code, 220)
        XCTAssertEqual(parsed?.isFinal, false)
    }

    func testParsesBareCodeLine() {
        let parsed = FTPReplyParser.parseLine("226")
        XCTAssertEqual(parsed?.code, 226)
        XCTAssertEqual(parsed?.isFinal, true)
    }

    func testRejectsNonReplyLine() {
        XCTAssertNil(FTPReplyParser.parseLine("Welcome"))
        XCTAssertNil(FTPReplyParser.parseLine(""))
        XCTAssertNil(FTPReplyParser.parseLine("22x ready"))
    }

    func testParsesPassiveAddress() {
        // 192.168.1.170:5000 -> 5000 = 19*256+136
        let address = FTPReplyParser.parsePassiveAddress(
            "227 Entering Passive Mode (192,168,1,170,19,136).")
        XCTAssertEqual(address?.host, "192.168.1.170")
        XCTAssertEqual(address?.port, 5000)
    }

    func testParsesPassiveAddressWithSpaces() {
        let address = FTPReplyParser.parsePassiveAddress(
            "227 Entering Passive Mode (10, 0, 0, 1, 195, 80)")
        XCTAssertEqual(address?.host, "10.0.0.1")
        XCTAssertEqual(address?.port, 50000)
    }

    func testRejectsInvalidPassiveAddress() {
        XCTAssertNil(FTPReplyParser.parsePassiveAddress("227 no address here"))
        XCTAssertNil(FTPReplyParser.parsePassiveAddress(
            "227 Entering Passive Mode (999,168,1,170,19,136)"))
        XCTAssertNil(FTPReplyParser.parsePassiveAddress(
            "227 Entering Passive Mode (192,168,1,170,0,0)"))
    }
}
