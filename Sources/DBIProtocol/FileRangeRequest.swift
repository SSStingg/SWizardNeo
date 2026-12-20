import Foundation

/// Parsed FILE_RANGE command payload (value object).
/// Layout: rangeSize(4B LE) + rangeOffset(8B LE) + nameLen(4B LE) + name(variable UTF-8)
public struct FileRangeRequest: Equatable, Sendable {
    public let rangeSize: UInt32
    public let rangeOffset: UInt64
    public let fileName: String

    static let minimumPayloadSize = DBIConstants.minFileRangePayloadSize // 4 + 8 + 4

    public init(from data: Data) throws {
        guard data.count >= Self.minimumPayloadSize else {
            throw DBIError.invalidPayloadSize(data.count)
        }

        // 封顶而非拒绝：超限只发上限字节，应答头带实际长度，
        // DBI 按区间继续请求即可；拒绝则整轮安装直接失败。
        self.rangeSize = min(data.loadLittleEndianUInt32(at: 0),
                             DBIConstants.maxRangeSize)
        self.rangeOffset = data.loadLittleEndianUInt64(at: 4)

        let nameLength = data.loadLittleEndianUInt32(at: 12)
        let nameStart = data.startIndex + 16
        let nameEnd = nameStart + Int(nameLength)

        guard nameEnd <= data.endIndex else {
            throw DBIError.invalidPayloadSize(data.count)
        }

        let nameData = data[nameStart..<nameEnd]
        guard let name = String(data: nameData, encoding: .utf8) else {
            throw DBIError.fileNameDecodingFailed
        }

        self.fileName = name
    }
}
