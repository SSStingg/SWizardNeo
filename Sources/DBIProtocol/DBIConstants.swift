import Foundation

/// DBI0 protocol constants matching the reference Python implementation.
public enum DBICommand: UInt32, Sendable {
    case exit = 0
    case fileRange = 2
    case list = 3
}

public enum DBICommandType: UInt32, Sendable {
    case request = 0
    case response = 1
    case ack = 2
}

public enum DBIConstants {
    public static let magic = Data("DBI0".utf8)
    public static let headerSize = 16
    public static let chunkSize = 0x100000 // 1 MB
    /// FILE_RANGE 请求载荷 = 16 字节定长字段 + 文件名。
    /// 下限即定长字段，上限给长文件名留足余量，同时挡住
    /// 损坏/伪造头部用天文数字 dataSize 逼传输层分配巨型缓冲。
    public static let minFileRangePayloadSize = 16
    public static let maxFileRangePayloadSize = 64 * 1024
    /// 单次 FILE_RANGE 读取封顶。DBI 实际单块约 1 MiB
    /// （chunkSize 与现有测试均为此值），取 16 倍余量不误杀，
    /// 又能挡住 rangeSize=UInt32.max 时一次读入数 GB。
    public static let maxRangeSize: UInt32 = 16 * 1024 * 1024
}
