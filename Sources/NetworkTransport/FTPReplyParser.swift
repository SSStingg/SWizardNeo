import Foundation

/// FTP 控制连接应答解析（纯函数）。
public enum FTPReplyParser {

    public struct Reply: Sendable, Equatable {
        public let code: Int
        public let text: String
    }

    /// 解析一行应答。`220-...` 是多行应答的中间行，`220 ...`
    /// 是最后一行；返回 (code, 是否最后一行)，格式不对返回 nil。
    public static func parseLine(_ line: String) -> (code: Int, isFinal: Bool)? {
        let chars = Array(line)
        guard chars.count >= 3,
              chars[0].isNumber, chars[1].isNumber, chars[2].isNumber,
              let code = Int(String(chars[0...2])) else { return nil }
        if chars.count == 3 { return (code, true) }
        if chars[3] == "-" { return (code, false) }
        if chars[3] == " " { return (code, true) }
        return nil
    }

    /// 从 227 应答解析被动模式数据地址：`(192,168,1,170,19,136)`。
    public static func parsePassiveAddress(_ text: String) -> (host: String, port: UInt16)? {
        let inside: Substring
        if let open = text.firstIndex(of: "("),
           let close = text.firstIndex(of: ")"), open < close {
            inside = text[text.index(after: open)..<close]
        } else {
            guard !text.contains("("), !text.contains(")"),
                  let range = text.range(of: #"(?<![0-9,+-])[0-9]+(?:[ \t]*,[ \t]*[0-9]+)+(?![0-9]|[ \t]*,)"#,
                                         options: .regularExpression) else { return nil }
            inside = text[range]
        }
        let parts = inside.split(separator: ",").map {
            Int($0.trimmingCharacters(in: .whitespaces))
        }
        guard parts.count == 6, parts.allSatisfy({ $0 != nil }) else { return nil }
        let nums = parts.compactMap { $0 }
        guard nums.allSatisfy({ (0...255).contains($0) }) else { return nil }
        let port = nums[4] * 256 + nums[5]
        guard port > 0, port <= 65535 else { return nil }
        let host = "\(nums[0]).\(nums[1]).\(nums[2]).\(nums[3])"
        return (host, UInt16(port))
    }
}
