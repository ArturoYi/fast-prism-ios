import Foundation
import FastDownloadCore
import FastDownloadEngine

@_exported import FastDownloadCore

/// 下载门面。一个命名空间对应一个实例，回调切回主线程。
@MainActor
public final class FastDownloader {
    private let engine: DownloadEngine
    private let bridge: UpdateBridge
    private var handlers: [UUID: @MainActor (DownloadRecord) -> Void] = [:]

    public init(
        namespace: String = "default",
        directory: URL,
        client: any HTTPClient = URLSessionHTTPClient()
    ) throws {
        let bridge = UpdateBridge()
        self.bridge = bridge
        self.engine = try DownloadEngine(
            namespace: namespace,
            root: directory,
            client: client,
            onUpdate: { record in
                await bridge.yield(record)
            }
        )
        bridge.handler = { [weak self] record in
            guard let self else { return }
            for handler in self.handlers.values {
                handler(record)
            }
        }
    }

    /// 登记一条任务。标识由地址、相对路径和命名空间算出。
    @discardableResult
    public func enqueue(_ request: DownloadRequest) async throws -> DownloadRecord {
        try await engine.enqueue(request)
    }

    public func pause(id: String) async {
        await engine.pause(id: id)
    }

    public func resume(id: String) async throws {
        try await engine.resume(id: id)
    }

    public func cancel(id: String) async {
        await engine.cancel(id: id)
    }

    /// 移出队列并保留文件。
    public func remove(id: String) async {
        await engine.remove(id: id)
    }

    /// 删除记录、未完成文件和目标文件。
    public func delete(id: String) async throws {
        try await engine.delete(id: id)
    }

    public func records() async -> [DownloadRecord] {
        await engine.records()
    }

    public func records(groupID: String) async -> [DownloadRecord] {
        await engine.records(groupID: groupID)
    }

    /// 登记主线程回调。返回的标识用来摘掉监听。
    @discardableResult
    public func addUpdateHandler(_ handler: @escaping @MainActor (DownloadRecord) -> Void) -> UUID {
        let id = UUID()
        handlers[id] = handler
        return id
    }

    public func removeUpdateHandler(_ id: UUID) {
        handlers[id] = nil
    }
}

private final class UpdateBridge: @unchecked Sendable {
    var handler: (@MainActor (DownloadRecord) -> Void)?

    func yield(_ record: DownloadRecord) async {
        await MainActor.run {
            self.handler?(record)
        }
    }
}
