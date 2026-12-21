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
    /// 半截写超时：已写出一部分字节后停滞，整段重发会让
    /// DBI 把后半段当新命令，协议流错位。不可重试、不是
    /// isTimeout，与半截读同理只能让会话失败收尾。
    case partialWriteTimeout
    /// 半截读传输失败：已消费一部分字节后 bulk 报错，
    /// 丢弃已收部分整段重读必错位。不可重试（哪怕错误码
    /// 本身是 PIPE/OVERFLOW/INTERRUPTED 这类零进展时可
    /// 重试的码）；PIPE 仍须 clearHalt 恢复端点。
    case partialReadTransferFailed(Int32)
    /// 半截写传输失败：已写出一部分字节后 bulk 报错，
    /// 整段重发必错位。不可重试；PIPE 仍须 clearHalt。
    case partialWriteTransferFailed(Int32)
    case disconnected
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound: tr("未找到 Nintendo Switch")
        case .initializationFailed(let code): trf("USB 初始化失败（错误：{0}）。请检查 libusb 是否已安装。", code)
        case .claimFailed(let code): trf("接管 USB 接口失败（错误：{0}）", code)
        case .transferFailed(let code),
             .partialReadTransferFailed(let code),
             .partialWriteTransferFailed(let code):
            trf("USB 传输失败（错误：{0}）", code)
        case .timeout, .partialReadTimeout, .partialWriteTimeout:
            tr("USB 传输超时")
        case .disconnected: tr("Switch 已断开")
        case .notConnected: tr("未连接 Switch")
        }
    }

    /// Whether this error is transient and the operation should be retried.
    /// 半截读/写一律不可重试：已消费/写出的字节无法回滚，
    /// 整段重来必与协议流错位，只能重连。
    public var isRetryable: Bool {
        switch self {
        case .timeout: return true
        case .transferFailed(let code):
            // PIPE (-9), OVERFLOW (-8), INTERRUPTED (-10)
            return code == -9 || code == -8 || code == -10
        case .disconnected, .deviceNotFound, .claimFailed, .notConnected,
             .initializationFailed, .partialReadTimeout,
             .partialWriteTimeout, .partialReadTransferFailed,
             .partialWriteTransferFailed:
            return false
        }
    }

    public var isTimeout: Bool { self == .timeout }

    /// Whether this error indicates an endpoint stall requiring libusb_clear_halt.
    public var requiresStallRecovery: Bool {
        switch self {
        case .transferFailed(let code),
             .partialReadTransferFailed(let code),
             .partialWriteTransferFailed(let code):
            return code == -9
        default:
            return false
        }
    }
}
