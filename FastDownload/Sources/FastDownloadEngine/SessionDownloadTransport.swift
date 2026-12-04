import Foundation
import FastDownloadCore

/// 一条任务一个 `URLSessionDownloadTask`。iOS 使用后台会话，macOS 使用普通会话跑不依赖后台的路径。
public final class SessionDownloadTransport: NSObject, URLSessionDownloadDelegate, DownloadTransport, @unchecked Sendable {
    /// 保存系统传入的完成回调，等后台会话事件结束后再调用。
    /// - Parameters:
    ///   - identifier: 后台会话标识。
    ///   - completionHandler: 系统要求在事件处理完后调用。
    public static func handleEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) {
        SessionHub.shared.store(identifier: identifier, handler: completionHandler)
    }

    private let root: URL
    private let pipe = EventPipe()
    private var session: URLSession!
    private let identifier: String
    private let lock = NSLock()
    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var jobs: [String: TransportJob] = [:]
    private var generations: [String: Int64] = [:]
    private var stopping: Set<String> = []
    private var delivered: Set<String> = []
    private var resumeAttempt: Set<String> = []
    private var usingResume: Set<String> = []
    private var bytes: [String: Int64] = [:]

    /// 创建一条任务一个下载任务的会话。iOS 使用后台配置，其他平台使用默认配置。
    /// - Parameters:
    ///   - namespace: 写进会话标识，用来和系统回调对上。
    ///   - root: 断点和临时文件所在的下载根目录。
    public init(namespace: String, root: URL) {
        self.root = root
        let bundle = Bundle.main.bundleIdentifier ?? "fastdownload"
        let identifier = "\(bundle).fastdownload.\(namespace)"
        self.identifier = identifier
        super.init()
        let configuration: URLSessionConfiguration
        #if os(iOS)
        configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        #else
        configuration = URLSessionConfiguration.default
        #endif
        configuration.allowsCellularAccess = true
        configuration.waitsForConnectivity = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "fastdownload.session.\(namespace)"
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        SessionHub.shared.attach(identifier: identifier, transport: self)
    }

    public func setEventHandler(_ handler: @escaping @Sendable (TransportEvent) -> Void) {
        pipe.set(handler)
    }

    public func prepare() async -> Set<String> {
        await withCheckedContinuation { continuation in
            session.getAllTasks { [weak self] tasks in
                guard let self else {
                    continuation.resume(returning: [])
                    return
                }
                var ids: Set<String> = []
                self.lock.lock()
                for task in tasks {
                    guard let id = task.taskDescription, !id.isEmpty else { continue }
                    ids.insert(id)
                    self.tasks[id] = task as? URLSessionDownloadTask
                    self.generations[id] = 0
                }
                self.lock.unlock()
                continuation.resume(returning: ids)
            }
        }
    }

    public func start(_ job: TransportJob) {
        lock.lock()
        jobs[job.id] = job
        generations[job.id] = job.generation
        delivered.remove(token(job.id, job.generation))
        stopping.remove(job.id)
        lock.unlock()
        let task: URLSessionDownloadTask
        if let relative = job.resumeRelativePath,
           let data = try? Data(contentsOf: StorageLayout.url(root: root, relative: relative)) {
            task = session.downloadTask(withResumeData: data)
            lock.lock()
            usingResume.insert(job.id)
            lock.unlock()
        } else {
            var request = URLRequest(url: job.url)
            for (name, value) in job.headers {
                request.setValue(value, forHTTPHeaderField: name)
            }
            task = session.downloadTask(with: request)
        }
        task.taskDescription = job.id
        lock.lock()
        tasks[job.id] = task
        lock.unlock()
        task.resume()
    }

    public func requestStop(id: String) {
        lock.lock()
        let task = tasks[id]
        let generation = generations[id] ?? 0
        stopping.insert(id)
        let already = delivered.contains(token(id, generation))
        lock.unlock()
        guard let task, !already else {
            if !already {
                emitStopped(id: id, generation: generation, resume: nil, bytes: currentBytes(id))
            }
            return
        }
        if task.state == .completed {
            return
        }
        task.cancel(byProducingResumeData: { [weak self] data in
            guard let self else { return }
            let relative = data.flatMap { self.writeResume(id: id, data: $0) }
            self.emitStopped(id: id, generation: generation, resume: relative, bytes: self.currentBytes(id))
        })
    }

    public func contentLength(url: URL, headers: [String: String]) async -> Int64 {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 15
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return -1
            }
            return http.expectedContentLength >= 0 ? http.expectedContentLength : -1
        } catch {
            return -1
        }
    }

    public func shutdown() {
        session.invalidateAndCancel()
        SessionHub.shared.detach(identifier: identifier)
    }

    /// 把系统进度转成传输事件。总长度未知时记为 -1。
    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let id = downloadTask.taskDescription else { return }
        lock.lock()
        bytes[id] = totalBytesWritten
        let generation = generations[id] ?? 0
        lock.unlock()
        let total = totalBytesExpectedToWrite == NSURLSessionTransferSizeUnknown ? -1 : totalBytesExpectedToWrite
        pipe.emit(.progress(id: id, generation: generation, downloadedBytes: totalBytesWritten, totalBytes: total))
    }

    /// 把系统临时文件复制到库自己的位置，再发出完成事件。非成功状态码改为失败。
    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let id = downloadTask.taskDescription else { return }
        let generation = generation(id)
        let staging = StorageLayout.url(root: root, relative: StorageLayout.partialRelative(id: id))
        do {
            try FileManager.default.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
            StorageLayout.remove(staging)
            try FileManager.default.copyItem(at: location, to: staging)
        } catch {
            emitFailure(id: id, generation: generation, error: TransferError.map(error, traceID: id), resume: nil)
            return
        }
        let http = downloadTask.response as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        if !(200...299).contains(status) {
            StorageLayout.remove(staging)
            emitFailure(id: id, generation: generation, error: TransferError.http(status, traceID: id), resume: nil)
            return
        }
        var headers: [String: String] = [:]
        http?.allHeaderFields.forEach { key, value in
            if let name = key as? String, let text = value as? String {
                headers[name] = text
            }
        }
        let total = http?.expectedContentLength ?? -1
        emitOnce(id: id, generation: generation, .finished(
            id: id,
            generation: generation,
            temporaryFile: staging,
            totalBytes: total >= 0 ? total : StorageLayout.fileSize(staging),
            headers: headers
        ))
        lock.lock()
        usingResume.remove(id)
        tasks[id] = nil
        lock.unlock()
    }

    /// 处理取消、失败和一次断点重试。主动停止时的取消不在这里再发终态。
    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = task.taskDescription else { return }
        let ns = error as NSError
        let generation = generation(id)
        if ns.code == NSURLErrorCancelled, isStopping(id) {
            return
        }
        if ns.code == NSURLErrorCancelled {
            if let data = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                let relative = writeResume(id: id, data: data)
                emitStopped(id: id, generation: generation, resume: relative, bytes: currentBytes(id))
            }
            return
        }
        if let data = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            let relative = writeResume(id: id, data: data)
            emitFailure(id: id, generation: generation, error: TransferError.map(error, traceID: id), resume: relative)
            return
        }
        if isUsingResume(id), !didRetryResume(id), !Self.isNetwork(ns) {
            markResumeRetried(id)
            clearResume(id: id)
            pipe.emit(.resumeFailed(id: id, generation: generation, cause: .infoDirty))
            restartWithoutResume(id: id)
            return
        }
        emitFailure(id: id, generation: generation, error: TransferError.map(error, traceID: id), resume: nil)
    }

    /// 后台事件已经交完，调用应用转发过来的完成回调。
    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        SessionHub.shared.take(identifier: identifier)?()
    }

    private func restartWithoutResume(id: String) {
        lock.lock()
        let job = jobs[id]
        usingResume.remove(id)
        lock.unlock()
        guard let job else { return }
        var request = URLRequest(url: job.url)
        job.headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        let task = session.downloadTask(with: request)
        task.taskDescription = id
        lock.lock()
        tasks[id] = task
        lock.unlock()
        task.resume()
    }

    private func emitStopped(id: String, generation: Int64, resume: String?, bytes: Int64) {
        emitOnce(id: id, generation: generation, .stopped(
            id: id,
            generation: generation,
            resumeRelativePath: resume,
            downloadedBytes: bytes
        ))
    }

    private func emitFailure(id: String, generation: Int64, error: DownloadError, resume: String?) {
        emitOnce(id: id, generation: generation, .failed(
            id: id,
            generation: generation,
            error: error,
            resumeRelativePath: resume
        ))
    }

    private func emitOnce(id: String, generation: Int64, _ event: TransportEvent) {
        lock.lock()
        let token = token(id, generation)
        if delivered.contains(token) {
            lock.unlock()
            return
        }
        delivered.insert(token)
        tasks[id] = nil
        lock.unlock()
        pipe.emit(event)
    }

    private func writeResume(id: String, data: Data) -> String {
        let relative = StorageLayout.resumeRelative(id: id)
        let url = StorageLayout.url(root: root, relative: relative)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        return relative
    }

    private func clearResume(id: String) {
        StorageLayout.remove(StorageLayout.url(root: root, relative: StorageLayout.resumeRelative(id: id)))
    }

    private func generation(_ id: String) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return generations[id] ?? 0
    }

    private func currentBytes(_ id: String) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return bytes[id] ?? 0
    }

    private func isStopping(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopping.contains(id)
    }

    private func isUsingResume(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return usingResume.contains(id)
    }

    private func didRetryResume(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return resumeAttempt.contains(id)
    }

    private func markResumeRetried(_ id: String) {
        lock.lock()
        resumeAttempt.insert(id)
        lock.unlock()
    }

    private func token(_ id: String, _ generation: Int64) -> String {
        "\(id)#\(generation)"
    }

    private static func isNetwork(_ error: NSError) -> Bool {
        guard error.domain == NSURLErrorDomain else { return false }
        let codes: Set<Int> = [
            NSURLErrorNotConnectedToInternet,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorTimedOut,
            NSURLErrorCannotFindHost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorCannotConnectToHost,
            NSURLErrorDataNotAllowed,
            NSURLErrorInternationalRoamingOff,
        ]
        return codes.contains(error.code)
    }
}

/// 后台会话的完成回调。应用必须把系统回调交到这里，库自己收不到。
final class SessionHub: @unchecked Sendable {
    static let shared = SessionHub()
    private let lock = NSLock()
    private var handlers: [String: @Sendable () -> Void] = [:]
    private var transports: [String: SessionDownloadTransport] = [:]

    /// 先记住系统给的完成回调。会话可能此刻还没创建。
    func store(identifier: String, handler: @escaping @Sendable () -> Void) {
        lock.lock()
        handlers[identifier] = handler
        lock.unlock()
    }

    /// 把已经创建的传输和会话标识对上。
    func attach(identifier: String, transport: SessionDownloadTransport) {
        lock.lock()
        transports[identifier] = transport
        lock.unlock()
    }

    /// 传输关闭后不再保留这个标识。
    func detach(identifier: String) {
        lock.lock()
        transports[identifier] = nil
        lock.unlock()
    }

    /// 取出并清掉完成回调。每个标识只应调用一次。
    func take(identifier: String) -> (@Sendable () -> Void)? {
        lock.lock()
        let handler = handlers.removeValue(forKey: identifier)
        lock.unlock()
        return handler
    }
}
