import Foundation
import Localization

public enum MTPError: LocalizedError, Equatable {
    case deviceNotFound
    case connectionFailed(String)
    case storageNotFound
    case installFolderNotFound(String)
    case transferFailed(String)
    case cancelled
    case noStorage

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound: tr("未找到 MTP 设备")
        case .connectionFailed(let detail): trf("MTP 连接失败：{0}", detail)
        case .storageNotFound: tr("设备上未找到存储")
        case .installFolderNotFound(let name): trf("设备上未找到安装文件夹「{0}」", name)
        case .transferFailed(let detail): trf("MTP 传输失败：{0}", detail)
        case .cancelled: tr("传输已取消")
        case .noStorage: tr("设备没有存储")
        }
    }

    public var isRetryable: Bool {
        switch self {
        case .transferFailed: return true
        case .connectionFailed: return true
        default: return false
        }
    }
}
