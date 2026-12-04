import Foundation
import FastDownloadCore

/// 调度发给门面的一次变化。进度和终态都从这里走。
public enum DownloadEvent: Sendable {
    /// 已登记。
    case added
    /// 进入排队。为真时这次排队还在等网络。
    case queued(waitingOnNetwork: Bool)
    /// 网络不满足。
    case waitingNetwork
    /// 开始写入。
    case started
    /// 已拿到响应指纹。
    case connected(ContentFingerprint)
    /// 续传没有从约定位置继续。
    case resumeFailed(ResumeFailedCause)
    /// 节流后的进度。
    case progress(DownloadProgress)
    /// 已暂停。
    case paused
    /// 从暂停重新排队。
    case resumed
    /// 已完成。
    case completed
    /// 已失败。
    case failed(DownloadError)
    /// 已取消。
    case cancelled
    /// 已移出队列。
    case removed
    /// 记录和文件已删除。
    case deleted
}

/// 一次通知。`snapshot` 是发出当时的全部记录。
public struct DownloadNotice: Sendable {
    /// 发生变化的那一条。
    public var record: DownloadRecord
    /// 这次变化。
    public var event: DownloadEvent
    /// 发出当时按优先级和创建时间排好的全部记录。
    public var snapshot: [DownloadRecord]

    public init(record: DownloadRecord, event: DownloadEvent, snapshot: [DownloadRecord]) {
        self.record = record
        self.event = event
        self.snapshot = snapshot
    }
}

