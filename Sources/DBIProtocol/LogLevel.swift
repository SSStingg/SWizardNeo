import Foundation
import Localization

/// Log severity levels (Value Object).
/// Lives in DBIProtocol so the delegate protocol and all layers above can use it (DIP).
public enum LogLevel: Int, Comparable, Sendable, CaseIterable {
    case debug = 0
    case info = 1
    case warning = 2
    case error = 3

    /// 中文显示名。
    public var displayName: String {
        switch self {
        case .debug: tr("调试")
        case .info: tr("信息")
        case .warning: tr("警告")
        case .error: tr("错误")
        }
    }

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}
