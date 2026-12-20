import Foundation

/// Connection details for DBI's FTP server (Value Object).
public struct FTPConnectionInfo: Sendable, Equatable {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16 = DBIFTPConstants.defaultPort) {
        // host 统一存裸地址：传入 "[fe80::1]" 也剥掉括号，
        // 显示/URL 时再按需加回。
        if host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 {
            self.host = String(host.dropFirst().dropLast())
        } else {
            self.host = host
        }
        self.port = port
    }

    /// host 含冒号（裸 IPv6 地址）时加方括号，
    /// 否则 URL/显示里的 host:port 分不清边界。
    private var bracketedHost: String {
        host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }

    /// Constructs the FTP upload URL for a given filename (URL-encoded).
    public func uploadURL(for filename: String) -> String {
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? filename
        return "ftp://\(bracketedHost):\(port)/\(encoded)"
    }

    /// User-friendly display string (e.g., "192.168.1.100:5000").
    public var displayString: String {
        "\(bracketedHost):\(port)"
    }

    /// Parse user input like "192.168.1.100:5000" or "192.168.1.100".
    /// IPv6 三种写法都认：裸地址 "fe80::1"（默认端口）、
    /// "[fe80::1]"（默认端口）、"[fe80::1]:5000"。
    /// host 一律存裸地址（不带括号），getaddrinfo 才能直接用。
    public static func parse(_ input: String) -> FTPConnectionInfo? {
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            guard !host.isEmpty else { return nil }
            let rest = trimmed[trimmed.index(after: close)...]
            if rest.isEmpty {
                return FTPConnectionInfo(host: host)
            }
            guard rest.hasPrefix(":"),
                  let port = UInt16(rest.dropFirst()) else { return nil }
            return FTPConnectionInfo(host: host, port: port)
        }

        // 多个冒号只能是裸 IPv6：整串当 host 用默认端口，
        // 不能按最后一个冒号拆端口（fe80::1 会被拆成
        // host=fe80: port=1）。
        if trimmed.filter({ $0 == ":" }).count > 1 {
            return FTPConnectionInfo(host: trimmed)
        }

        if let colonIndex = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<colonIndex])
            let portStr = String(trimmed[trimmed.index(after: colonIndex)...])
            guard let port = UInt16(portStr), !host.isEmpty else { return nil }
            return FTPConnectionInfo(host: host, port: port)
        }

        return FTPConnectionInfo(host: trimmed)
    }
}
