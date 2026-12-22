import XCTest
@testable import DBIProtocol

final class ExitCommandHandlerTests: XCTestCase {

    func testExitCommandSendsResponseAndReturnsExit() async throws {
        let transport = MockTransport()
        let fileServer = MockFileServer()
        let header = DBIHeader(commandType: .request, commandID: .exit, dataSize: 0)
        transport.primeForDirectHandler(header)

        let handler = ExitCommandHandler()
        let result = try await handler.handle(
            header: header,
            transport: transport,
            fileServer: fileServer,
            delegate: nil
        )

        XCTAssertEqual(result, .exit)
        XCTAssertEqual(transport.writtenData.count, 1)

        let response = try transport.writtenHeader(at: 0)
        XCTAssertEqual(response.commandType, .response)
        XCTAssertEqual(response.commandID, .exit)
        XCTAssertEqual(response.dataSize, 0)
    }

    func testExitAckWriteFailureStillReturnsExit() async throws {
        // Switch 已决定退出，ACK 写失败不能把正常结束翻成错误
        let transport = WriteFailingTransport()
        let header = DBIHeader(commandType: .request, commandID: .exit, dataSize: 0)
        let result = try await ExitCommandHandler().handle(
            header: header, transport: transport,
            fileServer: MockFileServer(), delegate: nil)
        XCTAssertEqual(result, .exit)
    }

    func testExitCommandIDIsCorrect() {
        let handler = ExitCommandHandler()
        XCTAssertEqual(handler.commandID, .exit)
    }
}

private final class WriteFailingTransport: TransportProtocol, @unchecked Sendable {
    func connect() async throws {}
    func disconnect() async throws {}
    func read(maxLength: Int) async throws -> Data { Data() }
    func write(_ data: Data) async throws { throw MockTransportError.noMoreData }
}
