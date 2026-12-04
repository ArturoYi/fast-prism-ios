import Foundation

/// 请求、重试和传输共用的默认值。同一项只写在这里。
public enum Defaults {
    /// 默认分组和默认命名空间。
    public static let group = "default"
    /// 读缓冲字节数。
    public static let bufferSize = 8_192
    /// 同时下载的默认上限。
    public static let concurrentLimit = 4
    /// 自适应分块在大文件上选用的块数。
    public static let maxBlocksPerTask = 5
    /// 单任务连接数上限。
    public static let maxBlocksCap = 8
    /// 自动重试次数，不含第一次尝试。
    public static let maxRetryAttempts = 3
    /// 连接超时，毫秒。
    public static let connectTimeoutMillis = 15_000
    /// 读取超时，毫秒。
    public static let readTimeoutMillis = 30_000
    /// 退避倍数。每次等待相对上一次至少不缩短。
    public static let retryMultiplier = 2.0
    /// 抖动比例，取值 0 到 1。
    public static let retryJitter = 0.2
    /// 网络恢复后是否提前结束退避。
    public static let retryOnNetworkGain = true
    /// 入队后是否立刻排队下载。
    public static let downloadOnEnqueue = true
    /// 进度回调的最小间隔，毫秒。
    public static let progressIntervalMillis: Int64 = 300
    /// 进度回调的最小字节增量。
    public static let progressMinBytes: Int64 = 65_536
    /// 第一次重试前的等待，毫秒。
    public static let retryInitialDelayMillis: Int64 = 1_000
    /// 单次重试等待上限，毫秒。
    public static let retryMaxDelayMillis: Int64 = 30_000
    /// 默认请求头 `User-Agent`。
    public static let userAgent = "FastDownload/1.0"
    /// 默认优先级。
    public static let priority = Priority.normal
    /// 默认允许的网络。
    public static let networkType = NetworkType.all
    /// 队列里已有相同任务时的默认处理。
    public static let enqueueAction = EnqueueAction.updateAccordingly
    /// 内置文件适配器标识。
    public static let fileAdapterID = "file"

    /// 默认可自动重试的错误码。
    public static var retryableCodes: Set<ErrorCode> {
        Set(ErrorCode.allCases.filter(\.retryable))
    }
}

/// 调度优先级。数值越大越优先。本期调度不按它插队，只保存并用于查询排序。
public enum Priority: Int, Sendable, Equatable, Hashable, Comparable, Codable {
    /// 低优先级。
    case low = -1
    /// 普通优先级。
    case normal = 0
    /// 高优先级。
    case high = 1

