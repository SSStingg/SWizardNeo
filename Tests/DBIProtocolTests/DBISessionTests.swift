import XCTest
@testable import DBIProtocol

final class DBISessionTests: XCTestCase {

    /// Scripts a complete DBI conversation: LIST → FILE_RANGE → EXIT
    /// Verifies the exact protocol sequence including ACKs.
    func testFullInstallationConversation() async throws {
        let transport = MockTransport()
        let fileServer = MockFileServer()
        let fileContent = Data(repeating: 0xAB, count: 256)
        fileServer.register(name: "game.nsp", content: fileContent)

        let fileName = "game.nsp"
        let fileNameData = Data(fileName.utf8)

        // 1. Switch sends CMD_LIST request
        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .list, dataSize: 0))
        // 2. Switch ACKs our LIST response
        transport.queueReadHeader(DBIHeader(commandType: .ack, commandID: .list, dataSize: 0))

        // 3. Switch sends CMD_FILE_RANGE request
        var rangePayload = Data()
        rangePayload.appendLittleEndian(UInt32(256))
        rangePayload.appendLittleEndian(UInt64(0))
        rangePayload.appendLittleEndian(UInt32(fileNameData.count))
        rangePayload.append(fileNameData)

        transport.queueReadHeader(DBIHeader(
            commandType: .request,
            commandID: .fileRange,
            dataSize: UInt32(rangePayload.count)
        ))
        // 4. After our ACK, Switch sends the payload
        transport.queueRead(rangePayload)
        // 5. Switch ACKs our FILE_RANGE response
        transport.queueReadHeader(DBIHeader(commandType: .ack, commandID: .fileRange, dataSize: 0))

        // 6. Switch sends CMD_EXIT
        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .exit, dataSize: 0))

        let session = DBISession()
        try await session.run(transport: transport, fileServer: fileServer)

        // Write 0: LIST response header
        let listResponse = try transport.writtenHeader(at: 0)
        XCTAssertEqual(listResponse.commandType, .response)
        XCTAssertEqual(listResponse.commandID, .list)

        // Write 1: file list bytes (with trailing newline)
        let fileList = String(data: transport.writtenData[1], encoding: .utf8)
        XCTAssertEqual(fileList, "game.nsp\n")

        // Write 2: FILE_RANGE ACK header
        let rangeAck = try transport.writtenHeader(at: 2)
        XCTAssertEqual(rangeAck.commandType, .ack)
        XCTAssertEqual(rangeAck.commandID, .fileRange)

        // Write 3: FILE_RANGE response header
        let rangeResponse = try transport.writtenHeader(at: 3)
        XCTAssertEqual(rangeResponse.commandType, .response)
        XCTAssertEqual(rangeResponse.commandID, .fileRange)
        XCTAssertEqual(rangeResponse.dataSize, 256)

        // Write 4: file data
        XCTAssertEqual(transport.writtenData[4], fileContent)

        // Write 5: EXIT response header
        let exitResponse = try transport.writtenHeader(at: 5)
        XCTAssertEqual(exitResponse.commandType, .response)
        XCTAssertEqual(exitResponse.commandID, .exit)
        // 读写交错全程合规：payload 在 ACK 后、ACK 在
        // RESPONSE 头后发放，先读后写的回归会在 mock
        // 门控处直接抛 protocolViolation（08-2）。
        XCTAssertTrue(transport.protocolViolations.isEmpty,
                      "\(transport.protocolViolations)")
    }

    func testSessionStopsOnExit() async throws {
        let transport = MockTransport()
        let fileServer = MockFileServer()

        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .exit, dataSize: 0))

        let session = DBISession()
        try await session.run(transport: transport, fileServer: fileServer)

        XCTAssertEqual(transport.writtenData.count, 1)
    }

    func testSessionDelegateReceivesLogMessages() async throws {
        let transport = MockTransport()
        let fileServer = MockFileServer()
        let delegate = MockSessionDelegate()

        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .exit, dataSize: 0))

        let session = DBISession()
        session.delegate = delegate
        try await session.run(transport: transport, fileServer: fileServer)

        // Should have logged: "DBI session started", "Received exit (request)", "DBI session ended"
        XCTAssertTrue(delegate.logMessages.contains(where: { $0.contains("会话已开始") }))
        XCTAssertTrue(delegate.logMessages.contains(where: { $0.contains("会话已结束") }))
        XCTAssertTrue(delegate.exitReceived)
    }

    func testSessionDelegateReceivesProgressOnFileRange() async throws {
        let transport = MockTransport()
        let fileServer = MockFileServer()
        let delegate = MockSessionDelegate()
        fileServer.register(name: "game.nsp", content: Data(repeating: 0x00, count: 1024))

        let fileName = "game.nsp"
        let fileNameData = Data(fileName.utf8)

        // LIST
        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .list, dataSize: 0))
        transport.queueReadHeader(DBIHeader(commandType: .ack, commandID: .list, dataSize: 0))

        // FILE_RANGE: 512 bytes at offset 0
        var payload1 = Data()
        payload1.appendLittleEndian(UInt32(512))
        payload1.appendLittleEndian(UInt64(0))
        payload1.appendLittleEndian(UInt32(fileNameData.count))
        payload1.append(fileNameData)
        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .fileRange, dataSize: UInt32(payload1.count)))
        transport.queueRead(payload1)
        transport.queueReadHeader(DBIHeader(commandType: .ack, commandID: .fileRange, dataSize: 0))

        // FILE_RANGE: 512 bytes at offset 512
        var payload2 = Data()
        payload2.appendLittleEndian(UInt32(512))
        payload2.appendLittleEndian(UInt64(512))
        payload2.appendLittleEndian(UInt32(fileNameData.count))
        payload2.append(fileNameData)
        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .fileRange, dataSize: UInt32(payload2.count)))
        transport.queueRead(payload2)
        transport.queueReadHeader(DBIHeader(commandType: .ack, commandID: .fileRange, dataSize: 0))

        // EXIT
        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .exit, dataSize: 0))

        let session = DBISession()
        session.delegate = delegate
        try await session.run(transport: transport, fileServer: fileServer)

        // Delegate should have received 2 file chunk events
        XCTAssertEqual(delegate.fileChunkEvents.count, 2)

        // First chunk: 512 bytes at offset 0 → totalOffset = 512
        XCTAssertEqual(delegate.fileChunkEvents[0].fileName, "game.nsp")
        XCTAssertEqual(delegate.fileChunkEvents[0].bytesInChunk, 512)
        XCTAssertEqual(delegate.fileChunkEvents[0].totalOffset, 512)

        // Second chunk: 512 bytes at offset 512 → totalOffset = 1024
        XCTAssertEqual(delegate.fileChunkEvents[1].fileName, "game.nsp")
        XCTAssertEqual(delegate.fileChunkEvents[1].bytesInChunk, 512)
        XCTAssertEqual(delegate.fileChunkEvents[1].totalOffset, 1024)
    }

    func testSessionLogLevelsAreCorrect() async throws {
        let transport = MockTransport()
        let fileServer = MockFileServer()
        let delegate = MockSessionDelegate()

        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .exit, dataSize: 0))

        let session = DBISession()
        session.delegate = delegate
        try await session.run(transport: transport, fileServer: fileServer)

        // "会话已开始" and "会话已结束" should be .info
        let startEvent = delegate.logEvents.first(where: { $0.message.contains("会话已开始") })
        XCTAssertEqual(startEvent?.level, .info)

        let endEvent = delegate.logEvents.first(where: { $0.message.contains("会话已结束") })
        XCTAssertEqual(endEvent?.level, .info)

        // "Received exit" should be .debug
        let commandEvent = delegate.logEvents.first(where: { $0.message.contains("收到命令") })
        XCTAssertEqual(commandEvent?.level, .debug)
    }

    // MARK: - Idle Switch (user still browsing / Switch busy between commands)

    func testSessionKeepsWaitingWhileSwitchIsIdleBetweenCommands() async throws {
        let transport = MockTransport()
        let fileServer = MockFileServer()
        let delegate = MockSessionDelegate()
        fileServer.register(name: "game.nsp", content: Data(repeating: 0x00, count: 16))

        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .list, dataSize: 0))
        transport.queueReadHeader(DBIHeader(commandType: .ack, commandID: .list, dataSize: 0))
        // User takes a while to pick a file on the Switch
        transport.queueReadTimeouts(5)
        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .exit, dataSize: 0))

        let session = DBISession()
        session.delegate = delegate
        try await session.run(transport: transport, fileServer: fileServer)

        XCTAssertTrue(delegate.exitReceived)
    }

    func testSessionLogsWaitingOnceWhileSwitchIsIdle() async throws {
        let transport = MockTransport()
        let fileServer = MockFileServer()
        let delegate = MockSessionDelegate()

        transport.queueReadTimeouts(3)
        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .exit, dataSize: 0))

        let session = DBISession()
        session.delegate = delegate
        try await session.run(transport: transport, fileServer: fileServer)

        let waitingLogs = delegate.logEvents.filter { $0.message.contains("等待 Switch") }
        XCTAssertEqual(waitingLogs.count, 1)
        XCTAssertEqual(waitingLogs.first?.level, .info)
    }

    func testTimeoutInsideACommandStillFails() async throws {
        let transport = MockTransport()
        let fileServer = MockFileServer()

        // LIST request arrives, but the Switch never ACKs our response
        transport.queueReadHeader(DBIHeader(commandType: .request, commandID: .list, dataSize: 0))
        transport.queueReadTimeouts(1)

        let session = DBISession()
        do {
            try await session.run(transport: transport, fileServer: fileServer)
            XCTFail("Should have thrown")
        } catch is MockTimeoutError {
            // expected: mid-command timeouts are real failures
        }
    }

    func testCancellingWhileSwitchIsIdleEndsSession() async throws {
        let transport = MockTransport()
        transport.idleForeverWhenExhausted = true
        let fileServer = MockFileServer()
        let session = DBISession()

        let task = Task { try await session.run(transport: transport, fileServer: fileServer) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()

        do {
            try await task.value
            XCTFail("Should have thrown")
        } catch is CancellationError {
            // expected
        }
    }

    func testInactivityLimitFailsInsteadOfWaitingForever() async throws {
        // 重连后 Switch 一直不发命令：超过不活动时限判失败
        let transport = MockTransport()
        transport.idleForeverWhenExhausted = true
        let session = DBISession()
        do {
            try await session.run(
                transport: transport, fileServer: MockFileServer(),
                inactivityLimit: .milliseconds(50))
            XCTFail("Should have thrown")
        } catch let error as DBIError {
            XCTAssertEqual(error, .inactivityTimeout)
        }
    }

    func testRepeatedFileRangeCommandsLogCoalesced() async throws {
        // fileRange 一秒几十条：逐条记日志刷屏，连续同命令合并
        let transport = MockTransport()
        let fileServer = MockFileServer()
        let delegate = MockSessionDelegate()
        fileServer.register(name: "game.nsp", content: Data(repeating: 0x00, count: 512))

        let fileNameData = Data("game.nsp".utf8)
        for _ in 0..<5 {
            var payload = Data()
            payload.appendLittleEndian(UInt32(16))
            payload.appendLittleEndian(UInt64(0))
            payload.appendLittleEndian(UInt32(fileNameData.count))
            payload.append(fileNameData)
            transport.queueReadHeader(DBIHeader(
                commandType: .request, commandID: .fileRange,
                dataSize: UInt32(payload.count)))
            transport.queueRead(payload)
            transport.queueReadHeader(DBIHeader(
                commandType: .ack, commandID: .fileRange, dataSize: 0))
        }
        transport.queueReadHeader(DBIHeader(
            commandType: .request, commandID: .exit, dataSize: 0))

        let session = DBISession()
        session.delegate = delegate
        try await session.run(transport: transport, fileServer: fileServer)

        let commandLogs = delegate.logEvents.filter {
            $0.message.contains("收到命令 fileRange")
        }
        XCTAssertEqual(commandLogs.count, 2, "首条 + 合并总数，不逐条刷屏")
        XCTAssertTrue(commandLogs.contains(where: {
            $0.message.contains("共 5 次")
        }))
        // 重复读同一区间：累计发送 5×16=80 字节，但实际
        // 覆盖只有 [0,16) 一段。按 delegate 事件算区间
        // 并集必须为 16，不能把累计流量当覆盖率（08-3）。
        XCTAssertEqual(delegate.fileChunkEvents.count, 5)
        XCTAssertEqual(
            delegate.fileChunkEvents.reduce(0) { $0 + Int($1.bytesInChunk) },
            80)
        var covered = Set<Int>()
        for event in delegate.fileChunkEvents {
            let start = Int(event.totalOffset) - Int(event.bytesInChunk)
            covered.formUnion(start..<Int(event.totalOffset))
        }
        XCTAssertEqual(covered, Set(0..<16))
    }

    func testSessionThrowsOnUnknownCommand() async throws {
        let transport = MockTransport()
        let fileServer = MockFileServer()

        // Craft a header with an unknown command ID
        var data = Data("DBI0".utf8)
        data.appendLittleEndian(UInt32(0)) // REQUEST
        data.appendLittleEndian(UInt32(99)) // unknown command
        data.appendLittleEndian(UInt32(0))

        transport.queueRead(data)

        let session = DBISession()
        do {
            try await session.run(transport: transport, fileServer: fileServer)
            XCTFail("Should have thrown")
        } catch let error as DBIError {
            if case .unknownCommand(99) = error { } else {
                XCTFail("Expected .unknownCommand(99), got \(error)")
            }
        }
    }

    /// 取消回归：中止标志置位后，下一条 FILE_RANGE 只回
    /// 零长度应答不喂数据，DBI 短读报错退出，不死等。
    func testAbortRespondsZeroLengthToFileRange() async {
        let transport = MockTransport()
        let fileServer = MockFileServer()
        fileServer.register(name: "game.nsp",
                            content: Data(repeating: 0xAB, count: 256))
        let fileNameData = Data("game.nsp".utf8)
        var rangePayload = Data()
        rangePayload.appendLittleEndian(UInt32(256))
        rangePayload.appendLittleEndian(UInt64(0))
        rangePayload.appendLittleEndian(UInt32(fileNameData.count))
        rangePayload.append(fileNameData)
        transport.queueReadHeader(DBIHeader(
            commandType: .request, commandID: .fileRange,
            dataSize: UInt32(rangePayload.count)))
        transport.queueRead(rangePayload)
        transport.queueReadHeader(DBIHeader(
            commandType: .ack, commandID: .fileRange, dataSize: 0))

        let session = DBISession()
        session.requestAbort()
        do {
            try await session.run(transport: transport, fileServer: fileServer)
            XCTFail("Should have thrown abortedByUser")
        } catch let error as DBIError {
            XCTAssertEqual(error, .abortedByUser)
        } catch {
            XCTFail("Expected abortedByUser, got \(error)")
        }
        // 写出只有 ACK + 零长度 RESPONSE，没有文件数据
        XCTAssertEqual(transport.writtenData.count, 2)
        let response = try! transport.writtenHeader(at: 1)
        XCTAssertEqual(response.commandType, .response)
        XCTAssertEqual(response.dataSize, 0)
    }
}
