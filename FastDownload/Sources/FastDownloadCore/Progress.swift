import Foundation

/// 一次探测得到的资源指纹。字符串保留响应头原文。
public struct ContentFingerprint: Sendable, Equatable, Hashable {
    /// 响应头 `ETag` 原文。
    public var eTag: String?
    /// 响应头 `Last-Modified` 原文。
    public var lastModified: String?
    /// 整个资源的长度。未知时为 -1。
    public var contentLength: Int64
    /// 响应是否声明接受区间请求。
    public var acceptRanges: Bool
    /// 是否分块传输。为真时总长度不可信。
    public var isChunked: Bool

    public init(
        eTag: String? = nil,
        lastModified: String? = nil,
        contentLength: Int64 = -1,
        acceptRanges: Bool = false,
        isChunked: Bool = false
    ) {
        self.eTag = eTag
        self.lastModified = lastModified
        self.contentLength = contentLength
        self.acceptRanges = acceptRanges
        self.isChunked = isChunked
    }
}

/// 单个分块已经下载的字节。单连接本期可以不发。
public struct BlockProgress: Sendable, Equatable, Hashable {
    /// 从 0 开始的块序号。
    public var index: Int
    /// 这一块已经写入的字节。
    public var downloadedBytes: Int64
    /// 这一块的总字节。
    public var totalBytes: Int64

    public init(index: Int, downloadedBytes: Int64, totalBytes: Int64) {
        self.index = index
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
    }
}

/// 一条任务对外报告的进度。总字节和剩余时间未知时为 -1。
public struct DownloadProgress: Sendable, Equatable, Hashable {
    /// 任务标识。
    public var recordID: String
    /// 界面上的已下载字节。
    public var downloadedBytes: Int64
    /// 整个资源的长度。未知时为 -1。
    public var totalBytes: Int64
    /// 当前速度，字节每秒。
    public var speedBps: Int64
    /// 预计剩余毫秒。未知或速度为 0 时为 -1。
    public var etaMillis: Int64
    /// 各分块进度。单连接时为空。
    public var blocks: [BlockProgress]

    public init(
        recordID: String,
        downloadedBytes: Int64,
        totalBytes: Int64,
        speedBps: Int64,
        etaMillis: Int64,
        blocks: [BlockProgress] = []
    ) {
        self.recordID = recordID
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.speedBps = speedBps
        self.etaMillis = etaMillis
        self.blocks = blocks
    }
}

/// 分块计划。本期文件传输固定一条连接，这里留给以后的新任务。
public struct DownloadBlock: Sendable, Equatable, Hashable {
    /// 从 0 开始的块序号。
    public var index: Int
    /// 含起始的字节偏移。
    public var startOffset: Int64
    /// 不含结束的字节偏移。
    public var endOffset: Int64

    public init(index: Int, startOffset: Int64, endOffset: Int64) {
        self.index = index
        self.startOffset = startOffset
        self.endOffset = endOffset
    }

    /// `endOffset - startOffset`。
    public var length: Int64 {
        endOffset - startOffset
    }
}

/// 按文件长度分块。调用方连接数优先，上限 8。第 0 块吸收余数。
public enum BlockSplitter {
    /// 决定块数。不能按偏移写入或长度不是正数时返回 1。
    /// - Parameters:
    ///   - totalBytes: 整个资源的长度。
    ///   - connectionHint: 调用方希望的连接数。为空时按文件长度自适应。
    ///   - supportSeek: 目标是否支持按偏移写入。
    /// - Returns: 1 到 8 之间，且不超过总字节数。
    public static func count(totalBytes: Int64, connectionHint: Int?, supportSeek: Bool) -> Int {
        guard totalBytes > 0, supportSeek else { return 1 }
        let adaptive: Int
        if totalBytes < 1_048_576 {
            adaptive = 1
        } else if totalBytes < 5_242_880 {
            adaptive = 2
        } else if totalBytes < 52_428_800 {
            adaptive = 3
        } else if totalBytes < 104_857_600 {
            adaptive = 4
        } else {
            adaptive = Defaults.maxBlocksPerTask
        }
        let chosen = min(connectionHint ?? adaptive, Defaults.maxBlocksCap)
        return Int(min(Int64(max(chosen, 1)), totalBytes))
    }

    /// 切成连续区间。第 0 块带上除不尽的余数。
    /// - Parameters:
    ///   - totalBytes: 整个资源的长度。不是正数时返回一个空区间。
    ///   - connectionHint: 调用方希望的连接数。
    ///   - supportSeek: 目标是否支持按偏移写入。
    public static func split(totalBytes: Int64, connectionHint: Int?, supportSeek: Bool) -> [DownloadBlock] {
        guard totalBytes > 0 else {
            return [DownloadBlock(index: 0, startOffset: 0, endOffset: 0)]
        }
        let pieces = count(totalBytes: totalBytes, connectionHint: connectionHint, supportSeek: supportSeek)
        let each = totalBytes / Int64(pieces)
        let remainder = totalBytes % Int64(pieces)
        var start: Int64 = 0
        return (0..<pieces).map { index in
            let length = index == 0 ? each + remainder : each
            let block = DownloadBlock(index: index, startOffset: start, endOffset: start + length)
            start += length
            return block
        }
    }
}

