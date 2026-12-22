import XCTest
@testable import NetworkTransport

final class FTPUploadClientTests: XCTestCase {

    func testMockClientRecordsUpload() async throws {
        let mock = MockFTPUploadClient()
        let connection = FTPConnectionInfo(host: "192.168.1.100", port: 5000)
        let file = URL(fileURLWithPath: "/tmp/game.nsp")

        try await mock.upload(file: file, to: connection, onProgress: { _ in }, onLog: { _ in })
        XCTAssertEqual(mock.uploadedFiles.count, 1)
        XCTAssertEqual(mock.uploadedFiles[0].lastPathComponent, "game.nsp")
    }

    /// 进度回报实际字节数单调递增、封顶文件大小，
    /// 百分比由字节导出必然自洽（旧 curl 百分比推算已弃用）。
    func testMockClientReportsByteProgress() async throws {
        let mock = MockFTPUploadClient()
        let connection = FTPConnectionInfo(host: "192.168.1.100", port: 5000)
        let file = URL(fileURLWithPath: "/tmp/game.nsp")

        let collector = ProgressCollector()
        try await mock.upload(file: file, to: connection, onProgress: { bytes in
            collector.add(bytes)
        }, onLog: { _ in })
        XCTAssertEqual(collector.values, [0, 500, 1000])
    }

    func testUploadURLPercentEncodesFilename() {
        let connection = FTPConnectionInfo(host: "192.168.1.100", port: 5000)
        let url = connection.uploadURL(for: "game [v0].nsz")
        XCTAssertFalse(url.contains(" "))
        XCTAssertFalse(url.contains("["))
        XCTAssertTrue(url.contains("%20"))
    }
}

private final class ProgressCollector: @unchecked Sendable {
    private(set) var values: [UInt64] = []
    func add(_ v: UInt64) { values.append(v) }
}

/// Mock FTP client for tests — no network, records calls.
final class MockFTPUploadClient: FTPUploadClientProtocol, @unchecked Sendable {
    var uploadedFiles: [URL] = []
    var shouldFail = false

    func upload(
        file: URL,
        to connection: FTPConnectionInfo,
        onProgress: @escaping @Sendable (UInt64) -> Void,
        onLog: @escaping @Sendable (String) -> Void
    ) async throws {
        if shouldFail { throw FTPUploadError.connectionFailed("Mock failure") }
        uploadedFiles.append(file)
        onProgress(0)
        onProgress(500)
        onProgress(1000)
    }
}

// MARK: - 取消通知回归：ABOR + 强制重置连接
//
// 真机回归：FTP 传 3% 取消，普通 shutdown/close 发 FIN，
// DBI 把数据通道 EOF 当文件传完，截断包收尾卡安装界面。
// 取消必须先发 ABOR，再 SO_LINGER=0 强制重置连接发 RST。
// 本测试起本地假 FTP 服务器：断言收到 ABOR，且数据连接是
// 异常重置（ECONNRESET）而非正常 EOF。退回普通断开必挂。
#if canImport(Darwin)
import Darwin

extension FTPUploadClientTests {

