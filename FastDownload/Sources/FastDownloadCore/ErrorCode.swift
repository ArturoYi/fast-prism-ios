/// 稳定的数字错误码。已有数值不再改，新原因只追加新整数。
public enum ErrorCode: Int, Sendable, Equatable, Hashable, Codable, CaseIterable {
    /// 无法归类的失败。
    case unknown = 0
    /// 域名无法解析。
    case unknownHost = 3
    /// 连接或读取超时。
    case connectionTimeout = 4
    /// HTTP 404。
    case httpNotFound = 5
    /// HTTP 403。
    case httpForbidden = 6
    /// 当前没有可用网络。
    case noNetwork = 7
    /// 目标文件无法创建。
    case fileNotCreated = 10
    /// HTTP 412，续传前置条件不成立。
    case httpPreconditionFailed = 12
    /// 服务器主动结束了这次传输。
    case serverCanceled = 13
    /// 摘要与请求或响应头不一致。
    case invalidContentHash = 20
    /// 目标路径解析到了根目录之外。
    case securityPathTraversal = 21
    /// 写入过程中的输入输出错误。
    case writeIOError = 22
    /// 传输被中断，断点仍可保留。
    case interrupted = 23
    /// 调用方或系统取消。
    case cancelled = 24
    /// 预分配目标空间失败。
    case fileAllocationFailed = 30
    /// 磁盘空间不足。
    case noStorageSpace = 31

    /// 默认是否允许再试。单次失败可以用 `DownloadError.retryable` 覆盖。
    public var retryable: Bool {
        switch self {
        case .unknown, .unknownHost, .connectionTimeout, .noNetwork, .serverCanceled, .writeIOError:
            return true
        case .httpNotFound, .httpForbidden, .fileNotCreated, .httpPreconditionFailed,
             .invalidContentHash, .securityPathTraversal, .interrupted, .cancelled,
             .fileAllocationFailed, .noStorageSpace:
            return false
        }
    }
}

/// 续传没有从约定位置继续的原因。它和最终错误分开记录。
public enum ResumeFailedCause: String, Sendable, Equatable, Hashable, Codable {
    /// 记录损坏或字段互相矛盾。
    case infoDirty
    /// 记录还在，但临时文件不存在。
    case fileNotExist
    /// 目标不能按偏移写入。
    case outputStreamNotSupport
    /// ETag 变了。
    case responseEntityTagChanged
    /// 前置条件失败。
    case responsePreconditionFailed
    /// 新建的区间响应不是从 0 开始。
    case responseCreatedRangeNotFromZero
    /// 要求从头下载时，区间却不是从 0 开始。
    case responseResetRangeNotFromZero
    /// 总长度变了。
    case contentLengthChanged
    /// Last-Modified 变了。
    case lastModifiedChanged
    /// 服务器无法满足请求的区间。
    case rangeNotSatisfiable
}

/// 一次下载调用结束时的终态。成功、失败和文件忙都从这里区分。
public enum TerminalCause: String, Sendable, Equatable, Hashable, Codable {
    /// 字节已经写到目标路径。
    case completed
    /// 以错误结束。
    case error
    /// 同一目标正在被另一条任务写入。
    case fileBusy
    /// 同一条任务已经在传输。
    case sameTaskBusy
    /// 预分配失败。
    case preAllocateFailed
}

/// 一次可记录的下载失败。
public struct DownloadError: Sendable, Equatable, Hashable {
    /// 稳定错误码。
    public var code: ErrorCode
    /// 给人看的说明，不能为空。
    public var message: String
    /// 关联这次失败的追踪标识，通常是任务标识。
    public var traceID: String
    /// 有 HTTP 状态时记录 100 到 599，否则为 nil。
    public var httpCode: Int?
    /// 续传没有从约定位置继续时的原因。和最终错误分开。
    public var resumeFailedCause: ResumeFailedCause?
    /// 这次失败是否允许再试。未传入时沿用错误码的默认值。
    public var retryable: Bool

    /// 记录一次失败。说明和追踪标识不能为空，HTTP 状态必须落在 100 到 599。
    /// - Parameters:
    ///   - code: 稳定错误码。
    ///   - message: 给人看的说明。
    ///   - traceID: 追踪标识，通常是任务标识。
    ///   - httpCode: 可选的 HTTP 状态。
    ///   - resumeFailedCause: 续传未按约定继续时的原因。
    ///   - retryable: 覆盖错误码的默认可重试性。为空时沿用错误码。
    /// - Throws: 说明、追踪标识或 HTTP 状态不合法。
    public init(
        code: ErrorCode,
        message: String,
        traceID: String,
        httpCode: Int? = nil,
        resumeFailedCause: ResumeFailedCause? = nil,
        retryable: Bool? = nil
    ) throws {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let trace = traceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw DownloadFailure.invalidArgument("错误说明不能为空")
        }
        guard !trace.isEmpty else {
            throw DownloadFailure.invalidArgument("traceID 不能为空")
        }
        if let httpCode, !(100...599).contains(httpCode) {
            throw DownloadFailure.invalidArgument("httpCode 不合法")
        }
        self.code = code
        self.message = text
        self.traceID = trace
        self.httpCode = httpCode
        self.resumeFailedCause = resumeFailedCause
        self.retryable = retryable ?? code.retryable
    }
}

/// 入队参数不合法，传输失败，或状态迁移不在白名单里。
public enum DownloadFailure: Error, Sendable, Equatable {
    /// 调用方传入的参数不合法，附带说明。
    case invalidArgument(String)
    /// 传输或校验失败，原因见错误码。
    case failed(ErrorCode)
    /// 请求的状态迁移不在白名单里。
    case illegalTransition(from: Status, to: Status)
}
