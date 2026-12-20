import Foundation

/// Handles CMD_FILE_RANGE: reads a chunk of a file and sends it to the Switch.
/// Protocol flow: ACK the request → read payload → send RESPONSE header → read ACK → send file data.
/// Reports progress via delegate after sending each chunk.
public struct FileRangeCommandHandler: DBICommandHandler {
    public let commandID = DBICommand.fileRange

    public init() {}

    public func handle(
        header: DBIHeader,
        transport: any TransportProtocol,
        fileServer: any FileServing,
        delegate: (any DBISessionDelegate)?
    ) async throws -> DBICommandResult {
        // 载荷大小先校验再 ACK/读：小于定长字段是坏包，
        // 大于 64 KiB 只会逼传输层按天文数字分配缓冲。
        guard (DBIConstants.minFileRangePayloadSize...DBIConstants.maxFileRangePayloadSize).contains(Int(header.dataSize)) else {
            throw DBIError.invalidPayloadSize(Int(header.dataSize))
        }

        // Step 1: ACK the FILE_RANGE request header
        let ack = DBIHeader(commandType: .ack, commandID: .fileRange, dataSize: header.dataSize)
        try await transport.write(ack.encoded())

        // Step 2: Read the variable-length payload
        let payload = try await transport.read(maxLength: Int(header.dataSize))
        let request = try FileRangeRequest(from: payload)

        // Step 3: Read the requested file chunk
        let fileData = try fileServer.readRange(
            fileName: request.fileName,
            offset: request.rangeOffset,
            size: request.rangeSize
        )

        // Step 4: Send RESPONSE header with chunk size
        let response = DBIHeader(
            commandType: .response,
            commandID: .fileRange,
            dataSize: UInt32(fileData.count)
        )
        try await transport.write(response.encoded())

        // Step 5: Wait for Switch ACK（验类型/命令，不验 dataSize）
        let ackData = try await transport.read(maxLength: DBIConstants.headerSize)
        try DBIHeader(from: ackData).validateAck(for: .fileRange)

        // Step 6: Send the file data
        try await transport.write(fileData)

        // Step 7: Report the sent range. totalOffset is the range end,
        // NOT bytes sent so far — DBI reads randomly (tail metadata first).
        let totalOffset = request.rangeOffset + UInt64(fileData.count)
        delegate?.sessionDidSendFileChunk(
            fileName: request.fileName,
            bytesInChunk: UInt32(fileData.count),
            totalOffset: totalOffset
        )

        return .continue
    }
}
