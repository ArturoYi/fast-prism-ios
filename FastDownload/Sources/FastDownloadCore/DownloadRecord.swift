import Foundation

/// 一条任务的当前记录。请求只描述条件，记录带上状态、进度和错误。
public struct DownloadRecord: Sendable, Equatable, Identifiable, Codable {
    public var id: String
    public var url: URL
    public var relativePath: String
    public var headers: [String: String]
    public var groupID: String
    public var status: Status
    public var receivedBytes: Int64
    public var totalBytes: Int64?
    public var errorCode: ErrorCode?

    public init(
        id: String,
        url: URL,
        relativePath: String,
        headers: [String: String] = [:],
        groupID: String,
        status: Status,
        receivedBytes: Int64 = 0,
        totalBytes: Int64? = nil,
        errorCode: ErrorCode? = nil
    ) {
        self.id = id
        self.url = url
        self.relativePath = relativePath
        self.headers = headers
        self.groupID = groupID
        self.status = status
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.errorCode = errorCode
    }
}
