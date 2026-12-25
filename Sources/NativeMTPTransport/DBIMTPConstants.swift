import Foundation

/// DBI MTP 存储命名约定。
public enum DBIMTPConstants {
    /// 安装存储（NAND 或 SD）的兜底识别关键字，
    /// 大小写不敏感匹配（见 MTPInstallDestination）。
    public static let installKeyword = "install"
}
