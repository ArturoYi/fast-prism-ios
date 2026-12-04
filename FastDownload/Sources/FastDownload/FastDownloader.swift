import Foundation
import FastDownloadCore
import FastDownloadEngine

@_exported import FastDownloadCore

/// 启动配置。未传入的传输在 iOS 上使用后台会话，未传入的适配器只有文件适配器。
public struct DownloaderConfig: Sendable {
    /// 实例命名空间。同一个名字再次 `initialize` 会关掉上一份。
    public var namespace: String
    /// 下载根目录。目标相对路径必须解析到这个目录之内。
    public var root: URL
    /// 同时处于下载中的任务上限，至少为 1。
    public var concurrentLimit: Int
    /// 创建后是否立刻调度。为 `false` 时先冻结，调用 `unfreeze` 后再开始。
    public var autoStart: Bool
    /// 全局网络要求。`nil` 表示不额外限制，仍遵守每条任务自己的要求。
    public var networkType: NetworkType?
    /// 全局速度上限，单位字节每秒。`nil` 表示不限。后台传输本期不读取它。
    public var speedLimitBytes: Int64?
    /// 是否输出调试日志。
    public var loggingEnabled: Bool
    /// 资源适配器。`nil` 时只用内置文件适配器。
    public var resourceAdapters: [AnyResourceAdapter]?
    /// 字节传输。`nil` 时 iOS 使用后台会话，其他平台使用普通会话。
    public var transport: (any DownloadTransport)?
    /// 网络状态来源。`nil` 时使用系统路径监视。
    public var network: (any NetworkControlling)?
    /// 完成前的摘要校验。`nil` 时使用默认实现。
    public var integrity: (any IntegrityChecking)?
    /// 状态、重试和落盘计数。`nil` 时写入统一日志。
    public var monitor: (any DownloadMonitoring)?
    /// 分块数量策略。本期文件传输固定一条连接，不读取这里的结果。
    public var blockStrategy: BlockStrategy

    public init(
        namespace: String = Defaults.group,
        root: URL,
        concurrentLimit: Int = Defaults.concurrentLimit,
        autoStart: Bool = true,
        networkType: NetworkType? = nil,
        speedLimitBytes: Int64? = nil,
        loggingEnabled: Bool = false,
        resourceAdapters: [AnyResourceAdapter]? = nil,
        transport: (any DownloadTransport)? = nil,
        network: (any NetworkControlling)? = nil,
        integrity: (any IntegrityChecking)? = nil,
        monitor: (any DownloadMonitoring)? = nil,
        blockStrategy: BlockStrategy = .adaptive
    ) {
        self.namespace = namespace
        self.root = root
        self.concurrentLimit = concurrentLimit
        self.autoStart = autoStart
        self.networkType = networkType
        self.speedLimitBytes = speedLimitBytes
        self.loggingEnabled = loggingEnabled
        self.resourceAdapters = resourceAdapters
        self.transport = transport
        self.network = network
        self.integrity = integrity
        self.monitor = monitor
        self.blockStrategy = blockStrategy
    }
}

/// 下载器门面。一个命名空间对应一个实例，回调在主线程。
public final class FastDownloader: @unchecked Sendable {
    /// 任务入队、暂停、恢复和删除。
    public let tasks: Tasks
    /// 按分组读取和批量操作。
    public let groups: Groups
    /// 快照、速度和剩余时间。
    public let query: Query
    /// 这一份下载器的命名空间。
    public let namespace: String

    private let engine: DownloadEngine
    private let lock = NSLock()
    private var listeners: [UUID: any DownloadListener] = [:]
    private var listenerIDs: [ObjectIdentifier: UUID] = [:]
    private var snapshots: [UUID: @Sendable ([DownloadRecord]) -> Void] = [:]
    private var closed = false
    private var loggingEnabled: Bool
    private var speedLimit: Int64?
    private var concurrentLimit: Int
    private var networkType: NetworkType?

    private init(namespace: String, engine: DownloadEngine, config: DownloaderConfig) {
        self.namespace = namespace
        self.engine = engine
        self.loggingEnabled = config.loggingEnabled
        self.speedLimit = config.speedLimitBytes
        self.concurrentLimit = config.concurrentLimit
        self.networkType = config.networkType
        self.tasks = Tasks(engine: engine)
        self.groups = Groups(engine: engine)
        self.query = Query(engine: engine)
    }

