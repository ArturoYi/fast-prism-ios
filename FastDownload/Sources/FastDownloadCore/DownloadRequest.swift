import Foundation

/// 创建一条下载任务所需的参数。地址只允许 http 和 https，目标必须留在根目录里。
public struct DownloadRequest: Sendable, Equatable {
    /// 下载地址。只允许 http 和 https。
    public var url: URL
    /// 参与任务标识的地址文本，不把 URL 重新编码。
    public var urlText: String
    /// 根目录下的相对路径。
    public var destination: Destination
    /// 调用方请求头。`Range`、`If-Match`、`If-Range` 和 `Host` 由引擎填写。
    public var headers: [String: String]
    /// 调度优先级。本期不按它插队，查询时用来排序。
    public var priority: Priority
    /// 分组标识，不能为空。
    public var groupID: String
    /// 调用方标签。适配器可以用它认领任务。
    public var tags: [String: String]
    /// 这条任务允许的网络。
    public var networkType: NetworkType
    /// 队列里已经有相同任务时怎么处理。
    public var enqueueAction: EnqueueAction
    /// 希望使用的连接数。本期传输固定为 1，这个值照常保存。
    public var connectionCount: Int?
    /// 读缓冲字节数，必须大于 0。
    public var bufferSize: Int
    /// 进度回调的最小间隔。nil 时用 300 毫秒。
    public var progressIntervalMillis: Int64?
    /// 速度上限。后台传输本期不限速，这个值照常保存。
    public var speedLimit: Int64?
    /// 完成前的校验。没有时不核对摘要。
    public var integrity: IntegritySpec?
    /// 自动重试策略。
    public var retryPolicy: RetryPolicy
    /// 入队后是否立刻排队。
    public var downloadOnEnqueue: Bool
    /// 调用方附加字段，引擎不解释。
    public var extras: [String: String]
    /// 外部写出地址。本期不读取，照常保存。
    public var outputURI: String?

    /// 用相对路径创建请求。路径必须留在根目录里。
    /// - Parameters:
    ///   - url: 只允许 http 和 https。
    ///   - relativePath: 根目录下的相对路径，不能以分隔符开头，也不能包含 `.` 或 `..`。
    /// - Throws: 地址、路径、请求头或数值约束不合法。
    public init(
        url: URL,
        relativePath: String,
        headers: [String: String] = [:],
        priority: Priority = Defaults.priority,
        groupID: String = Defaults.group,
        tags: [String: String] = [:],
        networkType: NetworkType = Defaults.networkType,
        enqueueAction: EnqueueAction = Defaults.enqueueAction,
        connectionCount: Int? = nil,
        bufferSize: Int = Defaults.bufferSize,
        progressIntervalMillis: Int64? = nil,
        speedLimit: Int64? = nil,
        integrity: IntegritySpec? = nil,
        retryPolicy: RetryPolicy? = nil,
        downloadOnEnqueue: Bool = Defaults.downloadOnEnqueue,
        extras: [String: String] = [:],
        outputURI: String? = nil
    ) throws {
        try self.init(
            url: url,
            destination: try Destination(relativePath),
            headers: headers,
            priority: priority,
            groupID: groupID,
            tags: tags,
            networkType: networkType,
            enqueueAction: enqueueAction,
            connectionCount: connectionCount,
            bufferSize: bufferSize,
            progressIntervalMillis: progressIntervalMillis,
            speedLimit: speedLimit,
            integrity: integrity,
            retryPolicy: retryPolicy,
            downloadOnEnqueue: downloadOnEnqueue,
            extras: extras,
            outputURI: outputURI
        )
    }

