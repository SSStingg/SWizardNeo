import Foundation
import Localization

public enum InstallError: LocalizedError {
    case fileNotFound(String)
    case fileReadFailed(String, any Error)
    case cancelled
    case connectionLost

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let name): trf("文件未找到：{0}", name)
        case .fileReadFailed(let name, let error): trf("读取 {0} 失败：{1}", name, error.localizedDescription)
        case .cancelled: tr("安装已取消")
        case .connectionLost: tr("与 Switch 的连接已断开")
        }
    }
}