    /// 创建并登记。同一个名字再次调用时关掉上一份。
    /// - Parameter config: 命名空间、根目录和可选的传输。
    /// - Throws: 命名空间为空、同时下载数小于 1，或记录文件无法读取。
    public static func initialize(_ config: DownloaderConfig) async throws {
        let created = try await create(config)
        let previous = InstanceTable.shared.replace(namespace: config.namespace, with: created)
        previous?.close()
    }

    /// 按命名空间取出已登记的下载器。
    /// - Parameter namespace: 命名空间，默认 `default`。
    /// - Returns: 该命名空间上的实例。
    /// - Throws: 尚未调用 `initialize` 时抛出参数错误。
    public static func get(_ namespace: String = Defaults.group) throws -> FastDownloader {
        let instance = InstanceTable.shared.get(namespace)
        guard let instance else {
            throw DownloadFailure.invalidArgument("先调用 FastDownloader.initialize")
        }
        return instance
    }

    /// 创建一个不放进全局表的下载器。调用方挂起，不占用当前线程。
    /// - Parameter config: 命名空间、根目录和可选的传输。
    /// - Returns: 尚未登记的实例，调用方负责 `close`。
    /// - Throws: 命名空间为空、同时下载数小于 1，或记录文件无法读取。
    public static func create(_ config: DownloaderConfig) async throws -> FastDownloader {
        let namespace = config.namespace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !namespace.isEmpty else {
            throw DownloadFailure.invalidArgument("namespace 不能为空")
        }
        guard config.concurrentLimit >= 1 else {
            throw DownloadFailure.invalidArgument("同时下载数至少为 1")
        }
        return try await Task.detached {
            let bridge = NoticeBridge()
            let transport = config.transport ?? SessionDownloadTransport(namespace: namespace, root: config.root)
            let network = config.network ?? SystemNetworkGate()
            let monitor = config.monitor ?? LoggingMonitor(debug: config.loggingEnabled)
            let engine = try await DownloadEngine(
                namespace: namespace,
                root: config.root,
                concurrentLimit: config.concurrentLimit,
                autoStart: config.autoStart,
                globalNetwork: config.networkType,
                speedLimit: config.speedLimitBytes,
                adapters: config.resourceAdapters ?? ResourceClaim.builtinAdapters(),
                transport: transport,
                network: network,
                integrity: config.integrity ?? DefaultIntegrity(),
                monitor: monitor,
                blockStrategy: config.blockStrategy,
                onNotice: { notice in
                    bridge.deliver(notice)
                }
            )
            let instance = FastDownloader(namespace: namespace, engine: engine, config: config)
            bridge.handler = { [weak instance] notice in
                instance?.deliver(notice)
            }
            return instance
        }.value
    }

    /// 把系统的后台会话回调交给对应传输。
    ///
    /// 应用要在 `application(_:handleEventsForBackgroundURLSession:completionHandler:)` 里转发。库自己收不到这个回调。
    /// - Parameters:
    ///   - identifier: 后台会话标识。
    ///   - completionHandler: 会话事件处理完后由库调用。
    public static func handleEventsForBackgroundURLSession(
        identifier: String,
        completionHandler: @escaping @Sendable () -> Void
    ) {
        SessionDownloadTransport.handleEvents(identifier: identifier, completionHandler: completionHandler)
    }

    /// 登记状态回调。传入 `owner` 时，所有者释放后自动移除。
    /// - Parameters:
    ///   - listener: 在主线程收到生命周期事件。
    ///   - owner: 用来绑定监听寿命的对象，可以为空。
    /// - Returns: 用于 `removeListener(_:)` 的标识。
    @discardableResult
    public func addListener(_ listener: any DownloadListener, owner: AnyObject? = nil) -> UUID {
        let id = UUID()
        lock.lock()
        listeners[id] = listener
        listenerIDs[ObjectIdentifier(listener)] = id
        lock.unlock()
        if let owner {
            retainWatch(owner: owner, token: id, snapshot: false)
        }
        return id
    }

