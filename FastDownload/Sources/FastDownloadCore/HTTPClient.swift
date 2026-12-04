import Foundation

/// 假传输和探测长度使用的请求。`byteOffset` 大于 0 时要带 `Range`。
public struct EngineHTTPRequest: Sendable, Equatable {
    /// 请求地址。
    public var url: URL
    /// 调用方请求头。区间头由传输自己加。
    public var headers: [String: String]
    /// 已有字节数。大于 0 时请求要带 `Range`。
    public var byteOffset: Int64

    public init(url: URL, headers: [String: String], byteOffset: Int64) {
        self.url = url
        self.headers = headers
        self.byteOffset = byteOffset
    }
}

/// 一次响应的头。`totalLength` 是这次正文的长度，206 时不含已经下载的前缀。
public struct HTTPHead: Sendable, Equatable {
    /// HTTP 状态码。
    public var statusCode: Int
    /// 这次正文的长度。未知时为 nil。206 不含已经下载的前缀。
    public var totalLength: Int64?
    /// 响应头原文。
    public var headers: [String: String]
    /// `Content-Range` 的起始字节。没有区间时为 nil。
    public var contentRangeStart: Int64?
    /// 整个资源的长度。未知时为 nil，不要用 -1 以外的哨兵塞进这里。
    public var resourceTotal: Int64?

    public init(
        statusCode: Int,
        totalLength: Int64?,
        headers: [String: String] = [:],
        contentRangeStart: Int64? = nil,
        resourceTotal: Int64? = nil
    ) {
        self.statusCode = statusCode
        self.totalLength = totalLength
        self.headers = headers
        self.contentRangeStart = contentRangeStart
        self.resourceTotal = resourceTotal
    }
}

/// 一次已经打开的响应。先读头，再消费正文。`cancel` 用来在暂停时结束正文。
public struct HTTPDownload: Sendable {
    /// 已经读到的响应头。
    public var head: HTTPHead
    /// 正文分片。消费完或取消后结束。
    public var body: AsyncThrowingStream<Data, Error>
    /// 暂停时结束正文。可以安全多次调用。
    public var cancel: @Sendable () -> Void

    public init(
        head: HTTPHead,
        body: AsyncThrowingStream<Data, Error>,
        cancel: @escaping @Sendable () -> Void = {}
    ) {
        self.head = head
        self.body = body
        self.cancel = cancel
    }
}

/// 可替换的 HTTP 读取。调度不依赖它，假传输和长度探测会用到。
public protocol HTTPClient: Sendable {
    /// 打开响应。`byteOffset` 大于 0 时请求必须带区间。
    /// - Parameter request: 地址、请求头和已有偏移。
    /// - Returns: 响应头和可取消的正文流。
    /// - Throws: 连接失败或响应无法读取。
    func open(_ request: EngineHTTPRequest) async throws -> HTTPDownload
    /// 探测整个资源的长度。未知或失败时返回 -1。
    /// - Parameters:
    ///   - url: 资源地址。
    ///   - headers: 调用方请求头。
    func contentLength(url: URL, headers: [String: String]) async -> Int64
}

extension HTTPClient {
    public func contentLength(url: URL, headers: [String: String]) async -> Int64 {
        -1
    }
}
