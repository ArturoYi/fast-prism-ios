/// 下载任务的生命周期。raw value 与 Android 端对齐，发布后不再改。
public enum Status: Int, Sendable, Equatable, Codable, CaseIterable {
    /// 已登记，入队时没有要求立即下载。
    case added = 0
    /// 等待调度。
    case queued = 1
    /// 当前网络不满足要求。引擎尚未读取这个状态。
    case waitingNetwork = 2
    /// 正在把响应写入文件。
    case downloading = 3
    /// 调用方暂停。已写入的字节保留。
    case paused = 4
    /// 字节已经写到目标路径。
    case completed = 5
    /// 网络或写盘失败。已写入的字节保留。
    case failed = 6
    /// 调用方取消。已写入的字节保留。
    case cancelled = 7
    /// 移出队列。文件保留。
    case removed = 8
    /// 记录和目标文件都已删除。
    case deleted = 9
}