    func testCancelSendsAbortAndResetsDataConnection() async throws {
        let server = FakeFTPServer()
        let port = try server.start()
        defer { server.stop() }

        // 30MB 临时文件，服务器慢读，确保取消时传输进行中。
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("ftp_cancel_\(UUID().uuidString).nsp")
        try Data(count: 30 * 1024 * 1024).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let progress = LockedCollector<UInt64>()
        let logs = LockedCollector<String>()
        let client = FTPUploadClient()
        let task = Task {
            try await client.upload(
                file: file,
                to: FTPConnectionInfo(host: "127.0.0.1", port: port),
                onProgress: { progress.add($0) },
                onLog: { logs.add($0) })
        }

        // 等传输真正开始（已有实际发送字节）再取消。
        let started = await waitUntil(timeout: 10) {
            progress.values.contains(where: { $0 > 0 })
        }
        XCTAssertTrue(started, "传输未开始，无法测取消")

        task.cancel()
        do {
            try await task.value
            XCTFail("取消后上传不应成功")
        } catch is CancellationError {
            // 预期
        }

        let gotAbort = await waitUntil(timeout: 5) {
            server.commands.contains("ABOR")
        }
        XCTAssertTrue(gotAbort, "取消必须先发 ABOR 通知 Switch，实际命令：\(server.commands)")

        let reset = await waitUntil(timeout: 5) { server.dataResult != nil }
        XCTAssertTrue(reset, "数据连接未终止")
        XCTAssertEqual(server.dataResult, "reset",
                       "数据连接必须是强制重置（RST），正常 EOF 会让 DBI 卡安装界面")
        // 共同事件序列核顺序：ABOR 必须先于数据 RST 到达，
        // 先 RST 再 ABOR 的退化实现必挂（旧版两项分开断言，
        // 反序也能过）。
        let events = server.events
        let abortIndex = try XCTUnwrap(events.firstIndex(of: "cmd-ABOR"),
                                       "事件序列里没有 ABOR：\(events)")
        let resetIndex = try XCTUnwrap(events.firstIndex(of: "data-reset"),
                                       "事件序列里没有 data-reset：\(events)")
        XCTAssertLessThan(abortIndex, resetIndex,
                          "ABOR 必须先于数据连接 RST，实际事件：\(events)")

        XCTAssertTrue(logs.values.contains(where: { $0.contains("ABOR") }))
        XCTAssertTrue(logs.values.contains(where: { $0.contains("已通知 Switch") }))
    }

    /// 传输后异常收尾走 RST：文件发完、等确认时 DBI 回
    /// 550（非取消错误），数据连接必须强制重置而非 FIN
    /// 正常结束，否则 DBI 把截断/被拒的包当传完收尾。
    func testAbnormalFinalReplyResetsDataConnection() async throws {
        let server = FakeFTPServer()
        server.storFinalReply = "550 Rejected"
        // 收齐文件后不读 EOF、保持数据连接打开：等客户端
        // 收到 550 后 RST，服务器才能观测到 reset 而非 eof。
        server.holdDataOpenAfterExpectedBytes = true
        let (file, contents) = try makePatternFile(prefix: "abnormal")
        server.expectedDataBytes = contents.count
        let port = try server.start()
        defer { server.stop() }
        defer { try? FileManager.default.removeItem(at: file) }

        let client = FTPUploadClient()
        do {
            try await client.upload(
                file: file,
                to: FTPConnectionInfo(host: "127.0.0.1", port: port),
                onProgress: { _ in }, onLog: { _ in })
            XCTFail("550 应答不应报上传成功")
        } catch let error as FTPUploadError {
            // 精确错误：必须是处理 550 最终应答的
            // transferFailed 且带 550 代码，无关错误
            // （连接失败/取消等）冒充必挂。
            guard case .transferFailed(let message) = error else {
                XCTFail("550 应答应抛 transferFailed，实际：\(error)")
                return
            }
            XCTAssertTrue(message.contains("550"),
                          "错误必须带 FTP 代码 550，实际：\(message)")
        } catch {
            XCTFail("550 应答应抛 FTPUploadError.transferFailed，实际：\(error)")
        }

        // 服务器确实在收齐全部字节后发了 550，
        // 不是客户端在应答前就因别的原因中止。
        XCTAssertTrue(server.storFinalReplySent,
                      "服务器从未发送 550 最终应答")
        XCTAssertEqual(server.finalReplySentReceivedCount, contents.count,
                       "550 必须在服务器收齐全部字节后才发")
        XCTAssertEqual(server.receivedData, contents,
                       "服务器实收内容与文件逐字不一致")
        XCTAssertTrue(server.commands.contains("STOR"))

        let terminated = await waitUntil(timeout: 5) {
            server.dataResult != nil
        }
        XCTAssertTrue(terminated, "数据连接未终止")
        XCTAssertEqual(server.dataResult, "reset",
                       "异常收尾必须是 RST，FIN 会让 DBI 当文件传完")
    }

