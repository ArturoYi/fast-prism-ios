import Foundation
import FastDownloadCore

/// 用 `URLSession.bytes` 流式读取，按 64 KiB 交给引擎落盘。
public struct URLSessionHTTPClient: HTTPClient {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func open(_ request: EngineHTTPRequest) async throws -> HTTPDownload {
        var urlRequest = URLRequest(url: request.url)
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
        let length = http.expectedContentLength
        let head = HTTPHead(
            statusCode: http.statusCode,
            totalLength: length >= 0 ? length : nil
        )
        let body = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                do {
                    var buffer = Data()
                    buffer.reserveCapacity(64 * 1024)
                    for try await byte in bytes {
                        if Task.isCancelled {
                            break
                        }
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
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return HTTPDownload(head: head, body: body)
    }
}