    /// 按标识移除状态回调。
    /// - Parameter id: `addListener` 返回的标识。
    public func removeListener(_ id: UUID) {
        lock.lock()
        if let listener = listeners.removeValue(forKey: id) {
            listenerIDs[ObjectIdentifier(listener)] = nil
        }
        lock.unlock()
    }

    /// 按对象移除状态回调。
    /// - Parameter listener: 先前登记的同一个实例。
    public func removeListener(_ listener: any DownloadListener) {
        let key = ObjectIdentifier(listener)
        lock.lock()
        if let id = listenerIDs.removeValue(forKey: key) {
            listeners[id] = nil
        }
        lock.unlock()
    }

    /// 登记快照回调。每次事件都会带上当时的全部记录。
    /// - Parameters:
    ///   - listener: 在主线程收到记录列表。
    ///   - owner: 用来绑定监听寿命的对象，可以为空。
    /// - Returns: 用于 `removeSnapshotListener` 的标识。
    @discardableResult
    public func addSnapshotListener(
        _ listener: @escaping @Sendable ([DownloadRecord]) -> Void,
        owner: AnyObject? = nil
    ) -> UUID {
        let id = UUID()
        lock.lock()
        snapshots[id] = listener
        lock.unlock()
        if let owner {
            retainWatch(owner: owner, token: id, snapshot: true)
        }
        return id
    }

    /// 按标识移除快照回调。
    /// - Parameter id: `addSnapshotListener` 返回的标识。
    public func removeSnapshotListener(_ id: UUID) {
        lock.lock()
        snapshots[id] = nil
        lock.unlock()
    }

    /// 更新全局网络要求。`nil` 取消额外限制。
    /// - Parameter type: 新的全局要求。任务自己的要求仍然生效。
    public func setGlobalNetworkType(_ type: NetworkType?) {
        networkType = type
        Task { await engine.setGlobalNetwork(type) }
    }

    /// 更新同时下载上限。小于 1 时忽略；超出的下载会退回排队。
    /// - Parameter limit: 新的上限。
    public func setConcurrentLimit(_ limit: Int) {
        guard limit >= 1 else { return }
        concurrentLimit = limit
        Task { await engine.setConcurrentLimit(limit) }
    }

    /// 更新全局速度上限，单位字节每秒。小于等于 0 时忽略，`nil` 表示不限。
    /// - Parameter bytesPerSecond: 新的上限。后台传输本期不读取它。
    public func setGlobalSpeedLimit(_ bytesPerSecond: Int64?) {
        if let bytesPerSecond, bytesPerSecond <= 0 { return }
        speedLimit = bytesPerSecond
        Task { await engine.setGlobalSpeed(bytesPerSecond) }
    }

    /// 打开或关闭调试日志。
    /// - Parameter enabled: 为 `true` 时输出调试记录。
    public func enableLogging(_ enabled: Bool) {
        loggingEnabled = enabled
        Task { await engine.setLogging(enabled) }
    }

    /// 导出当前队列、重试和错误计数。地址只保留协议和主机。
    /// - Returns: 多行文本，可直接写入日志。
    public func dumpState() async -> String {
        await engine.dumpState()
    }

