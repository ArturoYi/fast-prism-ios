import CoreFoundation
import Foundation

/// 可以原样放进二进制 plist 的值。适配器私有字典用它表达，引擎不解释内容。
public enum PlistValue: Sendable, Equatable, Hashable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case data(Data)
    case array([PlistValue])
    case dictionary([String: PlistValue])

    /// 从 plist 对象还原。日期写成自 1970 起的秒数，无法表达的值丢掉。
    /// - Parameter object: `PropertyListSerialization` 读出的值。
    /// - Returns: 能表达时返回对应枚举，否则返回 nil。
    public static func decode(_ object: Any) -> PlistValue? {
        switch object {
        case let value as String:
            return .string(value)
        case let value as NSNumber:
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                return .bool(value.boolValue)
            }
            if CFNumberIsFloatType(value) {
                return .double(value.doubleValue)
            }
            return .int(value.int64Value)
        case let value as Data:
            return .data(value)
        case let value as Date:
            return .double(value.timeIntervalSince1970)
        case let value as [Any]:
            return .array(value.compactMap(decode))
        case let value as [String: Any]:
            var entries: [String: PlistValue] = [:]
            for (key, item) in value {
                if let decoded = decode(item) {
                    entries[key] = decoded
                }
            }
            return .dictionary(entries)
        default:
            return nil
        }
    }
}

/// 一条任务在某一时刻的快照。速度和剩余时间只在内存里，不写记录。
public struct DownloadRecord: Sendable, Equatable, Identifiable {
    /// 稳定任务标识。
    public var id: String
    /// 创建时的请求。恢复时仍用这里的地址和路径。
    public var request: DownloadRequest
    /// 入队时确定。以后的恢复只读这个字段，不按新规则重算。
    public var adapterID: String
    /// 当前生命周期状态。
    public var status: Status
    /// 创建时间，毫秒。
    public var createdAt: Int64
    /// 最近一次状态或字段变化的时间，毫秒。进度回调不更新它。
    public var updatedAt: Int64
    /// 未知时为 -1。
    public var totalBytes: Int64
    /// 界面上的已下载字节。未知进度用 0，不用它截断临时文件。
    public var downloadedBytes: Int64
    /// 上次状态变化时记下的字节。进度回调不更新它。
    public var committedBytes: Int64
    /// 最近一次失败。成功或重新下载后清空。
    public var error: DownloadError?
    /// 已经自动重试的次数，不含第一次尝试。
    public var retryAttempts: Int
    /// 当前速度，字节每秒。只在内存里。
    public var speedBps: Int64
    /// 未知时为 -1。速度为 0 时也是 -1。
    public var etaMillis: Int64
    /// resume data 相对根目录的位置。plist 里只记位置。
    public var resumeLocation: String?
    /// 完成前看到的 `Content-MD5`。启动时用它复核。
    public var contentMD5: String?
    /// 适配器私有字典。核心引擎不解释。
    public var adapterState: [String: PlistValue]

    public init(
        id: String,
        request: DownloadRequest,
        adapterID: String = Defaults.fileAdapterID,
        status: Status,
        createdAt: Int64,
        updatedAt: Int64,
        totalBytes: Int64 = -1,
        downloadedBytes: Int64 = 0,
        committedBytes: Int64 = 0,
        error: DownloadError? = nil,
        retryAttempts: Int = 0,
        speedBps: Int64 = 0,
        etaMillis: Int64 = -1,
        resumeLocation: String? = nil,
        contentMD5: String? = nil,
        adapterState: [String: PlistValue] = [:]
    ) throws {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DownloadFailure.invalidArgument("标识不能为空")
        }
        guard createdAt >= 0 else {
            throw DownloadFailure.invalidArgument("创建时间不能为负")
        }
        guard updatedAt >= createdAt else {
            throw DownloadFailure.invalidArgument("更新时间不能早于创建时间")
        }
        guard totalBytes >= -1, downloadedBytes >= 0, committedBytes >= 0, retryAttempts >= 0, speedBps >= 0, etaMillis >= -1 else {
            throw DownloadFailure.invalidArgument("计数字段不合法")
        }
        let adapter = adapterID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !adapter.isEmpty else {
            throw DownloadFailure.invalidArgument("adapterID 不能为空")
        }
        self.id = id
        self.request = request
        self.adapterID = adapter
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.totalBytes = totalBytes
        self.downloadedBytes = downloadedBytes
        self.committedBytes = committedBytes
        self.error = error
        self.retryAttempts = retryAttempts
        self.speedBps = speedBps
        self.etaMillis = etaMillis
        self.resumeLocation = resumeLocation
        self.contentMD5 = contentMD5
        self.adapterState = adapterState
    }

    /// 是否处于排队、下载中或等待网络。
    public var isActive: Bool {
        status.isActive
    }
}