    /// double-close 回归：取消序列摘表取得 fd 所有权后，
    /// 会话线程 defer 的 unregisterAndClose 不得再关同一
    /// fd 号——号已被新 socket 复用时误关别人的连接。
    func testSocketRegistryDoesNotDoubleCloseReusedFD() {
        func makePair() -> (Int32, Int32) {
            var fds: [Int32] = [-1, -1]
            let rc = socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
            XCTAssertEqual(rc, 0)
            return (fds[0], fds[1])
        }

        // 路径一：先 register 再 cancelAll 关闭，之后 defer 再关。
        let registry = SocketRegistry()
        let (a1, a2) = makePair()
        registry.register(a1, role: .data)
        registry.cancelAll(onLog: { _ in })
        // 新 socket 大概率复用刚关掉的 fd 号。
        let (b1, b2) = makePair()
        registry.unregisterAndClose(a1)
        XCTAssertNotEqual(fcntl(b1, F_GETFD), -1,
                          "double-close 误关了复用 fd 号的新 socket")
        close(a2); close(b1); close(b2)

        // 路径二：已取消后 register（旧版 abort 后 fd 还在
        // 表里，defer 再关一次）。
        let registry2 = SocketRegistry()
        registry2.cancelAll(onLog: { _ in })
        let (c1, c2) = makePair()
        registry2.register(c1, role: .control)
        let (d1, d2) = makePair()
        registry2.unregisterAndClose(c1)
        XCTAssertNotEqual(fcntl(d1, F_GETFD), -1,
                          "已取消 register 路径 double-close 误关新 socket")
        close(c2); close(d1); close(d2)
    }

    func testParseExtendedPassivePort() {
        XCTAssertEqual(FTPUploadClient.parseExtendedPassivePort(
            "229 Entering Extended Passive Mode (|||6446|)"), 6446)
        XCTAssertEqual(FTPUploadClient.parseExtendedPassivePort(
            "229 Entering Extended Passive Mode (!!!5000!)"), 5000)
        XCTAssertNil(FTPUploadClient.parseExtendedPassivePort(
            "229 no port here"))
        XCTAssertNil(FTPUploadClient.parseExtendedPassivePort(
            "229 Entering Extended Passive Mode (|||0|)"))
        XCTAssertNil(FTPUploadClient.parseExtendedPassivePort(
            "229 Entering Extended Passive Mode (|||99999|)"))
        XCTAssertNil(FTPUploadClient.parseExtendedPassivePort(
            "227 Entering Passive Mode (127,0,0,1,19,136)"))
    }

    /// 纯 IPv6 控制连接必须走 EPSV 开数据通道（PASV 的
    /// 227 只能带 IPv4 地址），且不发 PASV。
    func testIPv6UploadUsesEPSV() async throws {
        let server = FakeFTPServer()
        server.useIPv6Control = true
        server.useIPv6Data = true
        server.storFinalReply = "226 Done"
        let port = try server.start()
        defer { server.stop() }

        let (file, contents) = try makePatternFile(prefix: "epsv")
        server.expectedDataBytes = contents.count
        defer { try? FileManager.default.removeItem(at: file) }

        try await FTPUploadClient().upload(
            file: file,
            to: FTPConnectionInfo(host: "::1", port: port),
            onProgress: { _ in }, onLog: { _ in })

        await assertServerReceivedFullFile(server, contents: contents)
        XCTAssertTrue(server.commands.contains("EPSV"),
                      "IPv6 必须发 EPSV，实际命令：\(server.commands)")
        XCTAssertFalse(server.commands.contains("PASV"),
                       "EPSV 成功后不应再发 PASV，实际命令：\(server.commands)")
    }

    /// EPSV 被拒（旧 DBI 不认）时回落 PASV，双栈仍能传。
    func testIPv6UploadFallsBackToPASVWhenEPSVRejected() async throws {
        let server = FakeFTPServer()
        server.useIPv6Control = true
        server.rejectEPSV = true
        server.storFinalReply = "226 Done"
        let port = try server.start()
        defer { server.stop() }

        let (file, contents) = try makePatternFile(prefix: "epsv_fallback")
        server.expectedDataBytes = contents.count
        defer { try? FileManager.default.removeItem(at: file) }

        try await FTPUploadClient().upload(
            file: file,
            to: FTPConnectionInfo(host: "::1", port: port),
            onProgress: { _ in }, onLog: { _ in })

        await assertServerReceivedFullFile(server, contents: contents)
        XCTAssertEqual(server.commands.filter { $0 == "EPSV" || $0 == "PASV" },
                       ["EPSV", "PASV"])
    }