    /// 用已经校验过的目标创建请求。
    /// - Parameters:
    ///   - url: 只允许 http 和 https。
    ///   - destination: 根目录下的相对路径。
    ///   - urlText: 参与任务标识的地址原文。为空时使用 `url.absoluteString`。
    /// - Throws: 地址、请求头或数值约束不合法。
    public init(
        url: URL,
        destination: Destination,
        headers: [String: String] = [:],
        priority: Priority = Defaults.priority,
        groupID: String = Defaults.group,
        tags: [String: String] = [:],
        networkType: NetworkType = Defaults.networkType,
        enqueueAction: EnqueueAction = Defaults.enqueueAction,
        connectionCount: Int? = nil,
        bufferSize: Int = Defaults.bufferSize,
        progressIntervalMillis: Int64? = nil,
        speedLimit: Int64? = nil,
        integrity: IntegritySpec? = nil,
        retryPolicy: RetryPolicy? = nil,
        downloadOnEnqueue: Bool = Defaults.downloadOnEnqueue,
        extras: [String: String] = [:],
        outputURI: String? = nil,
        urlText: String? = nil
    ) throws {
        try Self.validate(url: url)
        try Self.validate(headers: headers)
        let group = groupID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !group.isEmpty else {
            throw DownloadFailure.invalidArgument("分组不能为空")
        }
        if let connectionCount, !(1...Defaults.maxBlocksCap).contains(connectionCount) {
            throw DownloadFailure.invalidArgument("连接数必须在 1 到 8 之间")
        }
        guard bufferSize > 0 else {
            throw DownloadFailure.invalidArgument("读缓冲必须大于 0")
        }
        if let progressIntervalMillis, progressIntervalMillis < 0 {
            throw DownloadFailure.invalidArgument("进度间隔不能为负")
        }
        if let speedLimit {
            _ = try BytesPerSecond(speedLimit)
        }
        if let outputURI {
            let text = outputURI.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                throw DownloadFailure.invalidArgument("outputURI 不能为空")
            }
            guard !outputURI.contains("\n"), !outputURI.contains("\r") else {
                throw DownloadFailure.invalidArgument("outputURI 不能包含换行")
            }
        }
        self.url = url
        self.urlText = urlText ?? url.absoluteString
        self.destination = destination
        self.headers = headers
        self.priority = priority
        self.groupID = group
        self.tags = tags
        self.networkType = networkType
        self.enqueueAction = enqueueAction
        self.connectionCount = connectionCount
        self.bufferSize = bufferSize
        self.progressIntervalMillis = progressIntervalMillis
        self.speedLimit = speedLimit
        self.integrity = integrity
        self.retryPolicy = try retryPolicy ?? RetryPolicy()
        self.downloadOnEnqueue = downloadOnEnqueue
        self.extras = extras
        self.outputURI = outputURI
    }

    /// 只接受带主机、不带用户信息的 http 和 https。
    /// - Parameter url: 待检查的地址。
    /// - Throws: 协议、主机或用户信息不合法。
    public static func validate(url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw DownloadFailure.invalidArgument("地址不合法")
        }
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw DownloadFailure.invalidArgument("地址只允许 http 和 https")
        }
        guard let host = components.host, !host.isEmpty else {
            throw DownloadFailure.invalidArgument("地址缺少主机")
        }
        guard components.user == nil, components.password == nil else {
            throw DownloadFailure.invalidArgument("地址不能带用户信息")
        }
    }

    private static let reservedHeaders: Set<String> = ["range", "if-match", "if-range", "host"]

    /// 拒绝空名字、换行，以及引擎自己填写的 `Range`、`If-Match`、`If-Range`、`Host`。
    /// - Parameter headers: 调用方请求头。
    /// - Throws: 有保留头、空名字或换行。
    public static func validate(headers: [String: String]) throws {
        for (name, value) in headers {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DownloadFailure.invalidArgument("请求头名字不能为空")
            }
            guard !name.contains("\r"), !name.contains("\n"), !value.contains("\r"), !value.contains("\n") else {
                throw DownloadFailure.invalidArgument("请求头不能包含换行")
            }
            guard !reservedHeaders.contains(trimmed.lowercased()) else {
                throw DownloadFailure.invalidArgument("\(trimmed) 由引擎填写")
            }
        }
    }
}
