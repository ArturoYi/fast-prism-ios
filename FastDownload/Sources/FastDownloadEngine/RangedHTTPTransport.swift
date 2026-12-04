import Foundation
import FastDownloadCore

/// 假传输和探测用的单连接读取。206 从偏移续写；已有进度却收到 200 时丢掉半成品，只自动重下一次。
public final class RangedHTTPTransport: DownloadTransport, @unchecked Sendable {
    private let root: URL
    private let client: any HTTPClient
    private let pipe = EventPipe()
    private let lock = NSLock()
    private var jobs: [String: TransportJob] = [:]
    private var runs: [String: Task<Void, Never>] = [:]
    private var stopping: Set<String> = []
    private var delivered: Set<String> = []

    /// 用可替换的 HTTP 读取实现单连接传输。
    /// - Parameters:
    ///   - root: 临时文件所在的下载根目录。
    ///   - client: 打开响应和探测长度的客户端。
    public init(root: URL, client: any HTTPClient) {
        self.root = root
        self.client = client
    }

    public func setEventHandler(_ handler: @escaping @Sendable (TransportEvent) -> Void) {
        pipe.set(handler)
    }

    public func prepare() async -> Set<String> {
        []
    }

    public func start(_ job: TransportJob) {
        let task = Task<Void, Never> { [weak self] in
            await self?.execute(job)
        }
        lock.lock()
        jobs[job.id] = job
        runs[job.id] = task
        stopping.remove(job.id)
        delivered.remove(key(job))
        lock.unlock()
    }

    public func requestStop(id: String) {
        lock.lock()
        stopping.insert(id)
        let task = runs[id]
        let job = jobs[id]
        let already = job.map { delivered.contains(key($0)) } ?? false
        lock.unlock()
        guard let task else {
            if let job, !already {
                emitOnce(job, .stopped(
                    id: id,
                    generation: job.generation,
                    resumeRelativePath: job.resumeRelativePath,
                    downloadedBytes: bytesOnDisk(id)
                ))
            }
            return
        }
        task.cancel()
    }

    public func contentLength(url: URL, headers: [String: String]) async -> Int64 {
        await client.contentLength(url: url, headers: headers)
    }

    public func shutdown() {
        lock.lock()
        let tasks = Array(runs.values)
        lock.unlock()
        tasks.forEach { $0.cancel() }
    }

    deinit {
        lock.lock()
        let tasks = Array(runs.values)
        lock.unlock()
        tasks.forEach { $0.cancel() }
    }

    private func execute(_ job: TransportJob) async {
        var offset = readOffset(job)
        if job.resumeRelativePath != nil, offset == nil {
            pipe.emit(.resumeFailed(id: job.id, generation: job.generation, cause: .fileNotExist))
            offset = 0
        }
        var position = offset ?? 0
        var restartAllowed = true
        while !Task.isCancelled {
            if isStopping(job.id) {
                emitStop(job, bytes: bytesOnDisk(job.id))
                return
            }
            let download: HTTPDownload
            do {
                download = try await client.open(EngineHTTPRequest(url: job.url, headers: job.headers, byteOffset: position))
            } catch is CancellationError {
                emitStop(job, bytes: bytesOnDisk(job.id))
                return
            } catch {
                if isStopping(job.id) {
                    emitStop(job, bytes: bytesOnDisk(job.id))
                } else {
                    emitOnce(job, .failed(
                        id: job.id,
                        generation: job.generation,
                        error: TransferError.map(error, traceID: job.id),
                        resumeRelativePath: writeResume(id: job.id, offset: position)
                    ))
                }
                return
            }
            let head = download.head
            if head.statusCode == 200, position > 0 {
                pipe.emit(.resumeFailed(id: job.id, generation: job.generation, cause: .responseResetRangeNotFromZero))
                if !restartAllowed {
                    emitOnce(job, .failed(
                        id: job.id,
                        generation: job.generation,
                        error: TransferError.make(
                            code: .serverCanceled,
                            message: "服务器忽略了区间",
                            traceID: job.id,
                            httpCode: 200,
                            retryable: false
                        ),
                        resumeRelativePath: nil
                    ))
                    StorageLayout.remove(partialURL(job.id))
                    return
                }
                restartAllowed = false
                download.cancel()
                StorageLayout.remove(partialURL(job.id))
                position = 0
                continue
            }
            if head.statusCode != 200 && head.statusCode != 206 {
                emitOnce(job, .failed(
                    id: job.id,
                    generation: job.generation,
                    error: TransferError.http(head.statusCode, traceID: job.id),
                    resumeRelativePath: nil
                ))
                StorageLayout.remove(partialURL(job.id))
                return
            }
            if let start = head.contentRangeStart, start != position {
                pipe.emit(.resumeFailed(id: job.id, generation: job.generation, cause: .rangeNotSatisfiable))
                if !restartAllowed {
                    emitOnce(job, .failed(
                        id: job.id,
                        generation: job.generation,
                        error: TransferError.make(
                            code: .serverCanceled,
                            message: "响应区间起点不一致",
                            traceID: job.id,
                            httpCode: head.statusCode,
                            cause: .rangeNotSatisfiable,
                            retryable: false
                        ),
                        resumeRelativePath: nil
                    ))
                    return
                }
                restartAllowed = false
                download.cancel()
                StorageLayout.remove(partialURL(job.id))
                position = 0
                continue
            }
            let fingerprint = ContentFingerprint(
                eTag: head.headers["etag"] ?? head.headers["ETag"],
                lastModified: head.headers["last-modified"] ?? head.headers["Last-Modified"],
                contentLength: head.resourceTotal ?? (head.statusCode == 200 ? head.totalLength ?? -1 : -1),
                acceptRanges: true,
                isChunked: false
            )
            pipe.emit(.connected(id: job.id, generation: job.generation, fingerprint: fingerprint))
            let total = fingerprint.contentLength
            do {
                let written = try await write(
                    download.body,
                    id: job.id,
                    appending: position > 0,
                    total: total,
                    job: job,
                    cancel: download.cancel
                )
                if Task.isCancelled || isStopping(job.id) {
                    emitStop(job, bytes: written)
                    return
                }
                if let expected = head.totalLength, written - position != expected, position > 0 {
                    // 206 的正文长度是这一段，不是整个文件。
                }
                if let expected = head.totalLength {
                    let bodyBytes = written - (position > 0 ? position : 0)
                    if bodyBytes != expected {
                        emitOnce(job, .failed(
                            id: job.id,
                            generation: job.generation,
                            error: TransferError.make(code: .unknown, message: "正文长度不符", traceID: job.id),
                            resumeRelativePath: writeResume(id: job.id, offset: written)
                        ))
                        return
                    }
                }
                emitOnce(job, .finished(
                    id: job.id,
                    generation: job.generation,
                    temporaryFile: partialURL(job.id),
                    totalBytes: total >= 0 ? total : written,
                    headers: head.headers
                ))
            } catch is CancellationError {
                emitStop(job, bytes: bytesOnDisk(job.id))
            } catch {
                if isStopping(job.id) {
                    emitStop(job, bytes: bytesOnDisk(job.id))
                } else {
                    emitOnce(job, .failed(
                        id: job.id,
                        generation: job.generation,
                        error: TransferError.map(error, traceID: job.id),
                        resumeRelativePath: writeResume(id: job.id, offset: bytesOnDisk(job.id))
                    ))
                }
            }
            return
        }
        emitStop(job, bytes: bytesOnDisk(job.id))
    }