    /// 关闭这一份下载器。若它仍登记在全局表里，同时从表中移除。
    public func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        listeners.removeAll()
        snapshots.removeAll()
        lock.unlock()
        InstanceTable.shared.removeIfSame(namespace: namespace, instance: self)
        Task { await engine.close() }
    }

    fileprivate func deliver(_ notice: DownloadNotice) {
        lock.lock()
        let current = Array(listeners.values)
        let shots = Array(snapshots.values)
        lock.unlock()
        DispatchQueue.main.async {
            for listener in current {
                switch notice.event {
                case .added:
                    listener.onAdded(notice.record)
                case .queued(let waiting):
                    listener.onQueued(notice.record, waitingOnNetwork: waiting)
                case .waitingNetwork:
                    listener.onWaitingNetwork(notice.record)
                case .started:
                    listener.onStarted(notice.record, blocks: [])
                case .connected(let fingerprint):
                    listener.onConnected(notice.record, blockIndex: 0, fingerprint: fingerprint)
                case .resumeFailed(let cause):
                    listener.onResumeFailed(notice.record, cause: cause)
                case .progress(let progress):
                    listener.onProgress(notice.record, progress: progress)
                case .paused:
                    listener.onPaused(notice.record)
                case .resumed:
                    listener.onResumed(notice.record)
                case .completed:
                    listener.onCompleted(notice.record)
                case .failed(let error):
                    listener.onError(notice.record, error: error)
                case .cancelled:
                    listener.onCancelled(notice.record)
                case .removed:
                    listener.onRemoved(notice.record)
                case .deleted:
                    listener.onDeleted(notice.record)
                }
            }
            for shot in shots {
                shot(notice.snapshot)
            }
        }
    }

    private func retainWatch(owner: AnyObject, token: UUID, snapshot: Bool) {
        let bag = watchBag(for: owner)
        bag.tokens.append { [weak self] in
            if snapshot {
                self?.removeSnapshotListener(token)
            } else {
                self?.removeListener(token)
            }
        }
    }

    private func watchBag(for owner: AnyObject) -> WatchBag {
        if let bag = objc_getAssociatedObject(owner, &watchKey) as? WatchBag {
            return bag
        }
        let bag = WatchBag()
        objc_setAssociatedObject(owner, &watchKey, bag, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return bag
    }

}

/// 按命名空间保存门面实例。后创建的替换先创建的。
private final class InstanceTable: @unchecked Sendable {
    static let shared = InstanceTable()
    private let lock = NSLock()
    private var instances: [String: FastDownloader] = [:]

    func replace(namespace: String, with created: FastDownloader) -> FastDownloader? {
        lock.lock()
        let previous = instances[namespace]
        instances[namespace] = created
        lock.unlock()
        return previous
    }

    func get(_ namespace: String) -> FastDownloader? {
        lock.lock()
        defer { lock.unlock() }
        return instances[namespace]
    }

    func removeIfSame(namespace: String, instance: FastDownloader) {
        lock.lock()
        if instances[namespace] === instance {
            instances[namespace] = nil
        }
        lock.unlock()
    }
}

private nonisolated(unsafe) var watchKey: UInt8 = 0

/// 所有者释放时摘掉它登记的监听。
private final class WatchBag: NSObject {
    var tokens: [() -> Void] = []
    deinit {
        tokens.forEach { $0() }
    }
}

/// 引擎回调和门面之间的桥。门面用弱引用接住，避免初始化期间循环引用。
private final class NoticeBridge: @unchecked Sendable {
    var handler: (@Sendable (DownloadNotice) -> Void)?
    private let lock = NSLock()

    func deliver(_ notice: DownloadNotice) {
        lock.lock()
        let handler = handler
        lock.unlock()
        handler?(notice)
    }
}

/// 任务的入队和生命周期。除入队以外，这些方法把命令放进队列后返回。
public final class Tasks: @unchecked Sendable {
    private let engine: DownloadEngine

    init(engine: DownloadEngine) {
        self.engine = engine
    }

    /// 入队一条任务，并返回稳定标识。
    /// - Parameter request: 地址、目标和策略。
    /// - Returns: 由地址、相对路径和命名空间生成的任务标识。
    /// - Throws: 参数不合法，或这次入队无法被接受。
    @discardableResult
    public func enqueue(_ request: DownloadRequest) async throws -> String {
        try await engine.enqueue(request)
    }

    /// 按顺序入队多条任务，全部接受后再调度一次。
    /// - Parameter requests: 要入队的请求，顺序保留。
    /// - Returns: 与请求顺序对应的任务标识。
    /// - Throws: 其中一条不合法时抛出。此前已接受的任务保留。
    public func enqueueAll(_ requests: [DownloadRequest]) async throws -> [String] {
        try await engine.enqueueAll(requests)
    }

    /// 把已登记、尚未排队的任务放进队列。其他状态忽略。
    /// - Parameter id: 任务标识。
    public func start(id: String) {
        Task { await engine.start(id: id) }
    }

    /// 暂停一条任务并保留断点。命令入队后返回。
    /// - Parameter id: 任务标识。
    public func pause(id: String) {
        Task { await engine.pause(id: id) }
    }