    /// EPSV 回 229 但数据连接连不上时回落 PASV 一次：
    /// 数据监听只在 IPv4 上，EPSV 给的端口连 ::1 被拒，
    /// 回落 PASV 拿 127.0.0.1 地址后应传完。旧版 229
    /// 后数据连接失败直接抛，根本不发 PASV，必挂此测。
    func testIPv6UploadFallsBackToPASVWhenEPSVDataConnectFails() async throws {
        let server = FakeFTPServer()
        server.useIPv6Control = true
        // useIPv6Data 保持 false：数据端口只听 127.0.0.1，
        // EPSV 应答不带地址，客户端连 ::1 同端口必被拒。
        server.storFinalReply = "226 Done"
        let port = try server.start()
        defer { server.stop() }

        let (file, contents) = try makePatternFile(
            prefix: "epsv_data_fallback")
        server.expectedDataBytes = contents.count
        defer { try? FileManager.default.removeItem(at: file) }

        try await FTPUploadClient().upload(
            file: file,
            to: FTPConnectionInfo(host: "::1", port: port),
            onProgress: { _ in }, onLog: { _ in })

        await assertServerReceivedFullFile(server, contents: contents)
        XCTAssertEqual(server.commands.filter { $0 == "EPSV" || $0 == "PASV" },
                       ["EPSV", "PASV"],
                       "229 数据连不上应回落 PASV 一次，实际命令：\(server.commands)")
    }

    /// EPSV 回 421（服务端关控制连接）直接抛错，
    /// 不盲发 PASV。假服务器故意不真关连接：客户端若
    /// 回落 PASV 就能传完，所以成功即说明盲发了。
    func testIPv6UploadDoesNotFallBackWhenEPSVReturns421() async throws {
        let server = FakeFTPServer()
        server.useIPv6Control = true
        server.epsvReturns421 = true
        server.storFinalReply = "226 Done"
        let port = try server.start()
        defer { server.stop() }

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("ftp_epsv_421_\(UUID().uuidString).nsp")
        try Data(count: 64 * 1024).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        do {
            try await FTPUploadClient().upload(
                file: file,
                to: FTPConnectionInfo(host: "::1", port: port),
                onProgress: { _ in }, onLog: { _ in })
            XCTFail("EPSV 回 421 不应报上传成功，实际命令：\(server.commands)")
        } catch {
            XCTAssertTrue("\(error)".contains("421"),
                          "应原样抛 421 真因，实际错误：\(error)")
        }

        XCTAssertTrue(server.commands.contains("EPSV"))
        XCTAssertFalse(server.commands.contains("PASV"),
                       "421 后不许盲发 PASV，实际命令：\(server.commands)")
        XCTAssertFalse(server.commands.contains("STOR"),
                       "421 后不应继续 STOR，实际命令：\(server.commands)")
    }

    /// IPv4 控制连接只走 PASV，绝不发 EPSV（回归断言：
    /// EPSV 只在 IPv6 控制连接时才发）。
    func testIPv4UploadUsesPASVAndNeverEPSV() async throws {
        let server = FakeFTPServer()
        server.storFinalReply = "226 Done"
        let port = try server.start()
        defer { server.stop() }

        let (file, contents) = try makePatternFile(prefix: "pasv_ipv4")
        server.expectedDataBytes = contents.count
        defer { try? FileManager.default.removeItem(at: file) }

        try await FTPUploadClient().upload(
            file: file,
            to: FTPConnectionInfo(host: "127.0.0.1", port: port),
            onProgress: { _ in }, onLog: { _ in })

        await assertServerReceivedFullFile(server, contents: contents)
        XCTAssertEqual(server.commands.filter { $0 == "EPSV" || $0 == "PASV" },
                       ["PASV"],
                       "IPv4 只应发 PASV，实际命令：\(server.commands)")
    }