/// 调度、并发、plist 和传输回调。不直接使用 `URLSession`。
public actor DownloadEngine {
    private let namespace: String
    private let root: URL
    private let catalog: PlistCatalog
    private let transport: any DownloadTransport
    private let network: any NetworkControlling
    private let integrity: any IntegrityChecking
    private let monitor: any DownloadMonitoring
    private let notify: @Sendable (DownloadNotice) -> Void
    private let adapters: [AnyResourceAdapter]
    private let clock: any DownloadClock
    private let blockStrategy: BlockStrategy
    private var records: [String: DownloadRecord] = [:]
    private var limit: Int
    private var globalNetwork: NetworkType?
    private var speedLimit: Int64?
    private var frozen: Bool
    private var closed = false
    private var dirty = false
    private var active: Set<String> = []
    private var startedOrder: [String] = []
    private var generations: [String: Int64] = [:]
    private var nextGeneration: Int64 = 1
    private var waiters: [String: CheckedContinuation<Terminal?, Never>] = [:]
    private var settling: Set<String> = []
    private var retryNotBefore: [String: Int64] = [:]
    private var throttles: [String: ProgressThrottle] = [:]
    private var speedMarks: [String: (time: Int64, bytes: Int64)] = [:]
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastAvailable: Bool

    /// 读取已有记录，对照磁盘和仍在跑的会话，然后按 `autoStart` 决定是否调度。
    /// - Parameters:
    ///   - namespace: 不能为空，也不能是 `.`、`..` 或带路径分隔符。
    ///   - root: 下载根目录，不存在时会创建。
    ///   - concurrentLimit: 同时下载上限，至少为 1。
    ///   - autoStart: 为 `false` 时创建后处于冻结。
    ///   - globalNetwork: 额外的网络要求。`nil` 表示不额外限制。
    ///   - speedLimit: 全局速度上限。后台传输本期不读取。
    ///   - adapters: 资源认领顺序。
    ///   - transport: 字节传输。引擎不创建 `URLSession`。
    ///   - network: 网络快照来源。
    ///   - integrity: 完成前的摘要校验。
    ///   - monitor: 状态和错误计数。
    ///   - clock: 重试和进度使用的毫秒时钟。
    ///   - blockStrategy: 分块数量。本期文件传输不读取结果。
    ///   - onNotice: 每次状态或进度变化时调用，带上当时的全量快照。
    /// - Throws: 命名空间不合法、并发上限小于 1，或记录文件损坏。
    public init(
        namespace: String,
        root: URL,
        concurrentLimit: Int = Defaults.concurrentLimit,
        autoStart: Bool = true,
        globalNetwork: NetworkType? = nil,
        speedLimit: Int64? = nil,
        adapters: [AnyResourceAdapter] = ResourceClaim.builtinAdapters(),
        transport: any DownloadTransport,
        network: any NetworkControlling,
        integrity: any IntegrityChecking = DefaultIntegrity(),
        monitor: any DownloadMonitoring,
        clock: any DownloadClock = SystemDownloadClock(),
        blockStrategy: BlockStrategy = .adaptive,
        onNotice: @escaping @Sendable (DownloadNotice) -> Void = { _ in }
    ) async throws {
        let name = namespace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != ".", name != ".." else {
            throw DownloadFailure.invalidArgument("namespace 不合法")
        }
        guard concurrentLimit >= 1 else {
            throw DownloadFailure.invalidArgument("同时下载数至少为 1")
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.namespace = name
        self.root = root
        self.catalog = try PlistCatalog(fileURL: StorageLayout.plist(root: root, namespace: name))
        self.transport = transport
        self.network = network
        self.integrity = integrity
        self.monitor = monitor
        self.notify = onNotice
        self.adapters = adapters
        self.clock = clock
        self.blockStrategy = blockStrategy
        self.limit = concurrentLimit
        self.globalNetwork = globalNetwork
        self.speedLimit = speedLimit
        self.frozen = !autoStart
        self.lastAvailable = true
        for record in catalog.decodeAll() {
            records[record.id] = record
        }
        await network.prepare()
        lastAvailable = network.current().available
        let running = await transport.prepare()
        reconcile(running: running)
        bind()
        save()
        if !frozen {
            pump()
        }
    }

    /// 接受一条请求并立刻调度。
    /// - Parameter request: 地址、目标和入队策略。
    /// - Returns: 任务标识。
    /// - Throws: 参数不合法，或替换旧任务失败。
    public func enqueue(_ request: DownloadRequest) async throws -> String {
        let id = try await accept(request)
        pump()
        return id
    }

    /// 按顺序接受多条请求，全部接受后再调度一次。
    /// - Parameter requests: 要入队的请求。
    /// - Returns: 与请求顺序对应的任务标识。
    /// - Throws: 其中一条无法接受时抛出。此前已接受的任务保留。
    public func enqueueAll(_ requests: [DownloadRequest]) async throws -> [String] {
        var ids: [String] = []
        for request in requests {
            ids.append(try await accept(request))
        }
        pump()
        return ids
    }

    /// 仅当状态是已登记时改为排队。
    /// - Parameter id: 任务标识。
    public func start(id: String) {
        guard records[id]?.status == .added else { return }
        try? change(id, to: .queued)
        save()
        pump()
    }

    /// 暂停并等待传输停下来。断点保留。
    /// - Parameter id: 任务标识。
    public func pause(id: String) async {
        await userStop(id: id, to: .paused)
    }

    /// 把已暂停、已登记或等待网络的任务重新排队。
    /// - Parameter id: 任务标识。
    public func resume(id: String) {
        guard let status = records[id]?.status else { return }
        guard status == .paused || status == .added || status == .waitingNetwork else { return }
        retryNotBefore[id] = nil
        try? change(id, to: .queued)
        save()
        pump()
    }

    /// 清除错误和自动重试次数后，把失败或已取消的任务重新排队。
    /// - Parameter id: 任务标识。
    public func retry(id: String) {
        guard let status = records[id]?.status, status == .failed || status == .cancelled else { return }
        retryNotBefore[id] = nil
        if var record = records[id] {
            record.retryAttempts = 0
            record.error = nil
            records[id] = record
            dirty = true
        }
        try? change(id, to: .queued)
        save()
        pump()
    }

    /// 把自动重试计数清零，不改变当前状态。
    /// - Parameter id: 任务标识。
    public func resetAutoRetryAttempts(id: String) {
        guard var record = records[id], record.retryAttempts != 0 else { return }
        record.retryAttempts = 0
        record.updatedAt = max(record.updatedAt, clock.nowMillis())
        records[id] = record
        retryNotBefore[id] = nil
        dirty = true
        save()
    }

    /// 取消并等待正在进行的传输停下来。断点和目标文件保留。
    /// - Parameter id: 任务标识。
    public func cancel(id: String) async {
        await userStop(id: id, to: .cancelled)
    }

    /// 移出队列。目标文件保留。
    /// - Parameter id: 任务标识。
    public func remove(id: String) async {
        await userStop(id: id, to: .removed)
    }

    /// 删除记录、断点和目标文件。
    /// - Parameter id: 任务标识。
    public func delete(id: String) async {
        await userStop(id: id, to: .deleted)
    }

    /// 暂停全部尚未结束的任务，并等待正在下载的传输停下来。
    public func pauseAll() async {
        for id in matching(statuses: [.added, .queued, .waitingNetwork, .downloading, .paused], group: nil) {
            await userStop(id: id, to: .paused)
        }
    }

    /// 恢复全部已暂停和已登记的任务。
    public func resumeAll() {
        for id in matching(statuses: [.paused, .added], group: nil) {
            resume(id: id)
        }
    }

    /// 取消全部尚未结束的任务。
    public func cancelAll() async {
        for id in matching(statuses: [.added, .queued, .waitingNetwork, .downloading, .paused], group: nil) {
            await userStop(id: id, to: .cancelled)
        }
    }

    /// 停止接受新的下载，不打断已经在写的任务。
    public func freeze() {
        frozen = true
    }

    /// 恢复调度。
    public func unfreeze() {
        frozen = false
        pump()
    }

    /// 暂停这一组里尚未结束的任务。
    /// - Parameter groupID: 分组标识。
    public func pauseGroup(_ groupID: String) async {
        for id in matching(statuses: [.added, .queued, .waitingNetwork, .downloading, .paused], group: groupID) {
            await userStop(id: id, to: .paused)
        }
    }

    /// 恢复这一组里已暂停和已登记的任务。
    /// - Parameter groupID: 分组标识。
    public func resumeGroup(_ groupID: String) {
        for id in matching(statuses: [.paused, .added], group: groupID) {
            resume(id: id)
        }
    }

    /// 取消这一组里尚未结束的任务。
    /// - Parameter groupID: 分组标识。
    public func cancelGroup(_ groupID: String) async {
        for id in matching(statuses: [.added, .queued, .waitingNetwork, .downloading, .paused], group: groupID) {
            await userStop(id: id, to: .cancelled)
        }
    }

    /// 删除这一组的记录、断点和目标文件。
    /// - Parameter groupID: 分组标识。
    public func deleteGroup(_ groupID: String) async {
        let ids = records.values.filter { $0.request.groupID == groupID && $0.status != .removed && $0.status != .deleted }.map(\.id)
        for id in ids {
            await userStop(id: id, to: .deleted)
        }
    }

    /// 更新同时下载上限。小于 1 时忽略；超出的下载会退回排队。
    /// - Parameter limit: 新的上限。
    public func setConcurrentLimit(_ limit: Int) async {
        guard limit >= 1 else { return }
        self.limit = limit
        while active.count > self.limit {
            guard let id = startedOrder.last(where: { active.contains($0) }) ?? active.first else { break }
            await userStop(id: id, to: .queued)
            if active.contains(id) {
                break
            }
        }
        pump()
    }

    /// 更新全局网络要求，并立刻按新要求暂停或重新排队。
    /// - Parameter type: 新的全局要求。`nil` 取消额外限制。
    public func setGlobalNetwork(_ type: NetworkType?) async {
        globalNetwork = type
        await applyNetwork(network.current())
    }

    /// 记下全局速度上限。后台传输本期不读取它。
    /// - Parameter bytesPerSecond: 字节每秒。`nil` 表示不限。
    public func setGlobalSpeed(_ bytesPerSecond: Int64?) {
        speedLimit = bytesPerSecond
    }

    /// 打开或关闭监视器的调试输出。
    /// - Parameter enabled: 为真时允许调试记录。
    public func setLogging(_ enabled: Bool) {
        monitor.setDebug(enabled)
    }

    /// 按标识读取一条快照。不存在时返回 nil。
    /// - Parameter id: 任务标识。
    public func record(id: String) -> DownloadRecord? {
        records[id]
    }

    /// 按状态筛选。空集合返回全部，按优先级、创建时间和标识排序。
    /// - Parameter statuses: 要保留的状态。
    public func records(statuses: Set<Status> = []) -> [DownloadRecord] {
        records.values
            .filter { statuses.isEmpty || statuses.contains($0.status) }
            .sorted { lhs, rhs in
                if lhs.request.priority != rhs.request.priority {
                    return lhs.request.priority > rhs.request.priority
                }
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt < rhs.createdAt
                }
                return lhs.id < rhs.id
            }
    }

    /// 读取这一组的快照，排序与 `records(statuses:)` 相同。
    /// - Parameter groupID: 分组标识。
    public func records(groupID: String) -> [DownloadRecord] {
        records(statuses: []).filter { $0.request.groupID == groupID }
    }

    /// 是否还有排队、下载中或等待网络的任务。
    public func hasActiveDownloads() -> Bool {
        records.values.contains { $0.status.isActive }
    }

    /// 正在下载的任务速度之和，单位字节每秒。
    public func fleetSpeed() -> Int64 {
        records.values.filter { $0.status == .downloading }.reduce(0) { $0 + $1.speedBps }
    }

    /// 正在下载的任务合计剩余毫秒。速度为 0 或总长度未知时返回 -1。
    public func fleetRemainingMillis() -> Int64 {
        let downloading = records.values.filter { $0.status == .downloading }
        let speed = downloading.reduce(Int64(0)) { $0 + $1.speedBps }
        guard speed > 0, downloading.allSatisfy({ $0.totalBytes >= 0 }) else { return -1 }
        let remaining = downloading.reduce(Int64(0)) { $0 + max(0, $1.totalBytes - $1.downloadedBytes) }
        return remaining * 1000 / speed
    }

    /// 让传输探测资源长度。未知或失败时返回 -1。
    public func contentLength(url: URL, headers: [String: String]) async -> Int64 {
        await transport.contentLength(url: url, headers: headers)
    }

    /// 导出当前队列、重试和错误计数。地址只保留协议和主机。
    public func dumpState() -> String {
        let metrics = monitor.snapshot()
        let queued = records.values.filter { $0.status == .queued }.count
        var lines = ["active=\(active.count) queued=\(queued)"]
        for record in records.values.sorted(by: { $0.createdAt < $1.createdAt }) {
            lines.append("id=\(record.id) status=\(record.status) attempts=\(record.retryAttempts) host=\(redact(record.request.url))")
        }
        lines.append("repositoryWrites=\(metrics.repositoryWrites)")
        lines.append("retries=\(format(metrics.retryCounts))")
        lines.append("errors=\(format(metrics.errorCounts))")
        return lines.joined(separator: "\n")
    }

    /// 结束调度和传输，并放行还在等待的调用。
    public func close() {
        closed = true
        frozen = true
        transport.shutdown()
        network.stop()
        let pending = waiters
        waiters.removeAll()
        pending.values.forEach { $0.resume(returning: nil) }
        let idle = idleWaiters
        idleWaiters.removeAll()
        idle.forEach { $0.resume() }
    }

    /// 挂起到没有排队、下载中或等待网络的任务。
    public func awaitIdle() async {
        if !hasActiveDownloads() {
            return
        }
        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
        }
    }

    /// 当前全局速度上限。`nil` 表示不限。
    public var globalSpeedLimit: Int64? { speedLimit }
    /// 当前同时下载上限。
    public var concurrentLimit: Int { limit }

    private func bind() {
        transport.setEventHandler { [weak self] event in
            guard let self else { return }
            Task { await self.handle(event) }
        }
        network.observe { [weak self] snapshot in
            guard let self else { return }
            Task { await self.applyNetwork(snapshot) }
        }
    }

    /// 按入队策略决定新建、更新或替换。
    private func accept(_ request: DownloadRequest) async throws -> String {
        var request = request
        if request.enqueueAction == .incrementFileName {
            request.destination = try request.destination.nextFree(isTaken: isTaken)
            return try addNew(request)
        }
        let id = try PublicID.generate(url: request.urlText, destination: request.destination, namespace: namespace)
        guard let existing = records[id] else {
            return try addNew(request)
        }
        if existing.status == .deleted {
            return try await replace(existing, with: request)
        }
        switch request.enqueueAction {
        case .doNotEnqueueIfExisting:
            return id
        case .updateAccordingly:
            update(existing, with: request)
            return id
        case .replaceExisting:
            return try await replace(existing, with: request)
        case .incrementFileName:
            return id
        }
    }

    private func addNew(_ request: DownloadRequest) throws -> String {
        let id = try PublicID.generate(url: request.urlText, destination: request.destination, namespace: namespace)
        let now = clock.nowMillis()
        let adapter = ResourceClaim.claim(url: request.urlText, tags: request.tags, adapters: adapters)
        let record = try DownloadRecord(
            id: id,
            request: request,
            adapterID: adapter,
            status: .added,
            createdAt: now,
            updatedAt: now
        )
        records[id] = record
        dirty = true
        publish(record, .added)
        if request.downloadOnEnqueue {
            try change(id, to: .queued)
        }
        return id
    }

    private func update(_ existing: DownloadRecord, with request: DownloadRequest) {
        var record = existing
        record.request.headers = request.headers
        record.request.priority = request.priority
        record.request.tags = request.tags
        record.request.extras = request.extras
        record.request.retryPolicy = request.retryPolicy
        record.request.progressIntervalMillis = request.progressIntervalMillis
        record.request.outputURI = request.outputURI
        record.updatedAt = max(record.updatedAt, clock.nowMillis())
        records[record.id] = record
        dirty = true
    }

    private func replace(_ existing: DownloadRecord, with request: DownloadRequest) async throws -> String {
        if existing.status == .downloading || active.contains(existing.id) {
            _ = await waitStop(existing.id)
            active.remove(existing.id)
        }
        deleteFiles(existing.id, keepTarget: false)
        records[existing.id] = nil
        return try addNew(request)
    }

    private func isTaken(_ relative: String) -> Bool {
        let used = records.values.contains {
            $0.request.destination.relativePath == relative && $0.status != .removed && $0.status != .deleted
        }
        if used {
            return true
        }
        guard let url = try? Destination(relative).resolve(inside: root) else {
            return true
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// 调用方要求停在 `status`。正在下载时先等传输终态。
    private func userStop(id: String, to status: Status) async {
        guard let record = records[id] else { return }
        guard StateMachine.allows(from: record.status, to: status) else { return }
        if record.status != .downloading {
            if status == .removed {
                deleteFiles(id, keepTarget: true)
            } else if status == .deleted {
                deleteFiles(id, keepTarget: false)
            }
            try? change(id, to: status)
            save()
            pump()
            resolveIdle()
            return
        }
        guard !settling.contains(id) else { return }
        settling.insert(id)
        let terminal = await waitStop(id)
        settling.remove(id)
        guard records[id]?.status == .downloading else { return }
        switch terminal {
        case .finished(let file, let total, let headers):
            if status == .deleted {
                StorageLayout.remove(file)
                deleteFiles(id, keepTarget: false)
                active.remove(id)
                try? change(id, to: .deleted)
                save()
            } else if status == .removed {
                await finish(id: id, file: file, total: total, headers: headers)
                if records[id]?.status == .completed {
                    deleteFiles(id, keepTarget: true)
                    try? change(id, to: .removed)
                    save()
                }
            } else {
                await finish(id: id, file: file, total: total, headers: headers)
            }
        case .stopped(let resume, let bytes):
            park(id: id, to: status, resume: resume, bytes: bytes)
        case .failed(_, let resume):
            park(id: id, to: status, resume: resume, bytes: records[id]?.downloadedBytes ?? 0)
        case nil:
            park(id: id, to: status, resume: records[id]?.resumeLocation, bytes: records[id]?.downloadedBytes ?? 0)
        }
        pump()
        resolveIdle()
    }

    /// 传输已停。先记下断点和字节，再改状态。
    private func park(id: String, to status: Status, resume: String?, bytes: Int64) {
        guard var record = records[id] else { return }
        if bytes > 0 {
            record.downloadedBytes = bytes
            record.committedBytes = bytes
        }
        if let resume {
            record.resumeLocation = resume
        }
        record.speedBps = 0
        record.etaMillis = -1
        records[id] = record
        active.remove(id)
        startedOrder.removeAll { $0 == id }
        if status == .removed {
            deleteFiles(id, keepTarget: true)
        } else if status == .deleted {
            deleteFiles(id, keepTarget: false)
        }
        try? change(id, to: status)
        save()
    }

    private func waitStop(_ id: String) async -> Terminal? {
        await withCheckedContinuation { continuation in
            waiters[id] = continuation
            transport.requestStop(id: id)
        }
    }

    private func handle(_ event: TransportEvent) async {
        if closed { return }
        switch event {
        case .progress(let id, let generation, let downloaded, let total):
            noteProgress(id: id, generation: generation, downloaded: downloaded, total: total)
        case .connected(let id, let generation, let fingerprint):
            guard generations[id] == generation, let record = records[id], record.status == .downloading else { return }
            publish(record, .connected(fingerprint))
        case .resumeFailed(let id, let generation, let cause):
            guard generations[id] == generation, let record = records[id] else { return }
            publish(record, .resumeFailed(cause))
        case .stopped(let id, let generation, let resume, let bytes):
            await deliver(id: id, generation: generation, .stopped(resume, bytes))
        case .finished(let id, let generation, let file, let total, let headers):
            await deliver(id: id, generation: generation, .finished(file, total, headers))
        case .failed(let id, let generation, let error, let resume):
            await deliver(id: id, generation: generation, .failed(error, resume))
        }
    }

    /// 把终态交给正在等待的停止操作；没人等待时按暂停、完成或失败收尾。
    private func deliver(id: String, generation: Int64, _ terminal: Terminal) async {
        guard generations[id] == generation else { return }
        if let waiter = waiters.removeValue(forKey: id) {
            waiter.resume(returning: terminal)
            return
        }
        guard records[id]?.status == .downloading else { return }
        switch terminal {
        case .stopped(let resume, let bytes):
            park(id: id, to: .paused, resume: resume, bytes: bytes)
            pump()
        case .finished(let file, let total, let headers):
            await finish(id: id, file: file, total: total, headers: headers)
        case .failed(let error, let resume):
            if let resume {
                if var record = records[id] {
                    record.resumeLocation = resume
                    records[id] = record
                }
            }
            active.remove(id)
            startedOrder.removeAll { $0 == id }
            fail(id: id, error: error)
        }
        resolveIdle()
    }

    /// 校验通过后把临时文件换到目标路径。
    private func finish(id: String, file: URL, total: Int64, headers: [String: String]) async {
        guard var record = records[id], record.status == .downloading else {
            StorageLayout.remove(file)
            return
        }
        let header = headers.first { $0.key.compare("content-md5", options: .caseInsensitive) == .orderedSame }?.value
        if let header {
            record.contentMD5 = header
            records[id] = record
        }
        if let spec = record.request.integrity {
            let checker = integrity
            let md5 = header ?? record.contentMD5
            let ok = await Task.detached {
                checker.matches(file: file, spec: spec, contentMD5: md5)
            }.value
            guard records[id]?.status == .downloading else { return }
            if !ok {
                StorageLayout.remove(file)
                active.remove(id)
                startedOrder.removeAll { $0 == id }
                fail(id: id, error: TransferError.make(
                    code: .invalidContentHash,
                    message: "摘要不一致",
                    traceID: id,
                    retryable: false
                ))
                return
            }
        }
        guard let destination = try? records[id]?.request.destination.resolve(inside: root) else {
            StorageLayout.remove(file)
            active.remove(id)
            fail(id: id, error: TransferError.make(code: .securityPathTraversal, message: "目标路径不合法", traceID: id, retryable: false))
            return
        }
        do {
            try commitFile(from: file, to: destination)
        } catch {
            StorageLayout.remove(file)
            active.remove(id)
            fail(id: id, error: TransferError.map(error, traceID: id))
            return
        }
        let size = StorageLayout.fileSize(destination)
        record = records[id] ?? record
        record.downloadedBytes = size
        record.committedBytes = size
        record.totalBytes = total >= 0 ? total : size
        record.resumeLocation = nil
        record.speedBps = 0
        record.etaMillis = -1
        records[id] = record
        clearSidecars(id)
        active.remove(id)
        startedOrder.removeAll { $0 == id }
        try? change(id, to: .completed)
        save()
        pump()
        resolveIdle()
    }

    /// 按重试策略改成等待网络、退避后重新排队，或记为失败。
    private func fail(id: String, error: DownloadError) {
        guard let record = records[id] else { return }
        guard record.status == .downloading else { return }
        monitor.failed(id: id, code: error.code)
        let policy = record.request.retryPolicy
        switch planRetry(policy: policy, error: error, attemptsSoFar: record.retryAttempts) {
        case .waitForNetwork:
            if var current = records[id] {
                current.error = error
                records[id] = current
            }
            monitor.retried(id: id, attempts: record.retryAttempts, delayMillis: 0, code: error.code)
            try? change(id, to: .waitingNetwork, error: error)
        case .backoff(let delay, let next):
            if var current = records[id] {
                current.retryAttempts = next
                current.error = error
                records[id] = current
            }
            retryNotBefore[id] = clock.nowMillis() + delay
            monitor.retried(id: id, attempts: next, delayMillis: delay, code: error.code)
            try? change(id, to: .queued, error: error)
            schedule(delay)
        case .fail:
            try? change(id, to: .failed, error: error)
        }
        save()
        pump()
        resolveIdle()
    }

    /// 更新内存里的字节、速度和剩余时间。节流通过才对外发进度。
    private func noteProgress(id: String, generation: Int64, downloaded: Int64, total: Int64) {
        guard generations[id] == generation, var record = records[id], record.status == .downloading else { return }
        let safeBytes = max(downloaded, 0)
        let safeTotal = total >= 0 ? total : record.totalBytes
        let now = clock.nowMillis()
        var speed = record.speedBps
        if let mark = speedMarks[id], now > mark.time {
            let delta = safeBytes - mark.bytes
            speed = delta > 0 ? delta * 1000 / (now - mark.time) : 0
        }
        speedMarks[id] = (now, safeBytes)
        let eta: Int64 = (speed > 0 && safeTotal >= safeBytes) ? (safeTotal - safeBytes) * 1000 / speed : -1
        record.downloadedBytes = safeBytes
        if safeTotal >= 0 {
            record.totalBytes = safeTotal
        }
        record.speedBps = max(speed, 0)
        record.etaMillis = eta
        records[id] = record
        var throttle = throttles[id] ?? ProgressThrottle(
            intervalMillis: record.request.progressIntervalMillis ?? Defaults.progressIntervalMillis
        )
        let emit = throttle.shouldEmit(downloadedBytes: safeBytes, nowMillis: now)
        throttles[id] = throttle
        guard emit else { return }
        publish(record, .progress(DownloadProgress(
            recordID: id,
            downloadedBytes: safeBytes,
            totalBytes: record.totalBytes,
            speedBps: record.speedBps,
            etaMillis: eta
        )))
    }

    /// 未冻结时拉起可以开始的排队任务，然后落盘。
    private func pump() {
        if !frozen, !closed {
            startReady()
        }
        save()
        resolveIdle()
    }

    /// 在并发上限内，按创建时间启动满足网络条件且未到重试时间的排队任务。
    private func startReady() {
        let candidates = records.values
            .filter { $0.status == .queued }
            .sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }
        for candidate in candidates {
            if active.count >= limit {
                break
            }
            guard let record = records[candidate.id], record.status == .queued, !active.contains(record.id) else { continue }
            if let ready = retryNotBefore[record.id], clock.nowMillis() < ready {
                continue
            }
            let snapshot = network.current()
            if !NetworkPolicy.allows(snapshot, task: record.request.networkType, global: globalNetwork) {
                try? change(record.id, to: .waitingNetwork)
                continue
            }
            if pathBusy(record) {
                try? change(record.id, to: .downloading)
                let error = TransferError.make(code: .unknown, message: "目标文件正在写入", traceID: record.id, retryable: false)
                active.remove(record.id)
                try? change(record.id, to: .failed, error: error)
                monitor.failed(id: record.id, code: error.code)
                continue
            }
            retryNotBefore[record.id] = nil
            let generation = nextGeneration
            nextGeneration += 1
            generations[record.id] = generation
            throttles[record.id] = ProgressThrottle(
                intervalMillis: record.request.progressIntervalMillis ?? Defaults.progressIntervalMillis
            )
            speedMarks[record.id] = nil
            try? change(record.id, to: .downloading)
            active.insert(record.id)
            startedOrder.append(record.id)
            let connections = connectionCount(for: records[record.id] ?? record)
            monitor.debug("id=\(record.id) connections=\(connections)")
            let current = records[record.id] ?? record
            transport.start(TransportJob(
                id: current.id,
                generation: generation,
                url: current.request.url,
                headers: current.request.headers,
                relativePath: current.request.destination.relativePath,
                resumeRelativePath: current.resumeLocation
            ))
        }
    }

    private func connectionCount(for record: DownloadRecord) -> Int {
        guard record.adapterID != Defaults.fileAdapterID else { return 1 }
        return max(1, blockStrategy.count(record.totalBytes, record.request.connectionCount))
    }

    private func pathBusy(_ record: DownloadRecord) -> Bool {
        records.values.contains {
            $0.id != record.id &&
                $0.status == .downloading &&
                $0.request.destination.relativePath == record.request.destination.relativePath
        }
    }

    /// 网络变化后暂停不再允许的下载，并把重新满足条件的任务放回队列。
    private func applyNetwork(_ snapshot: NetworkSnapshot) async {
        if closed { return }
        let becameAvailable = !lastAvailable && snapshot.available
        lastAvailable = snapshot.available
        let downloading = active.filter { records[$0]?.status == .downloading }
        for id in downloading {
            guard let record = records[id] else { continue }
            if !NetworkPolicy.allows(snapshot, task: record.request.networkType, global: globalNetwork) {
                await userStop(id: id, to: .waitingNetwork)
            }
        }
        for record in records.values where record.status == .waitingNetwork {
            if NetworkPolicy.allows(snapshot, task: record.request.networkType, global: globalNetwork) {
                try? change(record.id, to: .queued)
            }
        }
        if becameAvailable {
            for record in records.values where retryNotBefore[record.id] != nil && record.request.retryPolicy.retryOnNetworkGain {
                if let code = record.error?.code, code == .noNetwork || code == .unknownHost || code == .connectionTimeout {
                    retryNotBefore[record.id] = nil
                }
            }
        }
        save()
        pump()
    }

    private func schedule(_ delay: Int64) {
        let nanos = UInt64(max(delay, 0)) * 1_000_000
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            await self?.wake()
        }
    }

    private func wake() {
        guard !closed else { return }
        pump()
    }

    /// 对照磁盘和仍在跑的会话，修正启动时读到的记录。
    private func reconcile(running: Set<String>) {
        for id in Array(records.keys) {
            guard let record = records[id] else { continue }
            let target = try? record.request.destination.resolve(inside: root)
            let exists = target.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            let length = target.map { StorageLayout.fileSize($0) } ?? 0
            let digest: Bool?
            if let spec = record.request.integrity, let target, exists {
                digest = integrity.matches(file: target, spec: spec, contentMD5: record.contentMD5)
            } else if record.request.integrity != nil {
                digest = false
            } else {
                digest = nil
            }
            let resumeExists = record.resumeLocation.map {
                FileManager.default.fileExists(atPath: StorageLayout.url(root: root, relative: $0).path)
            } ?? false
            let partial = StorageLayout.url(root: root, relative: StorageLayout.partialRelative(id: id))
            let observation = StartupObservation(
                status: record.status,
                totalBytes: record.totalBytes,
                targetExists: exists,
                targetLength: length,
                digestMatches: digest,
                hasIntegrity: record.request.integrity != nil,
                sessionRunning: running.contains(id),
                resumeExists: resumeExists,
                temporaryExists: FileManager.default.fileExists(atPath: partial.path),
                autoStart: !frozen
            )
            switch StartupReconcile.decide(observation) {
            case .keep:
                break
            case .reattach:
                generations[id] = 0
                active.insert(id)
                if !startedOrder.contains(id) {
                    startedOrder.append(id)
                }
                repair(id, to: .downloading)
            case .complete:
                if var current = records[id] {
                    current.downloadedBytes = length
                    current.committedBytes = length
                    current.resumeLocation = nil
                    records[id] = current
                }
                clearSidecars(id)
                repair(id, to: .completed)
            case .queue(let zero):
                if zero {
                    if var current = records[id] {
                        current.downloadedBytes = 0
                        current.committedBytes = 0
                        current.resumeLocation = nil
                        records[id] = current
                    }
                    clearSidecars(id)
                    StorageLayout.remove(partial)
                }
                repair(id, to: .queued)
            case .pause:
                repair(id, to: .paused)
            }
        }
    }

    private func repair(_ id: String, to status: Status) {
        guard var record = records[id], record.status != status else { return }
        let previous = record.status
        record.status = status
        record.updatedAt = max(record.updatedAt, clock.nowMillis())
        if status == .completed || status == .queued {
            record.error = nil
        }
        records[id] = record
        dirty = true
        monitor.stateChanged(id: id, status: status)
        if let event = lifecycleEvent(from: previous, to: status, error: nil) {
            publish(record, event)
        }
    }

    @discardableResult
    /// 按白名单改状态并发布对应事件。相同状态只有排队和等待网络可以再写一次。
    private func change(_ id: String, to status: Status, error: DownloadError? = nil) throws -> DownloadRecord? {
        guard var record = records[id] else { return nil }
        if record.status == status, status != .queued, status != .waitingNetwork {
            return record
        }
        let previous = record.status
        try StateMachine.require(from: previous, to: status)
        record.status = status
        record.updatedAt = max(record.updatedAt, clock.nowMillis())
        if let error {
            record.error = error
        } else if status == .downloading || status == .completed {
            record.error = nil
        }
        if status == .completed || status == .paused || status == .cancelled || status == .waitingNetwork || status == .queued {
            record.speedBps = 0
            record.etaMillis = -1
        }
        records[id] = record
        dirty = true
        monitor.stateChanged(id: id, status: status)
        if let event = lifecycleEvent(from: previous, to: status, error: error) {
            publish(record, event)
        }
        return record
    }

    private func lifecycleEvent(from: Status, to: Status, error: DownloadError?) -> DownloadEvent? {
        if to == .queued, from == .paused {
            return .resumed
        }
        switch to {
        case .added:
            return .added
        case .queued:
            return .queued(waitingOnNetwork: false)
        case .waitingNetwork:
            return .waitingNetwork
        case .downloading:
            return .started
        case .paused:
            return .paused
        case .completed:
            return .completed
        case .failed:
            return .failed(error ?? TransferError.make(code: .unknown, message: "下载失败", traceID: "unknown"))
        case .cancelled:
            return .cancelled
        case .removed:
            return .removed
        case .deleted:
            return .deleted
        }
    }

    private func publish(_ record: DownloadRecord, _ event: DownloadEvent) {
        notify(DownloadNotice(record: record, event: event, snapshot: records(statuses: [])))
    }

    /// 有改动时把全部记录写成二进制 plist。失败只记一次落盘错误。
    private func save() {
        guard dirty, !closed else { return }
        dirty = false
        for record in records.values {
            catalog.apply(record)
        }
        do {
            try catalog.flush()
            monitor.wroteRepository()
        } catch {
            monitor.persistenceFailed("记录没有写入")
        }
    }

    private func deleteFiles(_ id: String, keepTarget: Bool) {
        guard let record = records[id] else { return }
        clearSidecars(id)
        StorageLayout.remove(StorageLayout.url(root: root, relative: StorageLayout.partialRelative(id: id)))
        if !keepTarget, let target = try? record.request.destination.resolve(inside: root) {
            StorageLayout.remove(target)
        }
        if var current = records[id] {
            current.resumeLocation = nil
            records[id] = current
        }
    }

    private func clearSidecars(_ id: String) {
        StorageLayout.remove(StorageLayout.url(root: root, relative: StorageLayout.resumeRelative(id: id)))
        if let relative = records[id]?.resumeLocation {
            StorageLayout.remove(StorageLayout.url(root: root, relative: relative))
        }
        StorageLayout.remove(StorageLayout.url(root: root, relative: StorageLayout.workRelative(id: id)))
    }

    private func commitFile(from temporary: URL, to destination: URL) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    private func matching(statuses: Set<Status>, group: String?) -> [String] {
        records.values.compactMap { record in
            guard statuses.contains(record.status) else { return nil }
            if let group, record.request.groupID != group { return nil }
            return record.id
        }
    }

    private func resolveIdle() {
        guard !hasActiveDownloads() else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func redact(_ url: URL) -> String {
        let scheme = url.scheme ?? "http"
        let host = url.host ?? "redacted"
        return "\(scheme)://\(host)/"
    }

    private func format(_ counts: [ErrorCode: Int]) -> String {
        counts.sorted { $0.key.rawValue < $1.key.rawValue }
            .map { "\($0.key):\($0.value)" }
            .joined(separator: ",")
    }
}

/// 传输停下之后、调度尚未消费的终态。
private enum Terminal: Sendable {
    case stopped(String?, Int64)
    case finished(URL, Int64, [String: String])
    case failed(DownloadError, String?)
}