    /// 把已暂停、已登记或等待网络的任务重新排队。
    /// - Parameter id: 任务标识。
    public func resume(id: String) {
        Task { await engine.resume(id: id) }
    }

    /// 清除错误和自动重试次数后，把失败或已取消的任务重新排队。
    /// - Parameter id: 任务标识。
    public func retry(id: String) {
        Task { await engine.retry(id: id) }
    }

    /// 把自动重试计数清零，不改变当前状态。
    /// - Parameter id: 任务标识。
    public func resetAutoRetryAttempts(id: String) {
        Task { await engine.resetAutoRetryAttempts(id: id) }
    }

    /// 取消任务。断点和目标文件保留。
    /// - Parameter id: 任务标识。
    public func cancel(id: String) {
        Task { await engine.cancel(id: id) }
    }

    /// 移出队列。目标文件保留。
    /// - Parameter id: 任务标识。
    public func remove(id: String) {
        Task { await engine.remove(id: id) }
    }

    /// 删除记录、断点和目标文件。
    /// - Parameter id: 任务标识。
    public func delete(id: String) {
        Task { await engine.delete(id: id) }
    }

    /// 暂停全部尚未结束的任务。
    public func pauseAll() {
        Task { await engine.pauseAll() }
    }

    /// 恢复全部已暂停和已登记的任务。
    public func resumeAll() {
        Task { await engine.resumeAll() }
    }

    /// 取消全部尚未结束的任务。
    public func cancelAll() {
        Task { await engine.cancelAll() }
    }

    /// 停止调度新任务。已经在下载的继续。
    public func freeze() {
        Task { await engine.freeze() }
    }

    /// 恢复调度。
    public func unfreeze() {
        Task { await engine.unfreeze() }
    }
}

/// 按分组读取和操作。删除会删掉这一组的目标文件。
public final class Groups: @unchecked Sendable {
    private let engine: DownloadEngine

    init(engine: DownloadEngine) {
        self.engine = engine
    }

    /// 读取这一组的任务快照。
    /// - Parameter groupID: 分组标识。
    /// - Returns: 按优先级、创建时间和标识排序的记录。
    public func get(_ groupID: String) async -> [DownloadRecord] {
        await engine.records(groupID: groupID)
    }

    /// 暂停这一组里尚未结束的任务。
    /// - Parameter groupID: 分组标识。
    public func pause(_ groupID: String) {
        Task { await engine.pauseGroup(groupID) }
    }

    /// 恢复这一组里已暂停和已登记的任务。
    /// - Parameter groupID: 分组标识。
    public func resume(_ groupID: String) {
        Task { await engine.resumeGroup(groupID) }
    }

    /// 取消这一组里尚未结束的任务。
    /// - Parameter groupID: 分组标识。
    public func cancel(_ groupID: String) {
        Task { await engine.cancelGroup(groupID) }
    }

    /// 删除这一组的记录、断点和目标文件。
    /// - Parameter groupID: 分组标识。
    public func delete(_ groupID: String) {
        Task { await engine.deleteGroup(groupID) }
    }
}

/// 查询任务。读取不占用调用方线程。
public final class Query: @unchecked Sendable {
    private let engine: DownloadEngine

    init(engine: DownloadEngine) {
        self.engine = engine
    }

    /// 按标识读取一条快照。不存在时返回 `nil`。
    /// - Parameter id: 任务标识。
    public func get(id: String) async -> DownloadRecord? {
        await engine.record(id: id)
    }

    /// 按状态筛选。空集合返回全部，按优先级、创建时间和标识排序。
    /// - Parameter statuses: 要保留的状态。空集合表示不筛选。
    public func query(_ statuses: Set<Status> = []) async -> [DownloadRecord] {
        await engine.records(statuses: statuses)
    }

    /// 按若干状态筛选，等价于把它们放进 `query`。
    /// - Parameter statuses: 要保留的状态。
    public func getByStatus(_ statuses: Status...) async -> [DownloadRecord] {
        await query(Set(statuses))
    }

