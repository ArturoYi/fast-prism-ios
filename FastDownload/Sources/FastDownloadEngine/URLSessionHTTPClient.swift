import Foundation
import FastDownloadCore

/// 用 `URLSession` 读取响应。后台下载不走这里，假传输和长度探测会用到。
public struct URLSessionHTTPClient: HTTPClient {
    private let session: URLSession

    /// 使用给定会话读取响应。默认是共享会话。
    /// - Parameter session: 用来发 HEAD 和读取正文的会话。
    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// 按偏移打开正文流。206 的区间起点放进响应头。
    /// - Parameter request: 地址、请求头和已有字节偏移。
    /// - Throws: 会话失败，或响应不是 HTTP。
    public func open(_ request: EngineHTTPRequest) async throws -> HTTPDownload {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.timeoutInterval = TimeInterval(Defaults.connectTimeoutMillis) / 1000
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        if request.byteOffset > 0 {
            urlRequest.setValue("bytes=\(request.byteOffset)-", forHTTPHeaderField: "Range")
        }
        let (bytes, response) = try await session.bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw DownloadFailure.failed(.unknown)
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let name = key as? String, let text = value as? String {
                headers[name] = text
            }
        }
        let range = headers.first { $0.key.compare("content-range", options: .caseInsensitive) == .orderedSame }?.value
        let parsed = range.flatMap(Self.parseContentRange)
        let head = HTTPHead(
            statusCode: http.statusCode,
            totalLength: http.expectedContentLength >= 0 ? http.expectedContentLength : nil,
            headers: headers,
            contentRangeStart: parsed?.start,
            resourceTotal: parsed?.total
        )
        let body = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                do {
                    var buffer = Data()
                    buffer.reserveCapacity(64 * 1024)
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        buffer.append(byte)
                        if buffer.count >= 64 * 1024 {
                            continuation.yield(buffer)
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !buffer.isEmpty {
                        continuation.yield(buffer)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return HTTPDownload(head: head, body: body)
    }

    /// 用 HEAD 读取 `Content-Length`。失败或未知时返回 -1。
    public func contentLength(url: URL, headers: [String: String]) async -> Int64 {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = TimeInterval(Defaults.connectTimeoutMillis) / 1000
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return -1 }
            return http.expectedContentLength >= 0 ? http.expectedContentLength : -1
        } catch {
            return -1
        }
    }

    private static func parseContentRange(_ value: String) -> (start: Int64, total: Int64?)? {
        let trimmed = value.lowercased().replacingOccurrences(of: "bytes ", with: "")
        let pieces = trimmed.split(separator: "/")
        guard let bounds = pieces.first?.split(separator: "-"), let start = Int64(bounds[0]) else { return nil }
        let total = pieces.count > 1 && pieces[1] != "*" ? Int64(pieces[1]) : nil
        return (start, total)
    }
}
