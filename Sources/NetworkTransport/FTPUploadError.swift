import Foundation
import Localization

public enum FTPUploadError: LocalizedError, Equatable {
    case connectionFailed(String)
    case transferFailed(String)
    case cancelled
    case invalidFile(String)

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let d): trf("FTP 连接失败：{0}", d)
        case .transferFailed(let d): trf("FTP 传输失败：{0}", d)
        case .cancelled: tr("FTP 传输已取消")
        case .invalidFile(let d): trf("文件无效：{0}", d)
        }
    }
}
