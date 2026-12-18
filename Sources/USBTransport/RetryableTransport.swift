import Foundation
import DBIProtocol

/// Decorator: wraps any TransportProtocol with retry logic + stall recovery.
/// Does not modify the inner transport (Open/Closed Principle).
/// Retries only on errors classified as retryable by USBError.isRetryable.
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
        try await withRetry { [inner] in
            try await inner.read(maxLength: maxLength)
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

    // MARK: - Private

    private func withRetry<T>(_ operation: @escaping () async throws -> T) async throws -> T {
        var lastError: any Error = USBError.timeout

        for attempt in 0..<policy.maxAttempts {
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as USBError {
                lastError = error

                if Task.isCancelled { throw CancellationError() }
                guard error.isRetryable else { throw error }

                if error.requiresStallRecovery {
                    onStallRecovery?()
                }

                if attempt < policy.maxAttempts - 1 {
                    let delay = policy.delay(forAttempt: attempt)
                    if delay > 0 {
                        // 退避等待可取消：取消后立即停，不再发起下一次尝试
                        try await Task.sleep(for: .seconds(delay))
                    }
                }
            }
        }

        throw lastError
    }
}