    /// 确定性图案文件：假服务器核对收到字节逐字一致，
    /// 零字节/截断/内容错位都挂（旧版只写零字节且不核对）。
    private func makePatternFile(prefix: String, count: Int = 64 * 1024)
        throws -> (url: URL, contents: Data) {
        let contents = Data((0..<count).map { UInt8($0 % 251) })
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("ftp_\(prefix)_\(UUID().uuidString).nsp")
        try contents.write(to: file)
        return (file, contents)
    }

    /// 成功上传后核对假服务器实收：字节数、内容逐字、
    /// 数据通道正常 EOF、226 是在收齐后才发的。
    private func assertServerReceivedFullFile(
        _ server: FakeFTPServer, contents: Data,
        file: StaticString = #filePath, line: UInt = #line) async {
        let terminated = await waitUntil(timeout: 5) {
            server.dataResult != nil
        }
        XCTAssertTrue(terminated, "数据连接未终止", file: file, line: line)
        XCTAssertEqual(server.receivedDataCount, contents.count,
                       "服务器实收字节数与文件不一致（截断/漏传）",
                       file: file, line: line)
        XCTAssertEqual(server.receivedData, contents,
                       "服务器实收内容与文件逐字不一致",
                       file: file, line: line)
        XCTAssertEqual(server.dataResult, "eof",
                       "成功上传数据通道应正常 EOF",
                       file: file, line: line)
        XCTAssertEqual(server.finalReplySentReceivedCount, contents.count,
                       "226 必须在服务器收齐全部字节后才发",
                       file: file, line: line)
    }

    private func waitUntil(timeout: TimeInterval,
                           _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}

private final class LockedCollector<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [T] = []
    var values: [T] { lock.withLock { storage } }
    func add(_ value: T) { lock.withLock { storage.append(value) } }
}

