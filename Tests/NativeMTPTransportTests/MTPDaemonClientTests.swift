import XCTest
@testable import NativeMTPTransport
#if canImport(Darwin)
import Darwin
#endif

/// 守护进程客户端保留/重连口径：quit 未证明已死不删目录、
/// 重连 BUSY/取消/deviceGone 不拉第二个守护进程。
final class MTPDaemonClientTests: XCTestCase {

    func testIsDaemonGoneOnlyRefusedOrMissingSocket() {
        XCTAssertTrue(PrivilegedMTPDaemonClient.isDaemonGone(
            connectError: ECONNREFUSED))
        XCTAssertTrue(PrivilegedMTPDaemonClient.isDaemonGone(
            connectError: ENOENT))
        XCTAssertFalse(PrivilegedMTPDaemonClient.isDaemonGone(
            connectError: EAGAIN))
        XCTAssertFalse(PrivilegedMTPDaemonClient.isDaemonGone(
            connectError: EACCES))
        XCTAssertFalse(PrivilegedMTPDaemonClient.isDaemonGone(connectError: 0))
    }

    func testHelloReceiveTimeoutCappedByTotalDeadline() {
        let now = Date()
        XCTAssertEqual(
            PrivilegedMTPDaemonClient.helloReceiveTimeout(
                deadline: now.addingTimeInterval(75), now: now),
            5)
        let short = PrivilegedMTPDaemonClient.helloReceiveTimeout(
            deadline: now.addingTimeInterval(2), now: now)
        XCTAssertEqual(short ?? 0, 2, accuracy: 0.01)
        XCTAssertNil(PrivilegedMTPDaemonClient.helloReceiveTimeout(
            deadline: now.addingTimeInterval(-1), now: now))
    }

    /// fd<0 但 base/token 保留时 quit 不删目录不清 token；
    /// 之后 start 同 token 重连旧守护进程（假 socket 回
    /// HELLO OK），不全新拉第二个。quit 后探活仍连得上
    /// （假守护进程还活着）同样保留目录。
    func testQuitRetainsDirectoryAndStartReconnectsSameDaemon() async throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let server = try FakeDaemonSocket(
            path: base.appendingPathComponent("mtpd.sock").path,
            mode: .helloOK)
        defer { server.stop() }
        let client = PrivilegedMTPDaemonClient(
            retainedBaseDirectory: base, token: "testtoken")

        await client.quit()
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.path),
                      "未证明守护进程已死，quit 不删工作目录")
        XCTAssertEqual(client.stagingDirectory,
                       base.appendingPathComponent("staging"),
                       "quit 不清保留的 base/token 状态")

        try await client.start { _ in }
        XCTAssertTrue(client.isRunning, "同 token 重连旧守护进程成功")
        XCTAssertEqual(server.helloCount, 1)

        await client.quit()
        XCTAssertFalse(client.isRunning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.path),
                      "探活仍连得上（守护进程还活着）不删目录")
    }

    /// 旧守护进程一直 BUSY：重连窗口耗尽回 BUSY 保留目录，
    /// 不删目录、不全新启动（窗口注入短时限验证不挂 75 秒）。
    func testReconnectBusyWindowExhaustedRetainsDirectory() async throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let server = try FakeDaemonSocket(
            path: base.appendingPathComponent("mtpd.sock").path,
            mode: .alwaysBusy)
        defer { server.stop() }
        let client = PrivilegedMTPDaemonClient(
            retainedBaseDirectory: base, token: "testtoken",
            reconnectWindow: 0.7)

        let started = Date()
        do {
            try await client.start { _ in }
            XCTFail("BUSY 窗口耗尽应报错")
        } catch let error as MTPDaemonError {
            XCTAssertEqual(error.code, "BUSY")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertFalse(client.isRunning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.path),
                      "BUSY 未证明已死，保留工作目录")
        XCTAssertEqual(client.stagingDirectory,
                       base.appendingPathComponent("staging"))
    }

    /// 重连等待中任务取消：立即以 CancellationError 收尾，
    /// 不等满重连窗口，目录保留。
    func testReconnectCancellationStopsPromptly() async throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let server = try FakeDaemonSocket(
            path: base.appendingPathComponent("mtpd.sock").path,
            mode: .alwaysBusy)
        defer { server.stop() }
        let client = PrivilegedMTPDaemonClient(
            retainedBaseDirectory: base, token: "testtoken",
            reconnectWindow: 30)

        let started = Date()
        let task = Task { try await client.start { _ in } }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        do {
            try await task.value
            XCTFail("取消后 start 应抛 CancellationError")
        } catch is CancellationError {
            // 预期
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10,
                          "取消不等满 30 秒重连窗口")
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.path))
    }

    /// HELLO 期间守护进程报 DEVICE_GONE：不吞成超时重试，
    /// 立即回 NO_DEVICE，目录保留待设备回来免密重连。
    func testHelloDeviceGoneIsNotSwallowed() async throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let server = try FakeDaemonSocket(
            path: base.appendingPathComponent("mtpd.sock").path,
            mode: .deviceGone)
        defer { server.stop() }
        let client = PrivilegedMTPDaemonClient(
            retainedBaseDirectory: base, token: "testtoken",
            reconnectWindow: 30)

        let started = Date()
        do {
            try await client.start { _ in }
            XCTFail("DEVICE_GONE 应报错")
        } catch let error as MTPDaemonError {
            XCTAssertEqual(error.code, "NO_DEVICE")
            XCTAssertTrue(error.message.contains("设备已断开"))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10,
                          "deviceGone 不吞、不等满重连窗口")
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.path),
                      "设备消失保留工作目录，不拉第二个守护进程")
    }

    /// socket 路径有长度上限（sockaddr_un），用 /tmp 短路径。
    private func makeBaseDirectory() throws -> URL {
        let base = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent(
                "swzmtpd-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(
            at: base.appendingPathComponent("staging"),
            withIntermediateDirectories: true)
        return base
    }
}