    public static func < (lhs: Priority, rhs: Priority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// 允许开始下载的网络范围。
public enum NetworkType: String, Sendable, Equatable, Hashable, Codable {
    /// 任意可用网络。
    case all
    /// 不计费且不受限的网络。
    case unmetered
    /// 仅 Wi-Fi。判定与 `unmetered` 相同。
    case wifiOnly
}

/// 队列里已经有相同任务时怎么处理。
public enum EnqueueAction: String, Sendable, Equatable, Hashable, Codable {
    /// 停掉旧任务，删掉旧文件，再按新请求新建。
    case replaceExisting
    /// 已存在时只更新头、优先级、标签、重试和进度间隔，不改地址和路径。
    case updateAccordingly
    /// 已存在时直接返回原标识，不改记录。
    case doNotEnqueueIfExisting
    /// 目标被占用时在最后一个扩展名之前插入 ` (n)`。
    case incrementFileName
}

/// 大于 0 的速度上限，单位是字节每秒。后台传输本期不读取它。
public struct BytesPerSecond: Sendable, Equatable, Hashable {
    /// 字节每秒，必须大于 0。
    public var value: Int64

    public init(_ value: Int64) throws {
        guard value > 0 else {
            throw DownloadFailure.invalidArgument("速度必须大于 0")
        }
        self.value = value
    }
}

/// 失败后等待多久再试，以及最多再试几次。次数不含第一次尝试。
public struct RetryPolicy: Sendable, Equatable, Hashable {
    /// 最多自动重试几次，不含第一次尝试。
    public var maxAttempts: Int
    /// 第一次重试前等待的毫秒数。
    public var initialDelayMillis: Int64
    /// 每次等待相对上一次的倍数，至少为 1。
    public var multiplier: Double
    /// 单次等待上限，不能小于首次等待。
    public var maxDelayMillis: Int64
    /// 抖动幅度，0 到 1。随机单位取 0.5 时没有偏移。
    public var jitter: Double
    /// 网络恢复时是否不等待剩余退避。
    public var retryOnNetworkGain: Bool
    /// 允许自动重试的错误码。单次错误还可以用 `DownloadError.retryable` 关掉。
    public var retryableCodes: Set<ErrorCode>

    public init(
        maxAttempts: Int = Defaults.maxRetryAttempts,
        initialDelayMillis: Int64 = Defaults.retryInitialDelayMillis,
        multiplier: Double = Defaults.retryMultiplier,
        maxDelayMillis: Int64 = Defaults.retryMaxDelayMillis,
        jitter: Double = Defaults.retryJitter,
        retryOnNetworkGain: Bool = Defaults.retryOnNetworkGain,
        retryableCodes: Set<ErrorCode> = Defaults.retryableCodes
    ) throws {
        guard maxAttempts >= 0 else {
            throw DownloadFailure.invalidArgument("重试次数不能为负")
        }
        guard multiplier >= 1 else {
            throw DownloadFailure.invalidArgument("退避倍数必须大于等于 1")
        }
        guard (0...1).contains(jitter) else {
            throw DownloadFailure.invalidArgument("抖动必须在 0 到 1 之间")
        }
        guard initialDelayMillis >= 0 else {
            throw DownloadFailure.invalidArgument("首次等待不能为负")
        }
        guard maxDelayMillis >= initialDelayMillis else {
            throw DownloadFailure.invalidArgument("最长等待不能小于首次等待")
        }
        self.maxAttempts = maxAttempts
        self.initialDelayMillis = initialDelayMillis
        self.multiplier = multiplier
        self.maxDelayMillis = maxDelayMillis
        self.jitter = jitter
        self.retryOnNetworkGain = retryOnNetworkGain
        self.retryableCodes = retryableCodes
    }

    /// 第 `attempt` 次重试前要等待的毫秒数。`attempt` 从 1 开始。`randomUnit` 为 0.5 时没有抖动。
    public func delayMillis(attempt: Int, randomUnit: Double = Double.random(in: 0...1)) throws -> Int64 {
        guard attempt >= 1 else {
            throw DownloadFailure.invalidArgument("重试次序从 1 开始")
        }
        let growth = pow(multiplier, Double(attempt - 1))
        let capped = min(Double(initialDelayMillis) * growth, Double(maxDelayMillis))
        let delta = (randomUnit * 2 - 1) * jitter
        return Int64(max(0, (capped * (1 + delta)).rounded(.down)))
    }
}

/// 一次失败之后是等待网络、退避重试，还是直接失败。
public enum RetryStep: Sendable, Equatable {
    /// 网络恢复后再排队，不消耗重试次数。
    case waitForNetwork
    /// 等待 `delayMillis` 后重试，次数记为 `nextAttempts`。
    case backoff(delayMillis: Int64, nextAttempts: Int)
    /// 不再自动重试。
    case fail
}

/// 按策略决定这次失败之后怎么走。`randomUnit` 为 0.5 时没有抖动。
/// - Parameters:
///   - policy: 重试次数、退避和可重试错误码。
///   - error: 这一次失败。
///   - attemptsSoFar: 已经自动重试过的次数。
///   - randomUnit: 0 到 1 的抖动抽样。
/// - Returns: 等待网络、退避，或直接失败。
public func planRetry(
    policy: RetryPolicy,
    error: DownloadError,
    attemptsSoFar: Int,
    randomUnit: Double = 0.5
) -> RetryStep {
    if error.code == .noNetwork && policy.retryOnNetworkGain {
        return .waitForNetwork
    }
    let allowed = error.retryable && policy.retryableCodes.contains(error.code) && attemptsSoFar < policy.maxAttempts
    guard allowed else {
        return .fail
    }
    let next = attemptsSoFar + 1
    let delay = (try? policy.delayMillis(attempt: next, randomUnit: randomUnit)) ?? policy.initialDelayMillis
    return .backoff(delayMillis: delay, nextAttempts: next)
}

/// 完成前的校验。大小写不敏感。校验发生在最终文件出现之前。
public enum IntegritySpec: Sendable, Equatable, Hashable {
    /// 64 位十六进制 SHA-256。
    case sha256(String)
    /// 32 位十六进制 MD5。
    case md5(String)
    /// 用响应头 `Content-MD5` 核对。完成前必须已经看到这个头。
    case contentMD5

    /// 写进记录的文本。
    public var encoded: String {
        switch self {
        case .sha256(let hex):
            return "sha256:\(hex)"
        case .md5(let hex):
            return "md5:\(hex)"
        case .contentMD5:
            return "content-md5"
        }
    }

    /// 从记录文本还原。无法识别时返回 nil。
    /// - Parameter encoded: `encoded` 写出的文本。
    public static func decode(_ encoded: String) -> IntegritySpec? {
        if encoded.isEmpty {
            return nil
        }
        if encoded == "content-md5" {
            return .contentMD5
        }
        if let hex = encoded.dropPrefix("sha256:"), isHex(hex, count: 64) {
            return .sha256(hex)
        }
        if let hex = encoded.dropPrefix("md5:"), isHex(hex, count: 32) {
            return .md5(hex)
        }
        return nil
    }

    /// 校验位数后生成 SHA-256 规格。
    /// - Parameter hex: 64 位十六进制，大小写不敏感。
    /// - Throws: 不是 64 位十六进制。
    public static func sha256Hex(_ hex: String) throws -> IntegritySpec {
        guard isHex(hex, count: 64) else {
            throw DownloadFailure.invalidArgument("SHA-256 必须是 64 位十六进制")
        }
        return .sha256(hex)
    }

    /// 校验位数后生成 MD5 规格。
    /// - Parameter hex: 32 位十六进制，大小写不敏感。
    /// - Throws: 不是 32 位十六进制。
    public static func md5Hex(_ hex: String) throws -> IntegritySpec {
        guard isHex(hex, count: 32) else {
            throw DownloadFailure.invalidArgument("MD5 必须是 32 位十六进制")
        }
        return .md5(hex)
    }

    private static func isHex(_ text: String, count: Int) -> Bool {
        text.count == count && text.allSatisfy(\.isHexDigit)
    }
}

private extension String {
    func dropPrefix(_ prefix: String) -> String? {
        guard hasPrefix(prefix) else { return nil }
        return String(dropFirst(prefix.count))
    }
}

/// 只看地址和标签、不访问网络的资源适配器。本期内置列表只有文件适配器。
public struct AnyResourceAdapter: Sendable {
    /// 认领成功后写进记录的适配器标识。
    public var identifier: String
    /// 只看地址和标签，不访问网络。
    public var matches: @Sendable (_ url: String, _ tags: [String: String]) -> Bool

    public init(identifier: String, matches: @escaping @Sendable (String, [String: String]) -> Bool) {
        self.identifier = identifier
        self.matches = matches
    }

    /// 认领所有地址。以后的适配器要排在它前面。
    public static let file = AnyResourceAdapter(identifier: Defaults.fileAdapterID) { _, _ in
        true
    }
}

/// 分块策略。本期文件传输固定一条连接，不读取这里的结果。
public struct BlockStrategy: Sendable {
    /// 给定总长度和建议连接数，返回块数。
    public var count: @Sendable (_ totalBytes: Int64, _ connectionHint: Int?) -> Int

    public init(count: @escaping @Sendable (Int64, Int?) -> Int) {
        self.count = count
    }

    /// 按文件长度自适应，并假设目标支持按偏移写入。
    public static let adaptive = BlockStrategy { total, hint in
        BlockSplitter.count(totalBytes: total, connectionHint: hint, supportSeek: true)
    }
}

/// 按标签和适配器顺序决定这条任务属于谁。都认不出来时归文件适配器。
public enum ResourceClaim {
    /// `protocol` 为 `file` 或 `http` 时直接归文件适配器，否则用第一个匹配的适配器。
    /// - Parameters:
    ///   - url: 下载地址文本。
    ///   - tags: 调用方标签。
    ///   - adapters: 按顺序尝试。文件适配器应放在最后。
    /// - Returns: 适配器标识。
    public static func claim(url: String, tags: [String: String], adapters: [AnyResourceAdapter]) -> String {
        if let raw = tags["protocol"]?.lowercased(), raw == "file" || raw == "http" {
            return Defaults.fileAdapterID
        }
        for adapter in adapters where adapter.matches(url, tags) {
            return adapter.identifier
        }
        return Defaults.fileAdapterID
    }

    /// 本期只提供文件适配器。
    public static func builtinAdapters() -> [AnyResourceAdapter] {
        [.file]
    }
}
