import Foundation
import DBIProtocol

/// Decorator: wraps any TransportProtocol with stall recovery.
/// Does not modify the inner transport (Open/Closed Principle).
/// 读写都不整段重试（理由见 read/write）；policy 保留作
/// 接口兼容，USBTransport 内部已做超时续读/PIPE 恢复。
public final class RetryableTransport: TransportProtocol, @unchecked Sendable {
    private let inner: any TransportProtocol
    private let policy: RetryPolicy
    private let onStallRecovery: (() -> Void)?

    public init(
        inner: any TransportProtocol,
        policy: RetryPolicy = .default,
        onStallRecovery: (() -> Void)? = nil
    ) {
        self.inner = inner
        self.policy = policy
        self.onStallRecovery = onStallRecovery
    }

    public func connect() async throws {
        try await inner.connect()
    }

    public func disconnect() async throws {
        try await inner.disconnect()
    }

    public func forceDisconnect() async -> Bool {
        await inner.forceDisconnect()
    }

    public func read(maxLength: Int) async throws -> Data {
        // 读不整段重试：失败时可能已消费一部分字节（半截
        // 头部/载荷），从头重读必然与协议流错位。超时续读、
        // PIPE clearHalt 续读已在 USBTransport.read 内部
        // 完成；这里只做 stall 恢复后把错误抛给上层重连，
        // 与 write 同理。零进展超时（USBError.timeout）由
        // 会话空等循环重试，那时一个字节都没消费，重读
        // 安全；半截读超时是 partialReadTimeout（isTimeout
        // 为 false），空等循环不重试，会话失败收尾。
        do {
            return try await inner.read(maxLength: maxLength)
        } catch let error as USBError where error.requiresStallRecovery {
            onStallRecovery?()
            throw error
        }
    }

    public func write(_ data: Data) async throws {
        // 写不整段重试：失败时可能已写出一部分，重发整段会让
        // DBI 协议流错位。只做 stall 恢复后把错误抛给上层重连。
        do {
            try await inner.write(data)
        } catch let error as USBError where error.requiresStallRecovery {
            onStallRecovery?()
            throw error
        }
    }
}
