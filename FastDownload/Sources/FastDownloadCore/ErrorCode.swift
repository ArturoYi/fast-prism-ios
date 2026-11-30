/// 稳定的数字错误码。code 发布后不再改，也不把旧值挪给别的错误。
public enum ErrorCode: Int, Sendable, Equatable, Codable {
    case unknown = 0
    case unknownHost = 3
    case connectionTimeout = 4
    case httpNotFound = 5
    case httpForbidden = 6
    case noNetwork = 7
    case fileNotCreated = 10
    case httpPreconditionFailed = 12
    case invalidContentHash = 20
    case securityPathTraversal = 21
    case writeIOError = 22
    case cancelled = 24

    /// 默认是否允许再试。调用方可以自己决定要不要重试。
    public var retryable: Bool {
        switch self {
        case .unknown, .unknownHost, .connectionTimeout, .noNetwork, .writeIOError:
            return true
        case .httpNotFound, .httpForbidden, .fileNotCreated, .httpPreconditionFailed,
             .invalidContentHash, .securityPathTraversal, .cancelled:
            return false
        }
    }
}

/// 入队参数不合法，或传输过程失败。
public enum DownloadFailure: Error, Sendable, Equatable {
    case invalidArgument(String)
    case failed(ErrorCode)
}
