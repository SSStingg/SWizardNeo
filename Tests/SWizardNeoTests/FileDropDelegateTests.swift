import XCTest
import SwiftUI
@testable import SWizardNeo

final class FileDropDelegateTests: XCTestCase {

    /// 同卷拖拽访达提出「移动」，代理必须按拷贝接受，
    /// 否则拖过去没高亮没反应（Hekate SD 卡卷内拖文件）。
    func testProposalAcceptsAsCopyWhenEnabled() {
        XCTAssertEqual(FileURLDropDelegate.proposal(enabled: true).operation,
                       .copy)
    }

    func testProposalForbiddenWhenDisabled() {
        XCTAssertEqual(FileURLDropDelegate.proposal(enabled: false).operation,
                       .forbidden)
    }

    /// 单一拖放目标靠落点坐标认文件夹行：命中行内返回键，
    /// 空白区返回 nil（传当前目录）。
    func testRowKeyHitTesting() {
        let frames = [
            "atmosphere": CGRect(x: 6, y: 4, width: 600, height: 44),
            "bootloader": CGRect(x: 6, y: 51, width: 600, height: 44),
        ]
        XCTAssertEqual(
            FileURLDropDelegate.rowKey(at: CGPoint(x: 100, y: 20),
                                       frames: frames),
            "atmosphere")
        XCTAssertEqual(
            FileURLDropDelegate.rowKey(at: CGPoint(x: 100, y: 70),
                                       frames: frames),
            "bootloader")
        XCTAssertNil(
            FileURLDropDelegate.rowKey(at: CGPoint(x: 100, y: 400),
                                       frames: frames))
        XCTAssertNil(
            FileURLDropDelegate.rowKey(at: CGPoint(x: 100, y: 20),
                                       frames: [:]))
    }

    /// 拖拽剪贴板 public.file-url 数据两种形态都认，
    /// 非文件 URL 拒绝（拖放不再走 loadObject 异步承诺）。
    func testParseFileURLData() {
        let url = URL(fileURLWithPath: "/tmp/untitled.txt")
        XCTAssertEqual(
            FileURLDropDelegate.parseFileURLData(
                url.dataRepresentation)?.path,
            "/tmp/untitled.txt")
        XCTAssertEqual(
            FileURLDropDelegate.parseFileURLData(
                Data("file:///tmp/a%20b.txt".utf8))?.path,
            "/tmp/a b.txt")
        XCTAssertNil(FileURLDropDelegate.parseFileURLData(
            Data("https://example.com/x".utf8)))
        XCTAssertNil(FileURLDropDelegate.parseFileURLData(Data()))
    }

    func testCopyProgressBoxAccumulates() {
        let box = CopyProgressBox()
        box.add(100)
        box.add(23)
        XCTAssertEqual(box.total, 123)
    }
}
