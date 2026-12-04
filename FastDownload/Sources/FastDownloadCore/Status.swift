/// 下载任务的生命周期。数值发布后不再改，也不把旧值挪给新含义。
public enum Status: Int, Sendable, Equatable, Hashable, Codable, CaseIterable {
    /// 已登记，入队时没有要求立即下载。
    case added = 0
    /// 等待调度。
    case queued = 1
    /// 网络不满足，网络变化后再排队。
    case waitingNetwork = 2
    /// 正在写入。
    case downloading = 3
    /// 调用方暂停，断点保留。
    case paused = 4
    /// 字节已写到目标路径。
    case completed = 5
    /// 失败，断点保留，可以再排队。
    case failed = 6
    /// 调用方取消，断点和文件保留。
    case cancelled = 7
    /// 移出队列，目标文件保留。
    case removed = 8
    /// 记录、断点和目标文件都删除。
    case deleted = 9

    /// 排队、下载中、等待网络。已暂停和已登记不算还在下载。
    public var isActive: Bool {
        switch self {
        case .queued, .downloading, .waitingNetwork:
            return true
        case .added, .paused, .completed, .failed, .cancelled, .removed, .deleted:
            return false
        }
    }
}

/// 状态迁移白名单。相同状态只有排队和等待网络可以再次写入。
public enum StateMachine {
    /// 这条迁移是否在白名单里。
    /// - Parameters:
    ///   - from: 当前状态。
    ///   - to: 目标状态。
    public static func allows(from: Status, to: Status) -> Bool {
        allowed(from: from).contains(to)
    }

    /// 从当前状态可以直接到达的状态。
    /// - Parameter status: 当前状态。
    public static func allowed(from status: Status) -> Set<Status> {
        switch status {
        case .added:
            return [.queued, .removed, .deleted]
        case .queued:
            return [.queued, .waitingNetwork, .downloading, .paused, .cancelled, .removed, .deleted]
        case .waitingNetwork:
            return [.queued, .waitingNetwork, .downloading, .paused, .cancelled, .removed, .deleted]
        case .downloading:
            return [.queued, .waitingNetwork, .paused, .completed, .failed, .cancelled, .removed, .deleted]
        case .paused:
            return [.queued, .waitingNetwork, .cancelled, .removed, .deleted]
        case .failed:
            return [.queued, .waitingNetwork, .cancelled, .removed, .deleted]
        case .cancelled:
            return [.queued, .removed, .deleted]
        case .completed:
            return [.removed, .deleted]
        case .removed, .deleted:
            return []
        }
    }

    /// 不在白名单里时抛出 `DownloadFailure.illegalTransition`。
    /// - Parameters:
    ///   - from: 当前状态。
    ///   - to: 目标状态。
    /// - Throws: 迁移不被允许。
    public static func require(from: Status, to: Status) throws {
        guard allows(from: from, to: to) else {
            throw DownloadFailure.illegalTransition(from: from, to: to)
        }
    }
}