/// 进度通知的时间和字节两条线。第一次一定放行，完成前可以强制放行。
public struct ProgressThrottle: Sendable {
    /// 两次通知的最小间隔，毫秒。
    public var intervalMillis: Int64
    /// 两次通知的最小字节增量。
    public var minBytes: Int64
    private var lastEmitMillis: Int64?
    private var lastBytes: Int64 = -1

    public init(intervalMillis: Int64 = Defaults.progressIntervalMillis, minBytes: Int64 = Defaults.progressMinBytes) {
        self.intervalMillis = intervalMillis
        self.minBytes = minBytes
    }

    /// 是否应该发出这次进度。通过时记下时间和字节。
    /// - Parameters:
    ///   - downloadedBytes: 当前已下载字节。
    ///   - nowMillis: 当前时间，毫秒。
    ///   - force: 为真时忽略间隔，仍然更新内部记号。
    /// - Returns: 这次是否放行。
    public mutating func shouldEmit(downloadedBytes: Int64, nowMillis: Int64, force: Bool = false) -> Bool {
        let first = lastBytes < 0
        let bytesAdvanced = downloadedBytes - lastBytes >= minBytes
        let timeAdvanced = lastEmitMillis.map { nowMillis - $0 >= intervalMillis } ?? false
        guard force || first || bytesAdvanced || timeAdvanced else {
            return false
        }
        lastEmitMillis = nowMillis
        lastBytes = downloadedBytes
        return true
    }
}

/// 启动时对照文件和后台会话之后，一条记录要做的修改。
public enum StartupAction: Sendable, Equatable {
    /// 记录与磁盘一致，不改。
    case keep
    /// 接上仍在系统会话里的下载。
    case reattach
    /// 目标已经完整，从下载中补成完成。
    case complete
    /// 重新排队。`zeroProgress` 为真时清掉已下载字节和断点。
    case queue(zeroProgress: Bool)
    /// 有断点，但这次不自动开始。
    case pause
}

/// 创建下载器时看到的事实。清洗规则不使用 URLSession。
public struct StartupObservation: Sendable, Equatable {
    /// 记录里的状态。
    public var status: Status
    /// 记录里的总长度。未知时为 -1。
    public var totalBytes: Int64
    /// 最终路径上是否已有文件。
    public var targetExists: Bool
    /// 最终路径上的文件长度。
    public var targetLength: Int64
    /// 有校验时必须给出。nil 表示还没核对。
    public var digestMatches: Bool?
    /// 请求是否带了摘要规格。
    public var hasIntegrity: Bool
    /// 系统会话里是否仍有这条任务。
    public var sessionRunning: Bool
    /// 断点文件是否还在。
    public var resumeExists: Bool
    /// 临时文件是否还在。
    public var temporaryExists: Bool
    /// 这次创建是否允许自动开始。
    public var autoStart: Bool

    public init(
        status: Status,
        totalBytes: Int64,
        targetExists: Bool,
        targetLength: Int64,
        digestMatches: Bool?,
        hasIntegrity: Bool,
        sessionRunning: Bool,
        resumeExists: Bool,
        temporaryExists: Bool,
        autoStart: Bool
    ) {
        self.status = status
        self.totalBytes = totalBytes
        self.targetExists = targetExists
        self.targetLength = targetLength
        self.digestMatches = digestMatches
        self.hasIntegrity = hasIntegrity
        self.sessionRunning = sessionRunning
        self.resumeExists = resumeExists
        self.temporaryExists = temporaryExists
        self.autoStart = autoStart
    }
}

/// 启动时把磁盘和会话事实收成一条记录要做的修改。
public enum StartupReconcile {
    /// 根据启动时看到的文件和会话，决定保留、接上、完成、排队或暂停。
    /// - Parameter observation: 创建下载器时读到的事实。不访问 `URLSession`。
    public static func decide(_ observation: StartupObservation) -> StartupAction {
        if observation.status == .removed || observation.status == .deleted {
            return .keep
        }
        if observation.sessionRunning {
            return .reattach
        }
        if observation.status == .downloading, targetIsCommitted(observation) {
            return .complete
        }
        if observation.status == .completed {
            return completedIsIntact(observation) ? .keep : .queue(zeroProgress: false)
        }
        if observation.status == .downloading || observation.status == .waitingNetwork {
            if observation.resumeExists {
                return observation.autoStart ? .queue(zeroProgress: false) : .pause
            }
            return .queue(zeroProgress: true)
        }
        return .keep
    }

    /// 目标已经在最终路径上，并且长度和摘要都对得上，才从下载中补成完成。
    private static func targetIsCommitted(_ observation: StartupObservation) -> Bool {
        guard observation.targetExists else { return false }
        if observation.hasIntegrity {
            guard observation.digestMatches == true else { return false }
        }
        guard observation.totalBytes >= 0 else { return false }
        return observation.targetLength == observation.totalBytes
    }

    private static func completedIsIntact(_ observation: StartupObservation) -> Bool {
        guard observation.targetExists else { return false }
        if observation.totalBytes >= 0, observation.targetLength != observation.totalBytes {
            return false
        }
        if observation.hasIntegrity, observation.digestMatches != true {
            return false
        }
        return true
    }
}
