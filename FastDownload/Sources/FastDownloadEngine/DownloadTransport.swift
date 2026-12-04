import Foundation
import FastDownloadCore

/// 交给传输层的一条任务。世代用来丢掉过期回调。
public struct TransportJob: Sendable, Equatable {
    /// 任务标识。
    public var id: String
    /// 这一次启动的世代。旧回调携带更小的世代时要丢掉。
    public var generation: Int64
    /// 下载地址。
    public var url: URL
    /// 调用方请求头，不含引擎填写的区间头。
    public var headers: [String: String]
    /// 目标相对路径。
    public var relativePath: String
    /// 断点文件的相对路径。没有断点时为 nil。
    public var resumeRelativePath: String?

    public init(
        id: String,
        generation: Int64,
        url: URL,
        headers: [String: String],
        relativePath: String,
        resumeRelativePath: String?
    ) {
        self.id = id
        self.generation = generation
        self.url = url
        self.headers = headers
        self.relativePath = relativePath
        self.resumeRelativePath = resumeRelativePath
    }
}

/// 传输层回报的事件。调度只认这些事件，不接触 `URLSession`。
public enum TransportEvent: Sendable {
    /// 已写入的字节变化。总长度未知时由传输给出 -1。
    case progress(id: String, generation: Int64, downloadedBytes: Int64, totalBytes: Int64)
    /// 已经拿到响应指纹。
    case connected(id: String, generation: Int64, fingerprint: ContentFingerprint)
    /// 续传没有从约定位置继续。
    case resumeFailed(id: String, generation: Int64, cause: ResumeFailedCause)
    /// 调用方要求停止后的唯一终态。可以带上新的断点位置。
    case stopped(id: String, generation: Int64, resumeRelativePath: String?, downloadedBytes: Int64)
    /// 正文已落到临时文件，尚未换成最终路径。
    case finished(id: String, generation: Int64, temporaryFile: URL, totalBytes: Int64, headers: [String: String])
    /// 传输失败。断点位置可选。
    case failed(id: String, generation: Int64, error: DownloadError, resumeRelativePath: String?)
}

/// 一条任务对应一次传输。正式实现是后台会话，测试换假传输。
public protocol DownloadTransport: Sendable {
    /// 接上事件。启动前调用，错过的事件会补发。
    /// - Parameter handler: 传输线程上的事件回调。调度负责切回自己的隔离域。
    func setEventHandler(_ handler: @escaping @Sendable (TransportEvent) -> Void)
    /// 进程重启后，系统会话里仍在下载的任务标识。
    func prepare() async -> Set<String>
    /// 开始或续传这一条。同一标识的过期世代由调度丢掉。
    /// - Parameter job: 地址、世代和可选断点。
    func start(_ job: TransportJob)
    /// 停下这一条。结果通过事件送回，且只送一次终态。
    /// - Parameter id: 任务标识。
    func requestStop(id: String)
    /// 探测资源长度。未知或失败时返回 -1。
    /// - Parameters:
    ///   - url: 资源地址。
    ///   - headers: 调用方请求头。
    func contentLength(url: URL, headers: [String: String]) async -> Int64
    /// 停止接受新任务并取消进行中的传输。
    func shutdown()
}

/// 回调还没接上时先把事件留住，避免启动瞬间丢掉后台会话的通知。
final class EventPipe: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (TransportEvent) -> Void)?
    private var pending: [TransportEvent] = []

    func set(_ handler: @escaping @Sendable (TransportEvent) -> Void) {
        lock.lock()
        self.handler = handler
        let queued = pending
        pending.removeAll()
        lock.unlock()
        queued.forEach(handler)
    }

    func emit(_ event: TransportEvent) {
        lock.lock()
        let handler = handler
        if handler == nil {
            pending.append(event)
        }
        lock.unlock()
        handler?(event)
    }
}

/// 根目录下 `.fastdownload` 的记录、断点和临时文件位置。
enum StorageLayout {
    /// `.fastdownload` 目录。
    /// - Parameter root: 下载根目录。
    static func directory(_ root: URL) -> URL {
        root.appendingPathComponent(".fastdownload", isDirectory: true)
    }

