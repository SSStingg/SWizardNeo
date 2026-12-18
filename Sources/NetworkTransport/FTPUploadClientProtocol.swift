import Foundation

/// Abstraction for FTP file uploads (Strategy pattern).
/// Enables MockFTPUploadClient for TDD.
/// onProgress 回报实际已发送字节数（不是百分比推算），
/// 界面百分比与速度都由字节数导出，三者必然自洽。
public protocol FTPUploadClientProtocol: Sendable {
    func upload(
        file: URL,
        to connection: FTPConnectionInfo,
        onProgress: @escaping @Sendable (UInt64) -> Void,
        onLog: @escaping @Sendable (String) -> Void
    ) async throws
}
