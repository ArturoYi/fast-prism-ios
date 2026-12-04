import CryptoKit
import Foundation
import FastDownloadCore

/// 完成前核对文件摘要。不一致时下载失败，不把临时文件换成目标。
public protocol IntegrityChecking: Sendable {
    /// 文件是否符合规格。`contentMD5` 只在规格为响应头校验时使用。
    /// - Parameters:
    ///   - file: 待核对的临时文件或目标文件。
    ///   - spec: 请求里的校验规格。
    ///   - contentMD5: 完成前看到的 `Content-MD5`。
    /// - Returns: 摘要一致时为真。读不到预期值时为假。
    func matches(file: URL, spec: IntegritySpec, contentMD5: String?) -> Bool
}

/// 用 SHA-256、MD5 或 `Content-MD5` 核对整个文件。
public struct DefaultIntegrity: IntegrityChecking {
    public init() {}

    public func matches(file: URL, spec: IntegritySpec, contentMD5: String?) -> Bool {
        switch spec {
        case .sha256(let hex):
            return (try? Self.hex(file, sha256: true))?.caseInsensitiveCompare(hex) == .orderedSame
        case .md5(let hex):
            return (try? Self.hex(file, sha256: false))?.caseInsensitiveCompare(hex) == .orderedSame
        case .contentMD5:
            guard let expected = Self.decodeContentMD5(contentMD5), let actual = try? Self.bytes(file, sha256: false) else {
                return false
            }
            return expected == actual
        }
    }

    private static func hex(_ url: URL, sha256: Bool) throws -> String {
        try bytes(url, sha256: sha256).map { String(format: "%02x", $0) }.joined()
    }

    private static func bytes(_ url: URL, sha256: Bool) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if sha256 {
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            return Data(hasher.finalize())
        }
        var hasher = Insecure.MD5()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize())
    }

    /// `Content-MD5` 按 RFC 1864 是 Base64，也接受 32 位十六进制。
    private static func decodeContentMD5(_ header: String?) -> Data? {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty else {
            return nil
        }
        if header.count == 32, header.allSatisfy(\.isHexDigit) {
            var data = Data()
            var index = header.startIndex
            while index < header.endIndex {
                let next = header.index(index, offsetBy: 2)
                guard let byte = UInt8(header[index..<next], radix: 16) else { return nil }
                data.append(byte)
                index = next
            }
            return data
        }
        return Data(base64Encoded: header)
    }
}

/// 某一时刻的网络事实。`expensive` 和 `constrained` 都视为计费或受限。
public struct NetworkSnapshot: Sendable, Equatable {
    /// 是否至少有一条可用路径。
    public var available: Bool
    /// 是否走蜂窝网络。
    public var cellular: Bool
    /// 系统是否把这条路径标为计费。
    public var expensive: Bool
    /// 系统是否把这条路径标为受限，例如低数据模式。
    public var constrained: Bool

    public init(available: Bool, cellular: Bool, expensive: Bool, constrained: Bool) {
        self.available = available
        self.cellular = cellular
        self.expensive = expensive
        self.constrained = constrained
    }

    /// 不计费的可用网络。
    public static let wifi = NetworkSnapshot(available: true, cellular: false, expensive: false, constrained: false)
    /// 计费的蜂窝网络。
    public static let cellular = NetworkSnapshot(available: true, cellular: true, expensive: true, constrained: false)
    /// 没有可用路径。
    public static let offline = NetworkSnapshot(available: false, cellular: false, expensive: false, constrained: false)
}

/// 任务要求和全局要求同时满足才允许开始。
public enum NetworkPolicy {
    /// 当前网络是否满足这一条要求。
    /// - Parameters:
    ///   - snapshot: 当前路径。
    ///   - requirement: 任务或全局的网络范围。
    public static func allows(_ snapshot: NetworkSnapshot, requirement: NetworkType) -> Bool {
        guard snapshot.available else { return false }
        switch requirement {
        case .all:
            return true
        case .unmetered, .wifiOnly:
            return !snapshot.cellular && !snapshot.expensive && !snapshot.constrained
        }
    }

    /// 任务要求和全局要求都要通过。全局为 nil 时只看任务。
    /// - Parameters:
    ///   - snapshot: 当前路径。
    ///   - task: 这条任务自己的要求。
    ///   - global: 下载器额外要求。
    public static func allows(_ snapshot: NetworkSnapshot, task: NetworkType, global: NetworkType?) -> Bool {
        guard allows(snapshot, requirement: task) else { return false }
        if let global, !allows(snapshot, requirement: global) {
            return false
        }
        return true
    }
}

/// 可替换的网络来源。测试可以给固定快照。
public protocol NetworkControlling: Sendable {
    /// 开始观察。返回前至少拿到一次路径，或等到实现自己的超时。
    func prepare() async
    /// 最近一次快照。
    func current() -> NetworkSnapshot
    /// 路径变化时调用。已经准备好时会立刻回放当前快照。
    /// - Parameter handler: 网络变化回调。
    func observe(_ handler: @escaping @Sendable (NetworkSnapshot) -> Void)
    /// 停止观察。
    func stop()
}

/// 可替换的时钟，单位毫秒。测试用它固定重试和进度。
public protocol DownloadClock: Sendable {
    /// 当前时间，毫秒。
    func nowMillis() -> Int64
}

/// 墙钟毫秒。
public struct SystemDownloadClock: DownloadClock {
    public init() {}

    public func nowMillis() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
    }
}

/// 监视器累计的计数。速度不在这里。
public struct MonitorSnapshot: Sendable, Equatable {
    /// 记录成功落盘的次数。
    public var repositoryWrites: Int
    /// 按错误码累计的自动重试次数。
    public var retryCounts: [ErrorCode: Int]
    /// 按错误码累计的最终失败次数。
    public var errorCounts: [ErrorCode: Int]
    /// 记录写盘失败的次数。
    public var persistenceFailures: Int

    public init(
        repositoryWrites: Int = 0,
        retryCounts: [ErrorCode: Int] = [:],
        errorCounts: [ErrorCode: Int] = [:],
        persistenceFailures: Int = 0
    ) {
        self.repositoryWrites = repositoryWrites
        self.retryCounts = retryCounts
        self.errorCounts = errorCounts
        self.persistenceFailures = persistenceFailures
    }
}

/// 状态变化、重试、失败和落盘结果。调度不依赖具体实现。
public protocol DownloadMonitoring: Sendable {
    /// 记录一次状态变化。
    func stateChanged(id: String, status: Status)
    /// 记录一次自动重试。
    /// - Parameters:
    ///   - id: 任务标识。
    ///   - attempts: 这次之后的累计次数。
    ///   - delayMillis: 重试前等待的毫秒数。
    ///   - code: 触发重试的错误码。
    func retried(id: String, attempts: Int, delayMillis: Int64, code: ErrorCode)
    /// 记录一次不再重试的失败。
    func failed(id: String, code: ErrorCode)
    /// 记录一次 plist 写盘失败。
    /// - Parameter message: 不含地址和请求头的说明。
    func persistenceFailed(_ message: String)
    /// 调试打开时记录一条诊断。关闭时实现应直接返回。
    func debug(_ message: String)
    /// 记录一次成功落盘。
    func wroteRepository()
    /// 复制当前累计计数。
    func snapshot() -> MonitorSnapshot
    /// 打开或关闭调试输出。
    func setDebug(_ enabled: Bool)
}
