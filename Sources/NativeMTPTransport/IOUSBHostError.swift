import Foundation
import Localization

/// Errors for the IOUSBHost adapter layer.
public enum IOUSBHostError: LocalizedError, Equatable {
    case deviceNotFound
    case openFailed(String)
    case claimFailed(String)
    case readFailed(String)
    case writeFailed(String)
    case seizeRejected

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound: tr("通过 IOUSBHost 未找到 Nintendo Switch")
        case .openFailed(let d): trf("打开 USB 设备失败：{0}", d)
        case .claimFailed(let d): trf("接管 USB 接口失败：{0}", d)
        case .readFailed(let d): trf("USB 读取失败：{0}", d)
        case .writeFailed(let d): trf("USB 写入失败：{0}", d)
        case .seizeRejected: tr("macOS 拒绝释放 USB 设备。请拔下 Switch 再重新插上试试。")
        }
    }
}