/// 假守护进程 Unix socket：按模式回 HELLO OK / BUSY /
/// DEVICE_GONE 事件，验证客户端保留与重连口径。
private final class FakeDaemonSocket: @unchecked Sendable {
    enum Mode { case helloOK, alwaysBusy, deviceGone }

    private let mode: Mode
    private var listenFD: Int32 = -1
    private var acceptedFDs: [Int32] = []
    private let lock = NSLock()
    private var hellos = 0

    var helloCount: Int { lock.withLock { hellos } }

    init(path: String, mode: Mode) throws {
        self.mode = mode
        listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
            buffer[pathBytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listenFD, 8) == 0 else {
            close(listenFD)
            throw POSIXError(.EIO)
        }
        DispatchQueue.global().async { [weak self] in self?.acceptLoop() }
    }

    func stop() {
        if listenFD >= 0 {
            shutdown(listenFD, SHUT_RDWR) // 唤醒阻塞的 accept
            close(listenFD)
            listenFD = -1
        }
        lock.withLock {
            acceptedFDs.forEach { close($0) }
            acceptedFDs = []
        }
    }

    private func acceptLoop() {
        while true {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { return }
            lock.withLock { acceptedFDs.append(fd) }
            handle(fd)
        }
    }

    private func handle(_ fd: Int32) {
        // 读一行 HELLO（探活连接可能无数据直接关，读到 EOF 即返回）
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !data.contains(0x0A) {
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { return }
            data.append(contentsOf: buffer[..<count])
        }
        let line = String(data: data, encoding: .utf8) ?? ""
        let requestID = line.split(separator: " ").first.map(String.init) ?? "0"
        lock.withLock { hellos += 1 }
        switch mode {
        case .helloOK:
            writeAll(fd, "\(requestID) OK\n")
            // 保持连接打开模拟守护进程活着，直到 stop()
        case .alwaysBusy:
            writeAll(fd, "0 ERR BUSY -\n")
            close(fd)
        case .deviceGone:
            let message = Data("设备已断开".utf8).base64EncodedString()
            writeAll(fd, "0 EVT DEVICE_GONE \(message)\n")
            close(fd)
        }
    }

    private func writeAll(_ fd: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        var sent = 0
        while sent < bytes.count {
            let written = bytes.withUnsafeBufferPointer {
                write(fd, $0.baseAddress! + sent, bytes.count - sent)
            }
            guard written > 0 else { return }
            sent += written
        }
    }
}