    /// 该命名空间的二进制 plist。
    static func plist(root: URL, namespace: String) -> URL {
        directory(root).appendingPathComponent("\(namespace).plist")
    }

    /// 断点文件的相对路径。
    static func resumeRelative(id: String) -> String {
        ".fastdownload/resume/\(id).resume"
    }

    /// 单连接临时文件的相对路径。
    static func partialRelative(id: String) -> String {
        ".fastdownload/partial/\(id).part"
    }

    /// 传输工作目录的相对路径。
    static func workRelative(id: String) -> String {
        "work/\(id)"
    }

    /// 把相对路径接到根目录上。这里不检查是否越界。
    static func url(root: URL, relative: String) -> URL {
        relative.split(separator: "/").reduce(root) { partial, part in
            partial.appendingPathComponent(String(part))
        }
    }

    /// 文件长度。读不到时为 0。
    static func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    /// 删除文件。不存在时什么也不做。
    static func remove(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// 把系统错误和 HTTP 状态收成 `DownloadError`。
enum TransferError {
    /// 组装一条错误。说明不合法时改用固定文案。
    static func make(
        code: ErrorCode,
        message: String,
        traceID: String,
        httpCode: Int? = nil,
        cause: ResumeFailedCause? = nil,
        retryable: Bool? = nil
    ) -> DownloadError {
        if let error = try? DownloadError(
            code: code,
            message: message,
            traceID: traceID,
            httpCode: httpCode,
            resumeFailedCause: cause,
            retryable: retryable
        ) {
            return error
        }
        return try! DownloadError(code: code, message: "下载失败", traceID: traceID, retryable: retryable)
    }

    /// 把 `URLError`、磁盘错误和下载失败映射到稳定错误码。
    static func map(_ error: Error, traceID: String) -> DownloadError {
        if let failure = error as? DownloadFailure, case .failed(let code) = failure {
            return make(code: code, message: "下载失败", traceID: traceID)
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain || nsError.domain == NSPOSIXErrorDomain {
            if nsError.code == CocoaError.fileWriteOutOfSpace.rawValue || nsError.code == Int(POSIXError.ENOSPC.rawValue) {
                return make(code: .noStorageSpace, message: "存储空间不足", traceID: traceID, retryable: false)
            }
            return make(code: .writeIOError, message: "写入失败", traceID: traceID)
        }
        if let urlError = error as? URLError {
            let code: ErrorCode
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                code = .noNetwork
            case .timedOut:
                code = .connectionTimeout
            case .cannotFindHost, .dnsLookupFailed:
                code = .unknownHost
            case .cancelled:
                code = .cancelled
            case .cannotCreateFile:
                code = .fileNotCreated
            default:
                code = .unknown
            }
            return make(code: code, message: urlError.localizedDescription, traceID: traceID)
        }
        return make(code: .unknown, message: error.localizedDescription, traceID: traceID)
    }

    /// 按 HTTP 状态选择错误码。404、403、412 不可重试，5xx 默认可重试。
    static func http(_ status: Int, traceID: String) -> DownloadError {
        switch status {
        case 404:
            return make(code: .httpNotFound, message: "HTTP 404", traceID: traceID, httpCode: status, retryable: false)
        case 403:
            return make(code: .httpForbidden, message: "HTTP 403", traceID: traceID, httpCode: status, retryable: false)
        case 412:
            return make(code: .httpPreconditionFailed, message: "HTTP 412", traceID: traceID, httpCode: status, cause: .responsePreconditionFailed, retryable: false)
        case 408, 429, 500, 502, 503, 504:
            return make(code: .unknown, message: "HTTP \(status)", traceID: traceID, httpCode: status, retryable: true)
        default:
            let retryable = status >= 500
            return make(code: .unknown, message: "HTTP \(status)", traceID: traceID, httpCode: status, retryable: retryable)
        }
    }
}
