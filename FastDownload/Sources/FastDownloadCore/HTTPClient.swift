import Foundation

/// 引擎发给传输层的请求。`byteOffset` 大于 0 时，客户端要带 `Range`。
public struct EngineHTTPRequest: Sendable, Equatable {
    public var url: URL
    public var headers: [String: String]
    public var byteOffset: Int64

    public init(url: URL, headers: [String: String], byteOffset: Int64) {
        self.url = url
        self.headers = headers
        self.byteOffset = byteOffset
    }
}

/// 响应头。`totalLength` 是这一次响应的正文长度，206 时不含已经下载的前缀。
public struct HTTPHead: Sendable, Equatable {
    public var statusCode: Int
    public var totalLength: Int64?

    public init(statusCode: Int, totalLength: Int64?) {
        self.statusCode = statusCode
        self.totalLength = totalLength
    }
}

/// 一次已经打开的响应。先读 `head`，再消费 `body`。
public struct HTTPDownload: Sendable {
    public var head: HTTPHead
    public var body: AsyncThrowingStream<Data, Error>

    public init(head: HTTPHead, body: AsyncThrowingStream<Data, Error>) {
        self.head = head
        self.body = body
    }
}

/// 可替换的 HTTP 传输。默认实现是 `URLSessionHTTPClient`。
public protocol HTTPClient: Sendable {
    func open(_ request: EngineHTTPRequest) async throws -> HTTPDownload
}
