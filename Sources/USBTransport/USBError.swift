import Foundation
import Localization
import DBIProtocol

public enum USBError: LocalizedError, Equatable, TransportError {
    case deviceNotFound
    case initializationFailed(Int32)
    case claimFailed(Int32)
    case transferFailed(Int32)
    case timeout
    case disconnected
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound: tr("未找到 Nintendo Switch")
        case .initializationFailed(let code): trf("USB 初始化失败（错误：{0}）。请检查 libusb 是否已安装。", code)
        case .claimFailed(let code): trf("接管 USB 接口失败（错误：{0}）", code)
        case .transferFailed(let code): trf("USB 传输失败（错误：{0}）", code)
        case .timeout: tr("USB 传输超时")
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
        case .disconnected, .deviceNotFound, .claimFailed, .notConnected, .initializationFailed:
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