/// 本地假 FTP 服务器：控制连接应答登录/PASV/STOR 并记录命令，
/// 数据连接慢读、累计并保存实收字节、记录终止方式
/// （reset / eof）。最终应答（226/550）只在实收字节
/// 达到 expectedDataBytes（成功路径还要等数据 EOF）
/// 后才发：客户端漏传/截断时服务器绝不提前回成功，
/// 测试再逐字核对实收内容，假成功无处藏。
private final class FakeFTPServer: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCommands: [String] = []
    private var recordedDataResult: String?
    private var recordedEvents: [String] = []
    private var recordedReceivedData = Data()
    private var recordedReceivedCount = 0
    private var recordedFinalReplySent = false
    private var recordedFinalReplySentReceivedCount: Int?
    private var stopped = false
    private var controlListener: Int32 = -1
    private var dataListener: Int32 = -1
    private var dataPort: UInt16 = 0
    /// STOR 后回的最终应答（如 "550 Nope"）：测传输后
    /// 异常收尾走 RST。nil 表示不回（取消测试用）。
    var storFinalReply: String?
    /// 期望实收字节数：达到后才发最终应答；实收内容
    /// 只保存到这个上限（取消测试不设，只计数不存）。
    var expectedDataBytes: Int?
    /// 收齐后保持数据连接打开不读 EOF（550 测试）：
    /// 客户端收到拒绝后 RST，服务器靠 MSG_PEEK 观测
    /// reset；若先读到 EOF 关连接，RST 就无从观测。
    var holdDataOpenAfterExpectedBytes = false
    /// 控制/数据监听改走 IPv6 ::1（EPSV 测试用）。
    var useIPv6Control = false
    var useIPv6Data = false
    /// EPSV 回 502，测客户端回落 PASV。
    var rejectEPSV = false
    /// EPSV 回 421 但不真关连接，测客户端不盲发 PASV。
    var epsvReturns421 = false

    var commands: [String] { lock.withLock { recordedCommands } }
    var dataResult: String? { lock.withLock { recordedDataResult } }
    /// 控制命令与数据终止的共同事件序列（cmd-ABOR /
    /// data-reset / data-eof），核先后顺序用。
    var events: [String] { lock.withLock { recordedEvents } }
    var receivedData: Data { lock.withLock { recordedReceivedData } }
    var receivedDataCount: Int { lock.withLock { recordedReceivedCount } }
    var storFinalReplySent: Bool {
        lock.withLock { recordedFinalReplySent }
    }
    /// 发最终应答那一刻的实收字节数。
    var finalReplySentReceivedCount: Int? {
        lock.withLock { recordedFinalReplySentReceivedCount }
    }
    private var isStopped: Bool { lock.withLock { stopped } }

    private func recordDataResult(_ result: String) {
        lock.withLock {
            recordedDataResult = result
            recordedEvents.append("data-\(result)")
        }
    }

    func start() throws -> UInt16 {
        let control = useIPv6Control
            ? try Self.makeListenerIPv6() : try Self.makeListener()
        let data = useIPv6Data
            ? try Self.makeListenerIPv6() : try Self.makeListener()
        controlListener = control.fd
        dataListener = data.fd
        dataPort = data.port
        DispatchQueue.global().async { [weak self] in self?.runData() }
        DispatchQueue.global().async { [weak self] in self?.runControl() }
        return control.port
    }

    func stop() {
        lock.withLock { stopped = true }
        if controlListener >= 0 { close(controlListener) }
        if dataListener >= 0 { close(dataListener) }
    }

    private func runControl() {
        guard let conn = acceptLoop(controlListener) else { return }
        defer { close(conn) }
        Self.sendLine(conn, "220 Fake FTP ready")
        var buffer = Data()
        while !isStopped {
            guard let line = Self.readLine(conn, buffer: &buffer) else { return }
            let command = line.split(separator: " ").first.map(String.init) ?? line
            lock.withLock {
                recordedCommands.append(command)
                recordedEvents.append("cmd-\(command)")
            }
            switch command {
            case "USER": Self.sendLine(conn, "331 Password required")
            case "PASS": Self.sendLine(conn, "230 Logged in")
            case "TYPE": Self.sendLine(conn, "200 Type set")
            case "PASV":
                Self.sendLine(conn, "227 Entering Passive Mode "
                    + "(127,0,0,1,\(dataPort / 256),\(dataPort % 256)).")
            case "EPSV":
                if epsvReturns421 {
                    Self.sendLine(conn, "421 Service not available, "
                        + "closing control connection")
                } else if rejectEPSV {
                    Self.sendLine(conn, "502 EPSV not implemented")
                } else {
                    Self.sendLine(conn, "229 Entering Extended Passive Mode "
                        + "(|||\(dataPort)|)")
                }
            case "STOR":
                Self.sendLine(conn, "150 Opening data connection")
                if let storFinalReply {
                    // 收齐才回最终应答：成功路径等实收达标
                    // 且数据 EOF；550 保持连接路径只等实收
                    // 达标（EOF 不读，留给 RST 观测）。
                    // 客户端漏传/截断时这里等满超时也不
                    // 提前回 226，上传只能失败/超时。
                    let deadline = Date().addingTimeInterval(10)
                    while !isStopped, Date() < deadline {
                        let received = receivedDataCount
                        let expected = expectedDataBytes ?? 0
                        let dataDone = holdDataOpenAfterExpectedBytes
                            || dataResult != nil
                        if received >= expected, dataDone { break }
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                    lock.withLock {
                        recordedFinalReplySent = true
                        recordedFinalReplySentReceivedCount =
                            recordedReceivedCount
                    }
                    Self.sendLine(conn, storFinalReply)
                }
            case "QUIT": Self.sendLine(conn, "221 Bye"); return
            default: break // ABOR 只记录，不应答（客户端不等应答）
            }
        }
    }

    private func runData() {
        guard let conn = acceptLoop(dataListener) else { return }
        defer { close(conn) }
        var rcvBuffer: Int32 = 4096
        setsockopt(conn, SOL_SOCKET, SO_RCVBUF,
                   &rcvBuffer, socklen_t(MemoryLayout<Int32>.size))
        Self.setRecvTimeout(conn, seconds: 1)
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while !isStopped {
            // 550 路径：收齐后停读保持连接打开，靠
            // MSG_PEEK 等客户端 RST（peek 见 FIN 返回 0
            // 不算终止，见 ECONNRESET 才记 reset）。
            if holdDataOpenAfterExpectedBytes,
               let expected = expectedDataBytes,
               receivedDataCount >= expected {
                var byte: UInt8 = 0
                let peeked = recv(conn, &byte, 1, MSG_PEEK)
                if peeked < 0, errno == ECONNRESET {
                    recordDataResult("reset")
                    return
                }
                if peeked < 0,
                   errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR {
                    recordDataResult("error \(errno)")
                    return
                }
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }
            let received = recv(conn, &chunk, chunk.count, 0)
            if received > 0 {
                lock.withLock {
                    recordedReceivedCount += received
                    // 只存期望上限内的内容供逐字核对，
                    // 取消测试的 30MB 不全存内存。
                    let cap = expectedDataBytes ?? 0
                    let room = cap - recordedReceivedData.count
                    if room > 0 {
                        recordedReceivedData.append(
                            contentsOf: chunk[..<min(received, room)])
                    }
                }
                // 慢读制造传输进行中状态。
                Thread.sleep(forTimeInterval: 0.02)
            } else if received == 0 {
                recordDataResult("eof")
                return
            } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                continue
            } else {
                recordDataResult(
                    errno == ECONNRESET ? "reset" : "error \(errno)")
                return
            }
        }
    }

    private func acceptLoop(_ listener: Int32) -> Int32? {
        while !isStopped {
            var pfd = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 200) > 0 {
                let conn = accept(listener, nil, nil)
                if conn >= 0 {
                    var noSigpipe: Int32 = 1
                    setsockopt(conn, SOL_SOCKET, SO_NOSIGPIPE,
                               &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
                    Self.setRecvTimeout(conn, seconds: 1)
                    return conn
                }
            }
        }
        return nil
    }

    private static func makeListener() throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FTPUploadError.connectionFailed("socket 失败") }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR,
                   &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            close(fd)
            throw FTPUploadError.connectionFailed("bind/listen 失败")
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = getsockname(fd, $0, &length)
            }
        }
        return (fd, UInt16(bigEndian: actual.sin_port))
    }

    private static func makeListenerIPv6() throws -> (fd: Int32, port: UInt16) {
        var hints = addrinfo()
        hints.ai_family = AF_INET6
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo("::1", "0", &hints, &result) == 0,
              let first = result else {
            throw FTPUploadError.connectionFailed("getaddrinfo ::1 失败")
        }
        defer { freeaddrinfo(result) }
        let fd = socket(first.pointee.ai_family,
                        first.pointee.ai_socktype,
                        first.pointee.ai_protocol)
        guard fd >= 0 else {
            throw FTPUploadError.connectionFailed("socket 失败")
        }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR,
                   &reuse, socklen_t(MemoryLayout<Int32>.size))
        guard bind(fd, first.pointee.ai_addr,
                   first.pointee.ai_addrlen) == 0,
              listen(fd, 1) == 0 else {
            close(fd)
            throw FTPUploadError.connectionFailed("bind/listen 失败")
        }
        var actual = sockaddr_in6()
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = getsockname(fd, $0, &length)
            }
        }
        return (fd, UInt16(bigEndian: actual.sin6_port))
    }

    private static func setRecvTimeout(_ fd: Int32, seconds: Int) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO,
                   &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func sendLine(_ fd: Int32, _ line: String) {
        let bytes = Array((line + "\r\n").utf8)
        _ = bytes.withUnsafeBufferPointer { buffer in
            send(fd, buffer.baseAddress.map { UnsafeRawPointer($0) }, bytes.count, 0)
        }
    }

    private static func readLine(_ fd: Int32, buffer: inout Data) -> String? {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[..<newline]
                buffer.removeSubrange(...newline)
                var line = String(decoding: lineData, as: UTF8.self)
                if line.hasSuffix("\r") { line.removeLast() }
                return line
            }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let received = recv(fd, &chunk, chunk.count, 0)
            if received > 0 {
                buffer.append(contentsOf: chunk[..<received])
            } else if received < 0
                        && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                continue
            } else {
                return nil
            }
        }
    }
}
#endif
