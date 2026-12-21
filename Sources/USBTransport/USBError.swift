import Foundation
import Localization
import DBIProtocol

public enum USBError: LocalizedError, Equatable, TransportError {
    case deviceNotFound
    case initializationFailed(Int32)
    case claimFailed(Int32)
    case transferFailed(Int32)
    /// 零进展超时：一个字节都没消费，上层可安全重试同一读。
    case timeout
    /// 半截读超时：已消费一部分字节后停滞，丢弃已收部分
    /// 再重读必与协议流错位。绝不能与零进展 timeout 混同——
    /// 上层空等循环只认 isTimeout 重试，本错误须让会话失败
    /// 收尾，而不是把剩余字节当新头部继续读。
    case partialReadTimeout
    case disconnected
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound: tr("未找到 Nintendo Switch")
        case .initializationFailed(let code): trf("USB 初始化失败（错误：{0}）。请检查 libusb 是否已安装。", code)
        case .claimFailed(let code): trf("接管 USB 接口失败（错误：{0}）", code)
        case .transferFailed(let code): trf("USB 传输失败（错误：{0}）", code)
        case .timeout, .partialReadTimeout: tr("USB 传输超时")
        case .disconnected: tr("Switch 已断开")
        case .notConnected: tr("未连接 Switch")
        }
    }

    /// Whether this error is transient and the operation should be retried.
    public var isRetryable: Bool {
        switch self {
        case .timeout: return true
        case .transferFailed(let code):
            // PIPE (-9), OVERFLOW (-8), INTERRUPTED (-10)
            return code == -9 || code == -8 || code == -10
        case .disconnected, .deviceNotFound, .claimFailed, .notConnected, .initializationFailed,
             .partialReadTimeout:
            return false
        }
    }

    public var isTimeout: Bool { self == .timeout }

    /// Whether this error indicates an endpoint stall requiring libusb_clear_halt.
    public var requiresStallRecovery: Bool {
        if case .transferFailed(let code) = self { return code == -9 }
        return false
    }
}
