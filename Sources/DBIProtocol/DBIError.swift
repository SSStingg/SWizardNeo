import Foundation
import Localization

public enum DBIError: LocalizedError, Equatable {
    case invalidMagic(Data)
    case invalidHeaderSize(Int)
    case unknownCommand(UInt32)
    case unknownCommandType(UInt32)
    case invalidPayloadSize(Int)
    /// Switch 回的不是预期命令的 ACK，协议流已错位。
    case invalidAck(DBICommand)
    case fileNameDecodingFailed
    /// 重连后 Switch 长时间不发任何命令：判失败，不无限等待。
    case inactivityTimeout
    /// 用户取消：已按协议回应答中止，Switch 端应报错退出安装。
    case abortedByUser

    public var errorDescription: String? {
        switch self {
        case .invalidMagic(let data):
            trf("魔数无效： {0}", data.map { String(format: "%02X", $0) }.joined())
        case .invalidHeaderSize(let size):
            trf("头部大小无效：{0} 字节（预期 {1} 字节）", size, DBIConstants.headerSize)
        case .unknownCommand(let id):
            trf("未知的 DBI 命令：{0}", id)
        case .unknownCommandType(let type):
            trf("未知的 DBI 命令类型：{0}", type)
        case .invalidPayloadSize(let size):
            trf("数据载荷大小无效：{0} 字节", size)
        case .invalidAck(let command):
            trf("Switch 应答无效：预期 {0} 命令的 ACK，协议流可能已错位", command)
        case .fileNameDecodingFailed:
            tr("无法将文件名解码为 UTF-8")
        case .abortedByUser:
            tr("安装已取消，已通知 Switch 中止。")
        case .inactivityTimeout:
            tr("重连后 Switch 长时间无响应，已判定安装失败。请确认 Switch 上 DBI 仍在运行后重试。")
        }
    }
}
