import Foundation

/// Abstraction for USB communication (Strategy pattern).
/// Enables swapping real USB transport for mock in tests (Liskov Substitution).
public protocol TransportProtocol: Sendable {
    func connect() async throws
    func disconnect() async throws
    /// 取消时强制断开并通知对端：普通 close 对端感知不到
    /// （Switch 仍等数据卡住），USB 实现必须 reset 设备让它
    /// 重新枚举。返回是否确认已通知对端。
    func forceDisconnect() async -> Bool
    func read(maxLength: Int) async throws -> Data
    func write(_ data: Data) async throws
}

extension TransportProtocol {
    public func forceDisconnect() async -> Bool {
        try? await disconnect()
        return false
    }
}
