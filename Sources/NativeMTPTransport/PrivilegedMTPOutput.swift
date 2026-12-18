import Foundation

/// Parses stdout lines from the privileged MTP helper process.
/// Protocol: PROGRESS:filename:sent:total | OK | ERROR:message | LOG:message
public enum PrivilegedMTPOutput: Equatable, Sendable {
    case progress(fileName: String, bytesSent: UInt64, totalBytes: UInt64)
    case success
    case error(String)
    case log(String)

    public static func parse(_ line: String) -> PrivilegedMTPOutput {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed == "OK" {
            return .success
        }

        if trimmed.hasPrefix("PROGRESS:") {
            // 文件名本身可能带冒号，从右边切最后两个数字段
            let rest = trimmed.dropFirst(9)
            let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count >= 3,
               let sent = UInt64(parts[parts.count - 2]),
               let total = UInt64(parts[parts.count - 1]) {
                let name = parts.dropLast(2).joined(separator: ":")
                return .progress(fileName: name, bytesSent: sent, totalBytes: total)
            }
        }

        if trimmed.hasPrefix("ERROR:") {
            return .error(String(trimmed.dropFirst(6)))
        }

        if trimmed.hasPrefix("LOG:") {
            return .log(String(trimmed.dropFirst(4)))
        }

        return .log(trimmed)
    }
}