    /// 按标签键值筛选。
    /// - Parameters:
    ///   - key: 标签名。
    ///   - value: 要匹配的标签值。
    public func getByTag(_ key: String, value: String) async -> [DownloadRecord] {
        await engine.records(statuses: []).filter { $0.request.tags[key] == value }
    }

    /// 探测资源长度。未知或失败时返回 -1。
    /// - Parameter request: 用来取地址和请求头，不入队。
    public func contentLength(_ request: DownloadRequest) async -> Int64 {
        await engine.contentLength(url: request.url, headers: request.headers)
    }

    /// 是否还有排队、下载中或等待网络的任务。
    public func hasActiveDownloads() async -> Bool {
        await engine.hasActiveDownloads()
    }

    /// 正在下载的任务速度之和，单位字节每秒。
    public func speed() async -> Int64 {
        await engine.fleetSpeed()
    }

    /// 正在下载的任务合计剩余毫秒。速度为 0 或总长度未知时返回 -1。
    public func remainingMillis() async -> Int64 {
        await engine.fleetRemainingMillis()
    }

    /// 挂起到没有排队、下载中或等待网络的任务。不阻塞线程。
    public func awaitFinish() async {
        await engine.awaitIdle()
    }
}

/// 主线程回调。未实现的方法什么也不做。
public protocol DownloadListener: AnyObject {
    /// 任务已登记，尚未要求下载。
    func onAdded(_ record: DownloadRecord)
    /// 进入排队。`waitingOnNetwork` 为真时这次排队还在等网络。
    func onQueued(_ record: DownloadRecord, waitingOnNetwork: Bool)
    /// 网络不满足，网络变化后再排队。
    func onWaitingNetwork(_ record: DownloadRecord)
    /// 开始写入。`blocks` 本期文件传输为空。
    func onStarted(_ record: DownloadRecord, blocks: [DownloadBlock])
    /// 已经拿到响应指纹。
    func onConnected(_ record: DownloadRecord, blockIndex: Int, fingerprint: ContentFingerprint)
    /// 续传没有从约定位置继续。传输可能改为从头下载。
    func onResumeFailed(_ record: DownloadRecord, cause: ResumeFailedCause)
    /// 节流后的进度。总字节和剩余时间未知时为 -1。
    func onProgress(_ record: DownloadRecord, progress: DownloadProgress)
    /// 单个分块的进度。单连接本期可以不发。
    func onBlockProgress(_ record: DownloadRecord, block: BlockProgress)
    /// 调用方暂停，断点保留。
    func onPaused(_ record: DownloadRecord)
    /// 从暂停回到排队。
    func onResumed(_ record: DownloadRecord)
    /// 字节已写到目标路径。
    func onCompleted(_ record: DownloadRecord)
    /// 失败，断点保留，可以再排队。
    func onError(_ record: DownloadRecord, error: DownloadError)
    /// 调用方取消，断点和目标文件保留。
    func onCancelled(_ record: DownloadRecord)
    /// 移出队列，目标文件保留。
    func onRemoved(_ record: DownloadRecord)
    /// 记录、断点和目标文件都已删除。
    func onDeleted(_ record: DownloadRecord)
}

extension DownloadListener {
    public func onAdded(_ record: DownloadRecord) {}
    public func onQueued(_ record: DownloadRecord, waitingOnNetwork: Bool) {}
    public func onWaitingNetwork(_ record: DownloadRecord) {}
    public func onStarted(_ record: DownloadRecord, blocks: [DownloadBlock]) {}
    public func onConnected(_ record: DownloadRecord, blockIndex: Int, fingerprint: ContentFingerprint) {}
    public func onResumeFailed(_ record: DownloadRecord, cause: ResumeFailedCause) {}
    public func onProgress(_ record: DownloadRecord, progress: DownloadProgress) {}
    public func onBlockProgress(_ record: DownloadRecord, block: BlockProgress) {}
    public func onPaused(_ record: DownloadRecord) {}
    public func onResumed(_ record: DownloadRecord) {}
    public func onCompleted(_ record: DownloadRecord) {}
    public func onError(_ record: DownloadRecord, error: DownloadError) {}
    public func onCancelled(_ record: DownloadRecord) {}
    public func onRemoved(_ record: DownloadRecord) {}
    public func onDeleted(_ record: DownloadRecord) {}
}