    private func write(
        _ body: AsyncThrowingStream<Data, Error>,
        id: String,
        appending: Bool,
        total: Int64,
        job: TransportJob,
        cancel: @escaping @Sendable () -> Void
    ) async throws -> Int64 {
        let url = partialURL(id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !appending || !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: Data())
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        if appending {
            try handle.seekToEnd()
        } else {
            try handle.truncate(atOffset: 0)
        }
        var written = Int64(try handle.offset())
        try await withTaskCancellationHandler {
            for try await chunk in body {
                if Task.isCancelled {
                    throw CancellationError()
                }
                try handle.write(contentsOf: chunk)
                try handle.synchronize()
                written = Int64(try handle.offset())
                pipe.emit(.progress(id: id, generation: job.generation, downloadedBytes: written, totalBytes: total))
            }
        } onCancel: {
            cancel()
        }
        return written
    }

    private func emitStop(_ job: TransportJob, bytes: Int64) {
        let resume = writeResume(id: job.id, offset: bytes)
        emitOnce(job, .stopped(id: job.id, generation: job.generation, resumeRelativePath: resume, downloadedBytes: bytes))
    }

    private func emitOnce(_ job: TransportJob, _ event: TransportEvent) {
        lock.lock()
        let token = key(job)
        if delivered.contains(token) {
            lock.unlock()
            return
        }
        delivered.insert(token)
        lock.unlock()
        pipe.emit(event)
    }

    private func isStopping(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopping.contains(id)
    }

    private func readOffset(_ job: TransportJob) -> Int64? {
        guard let relative = job.resumeRelativePath else { return 0 }
        let url = StorageLayout.url(root: root, relative: relative)
        guard let data = try? Data(contentsOf: url),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let offset = object["offset"] as? Int64 ?? (object["offset"] as? NSNumber)?.int64Value else {
            return nil
        }
        return max(offset, 0)
    }

    private func writeResume(id: String, offset: Int64) -> String {
        let relative = StorageLayout.resumeRelative(id: id)
        let url = StorageLayout.url(root: root, relative: relative)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try? PropertyListSerialization.data(fromPropertyList: ["offset": NSNumber(value: offset)], format: .binary, options: 0)
        try? data?.write(to: url, options: .atomic)
        return relative
    }

    private func bytesOnDisk(_ id: String) -> Int64 {
        let url = partialURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        return StorageLayout.fileSize(url)
    }

    private func partialURL(_ id: String) -> URL {
        StorageLayout.url(root: root, relative: StorageLayout.partialRelative(id: id))
    }

    private func key(_ job: TransportJob) -> String {
        "\(job.id)#\(job.generation)"
    }
}
