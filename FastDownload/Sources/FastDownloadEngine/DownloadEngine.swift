import Foundation
import FastDownloadCore

/// 单连接下载。任务串行更新记录，字节写到根目录下的相对路径。进程退出后正在下载的任务会变成暂停。
public actor DownloadEngine {
    private let namespace: String
    private let client: any HTTPClient
    private let paths: DownloadPaths
    private let indexURL: URL
    private let onUpdate: @Sendable (DownloadRecord) async -> Void

    private var stored: [String: DownloadRecord] = [:]
    private var order: [String] = []
    private var runs: [String: Task<Void, Never>] = [:]
    private var tokens: [String: UUID] = [:]
    private var intents: [String: StopIntent] = [:]

    public init(
        namespace: String,
        root: URL,
        client: any HTTPClient,
        onUpdate: @escaping @Sendable (DownloadRecord) async -> Void = { _ in }
    ) throws {
        guard !namespace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DownloadFailure.invalidArgument("namespace 不能为空")
        }
        self.namespace = namespace
        self.client = client
        self.onUpdate = onUpdate
        let paths = try DownloadPaths(root: root)
        self.paths = paths
        let indexURL = paths.root
            .appendingPathComponent(".fastdownload", isDirectory: true)
            .appendingPathComponent("index.json")
        self.indexURL = indexURL
        let loaded = Self.readIndex(at: indexURL)
        self.stored = loaded.stored
        self.order = loaded.order
    }

    public func enqueue(_ request: DownloadRequest) throws -> DownloadRecord {
        let id = try PublicID.generate(
            url: request.url.absoluteString,
            relativePath: request.relativePath,
            namespace: namespace
        )
        if var existing = stored[id] {
            guard existing.status != .deleted else {
                existing = DownloadRecord(
                    id: id,
                    url: request.url,
                    relativePath: request.relativePath,
                    headers: request.headers,
                    groupID: request.groupID,
                    status: request.downloadOnEnqueue ? .queued : .added
                )
                stored[id] = existing
                publish(id)
                if request.downloadOnEnqueue {
                    start(id)
                }
                return stored[id] ?? existing
            }
            if request.downloadOnEnqueue, Self.canStart(existing.status) {
                existing.status = .queued
                existing.errorCode = nil
                stored[id] = existing
                publish(id)
                start(id)
            }
            return stored[id] ?? existing
        }

        let record = DownloadRecord(
            id: id,
            url: request.url,
            relativePath: request.relativePath,
            headers: request.headers,
            groupID: request.groupID,
            status: request.downloadOnEnqueue ? .queued : .added
        )
        stored[id] = record
        order.append(id)
        publish(id)
        if request.downloadOnEnqueue {
            start(id)
        }
        return record
    }

    public func pause(id: String) {
        guard var record = stored[id] else { return }
        guard record.status == .queued || record.status == .downloading else { return }
        if let run = runs[id] {
            intents[id] = .pause
            run.cancel()
            return
        }
        record.status = .paused
        stored[id] = record
        publish(id)
    }

    public func resume(id: String) throws {
        guard var record = stored[id] else {
            throw DownloadFailure.invalidArgument("任务不存在")
        }
        guard Self.canStart(record.status) else { return }
        record.status = .queued
        record.errorCode = nil
        stored[id] = record
        publish(id)
        start(id)
    }

    public func cancel(id: String) {
        guard var record = stored[id] else { return }
        guard record.status != .completed, record.status != .deleted, record.status != .removed else { return }
        if let run = runs[id] {
            intents[id] = .cancel
            run.cancel()
            return
        }
        record.status = .cancelled
        record.errorCode = .cancelled
        stored[id] = record
        publish(id)
    }

    public func remove(id: String) {
        guard var record = stored[id] else { return }
        tokens[id] = nil
        intents[id] = .cancel
        runs[id]?.cancel()
        record.status = .removed
        stored[id] = record
        publish(id)
    }

    public func delete(id: String) throws {
        guard var record = stored[id] else { return }
        tokens[id] = nil
        intents[id] = .cancel
        runs[id]?.cancel()
        DownloadIO.remove(try paths.partialURL(record.relativePath))
        DownloadIO.remove(try paths.fileURL(record.relativePath))
        record.status = .deleted
        record.receivedBytes = 0
        record.totalBytes = nil
        record.errorCode = nil
        stored[id] = record
        publish(id)
    }

    public func records() -> [DownloadRecord] {
        order.compactMap { stored[$0] }
    }

    public func record(id: String) -> DownloadRecord? {
        stored[id]
    }

    public func records(groupID: String) -> [DownloadRecord] {
        records().filter { $0.groupID == groupID }
    }

    private static func canStart(_ status: Status) -> Bool {
        switch status {
        case .added, .queued, .paused, .failed, .cancelled, .waitingNetwork:
            return true
        case .downloading, .completed, .removed, .deleted:
            return false
        }
    }

    private func start(_ id: String) {
        runs[id]?.cancel()
        let token = UUID()
        tokens[id] = token
        intents[id] = nil
        let task = Task {
            await self.run(id, token: token)
        }
        runs[id] = task
    }

    private func run(_ id: String, token: UUID) async {
        guard tokens[id] == token else { return }
        if Task.isCancelled || intents[id] != nil {
            finishStop(id, token: token)
            return
        }
        guard var record = stored[id] else { return }
        record.status = .downloading
        record.errorCode = nil
        stored[id] = record
        publish(id)

        do {
            try await transfer(id, token: token)
            guard tokens[id] == token, intents[id] == nil else {
                finishStop(id, token: token)
                return
            }
            guard var finished = stored[id] else { return }
            let partial = try paths.partialURL(finished.relativePath)
            let destination = try paths.fileURL(finished.relativePath)
            if FileManager.default.fileExists(atPath: partial.path) {
                try DownloadIO.replace(partial, withDestination: destination)
            }
            finished.status = .completed
            finished.errorCode = nil
            if let total = finished.totalBytes {
                finished.receivedBytes = total
            }
            stored[id] = finished
            publish(id)
        } catch is CancellationError {
            finishStop(id, token: token)
        } catch let urlError as URLError where urlError.code == .cancelled {
            finishStop(id, token: token)
        } catch {
            guard tokens[id] == token, var failed = stored[id] else { return }
            failed.status = .failed
            failed.errorCode = map(error)
            stored[id] = failed
            publish(id)
        }

        if runs[id] != nil, tokens[id] == token {
            runs[id] = nil
        }
    }

    private func transfer(_ id: String, token: UUID) async throws {
        guard var record = stored[id] else { return }
        let partial = try paths.partialURL(record.relativePath)
        var offset = DownloadIO.fileSize(partial)
        let opened = try await client.open(
            EngineHTTPRequest(url: record.url, headers: record.headers, byteOffset: offset)
        )
        guard tokens[id] == token else { throw CancellationError() }

        switch opened.head.statusCode {
        case 200:
            if offset > 0 {
                DownloadIO.remove(partial)
                offset = 0
            }
            record.totalBytes = opened.head.totalLength
        case 206:
            if let remaining = opened.head.totalLength {
                record.totalBytes = offset + remaining
            }
        case 404:
            throw DownloadFailure.failed(.httpNotFound)
        case 403:
            throw DownloadFailure.failed(.httpForbidden)
        case 412:
            throw DownloadFailure.failed(.httpPreconditionFailed)
        default:
            throw DownloadFailure.failed(.unknown)
        }
        record.receivedBytes = offset
        stored[id] = record
        publish(id)

        for try await chunk in opened.body {
            try Task.checkCancellation()
            guard tokens[id] == token else { throw CancellationError() }
            if intents[id] != nil { throw CancellationError() }
            guard !chunk.isEmpty else { continue }
            try DownloadIO.append(chunk, to: partial)
            offset += Int64(chunk.count)
            guard var current = stored[id] else { return }
            current.receivedBytes = offset
            stored[id] = current
            publish(id)
        }

        guard tokens[id] == token, intents[id] == nil else { throw CancellationError() }
        if let total = stored[id]?.totalBytes, offset < total {
            throw DownloadFailure.failed(.unknown)
        }
    }

    private func finishStop(_ id: String, token: UUID) {
        guard tokens[id] == token, var record = stored[id] else { return }
        switch intents[id] {
        case .cancel:
            record.status = .cancelled
            record.errorCode = .cancelled
        case .pause, nil:
            record.status = .paused
            record.errorCode = nil
        }
        intents[id] = nil
        stored[id] = record
        publish(id)
    }

    private func map(_ error: Error) -> ErrorCode {
        if let failure = error as? DownloadFailure {
            if case .failed(let code) = failure { return code }
            return .unknown
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return .noNetwork
            case .timedOut:
                return .connectionTimeout
            case .cannotFindHost, .dnsLookupFailed:
                return .unknownHost
            case .cancelled:
                return .cancelled
            default:
                return .unknown
            }
        }
        return .unknown
    }

    private func publish(_ id: String) {
        persist()
        guard let record = stored[id] else { return }
        let callback = onUpdate
        Task {
            await callback(record)
        }
    }

    private struct IndexFile: Codable {
        var records: [DownloadRecord]
    }

    private static func readIndex(at indexURL: URL) -> (stored: [String: DownloadRecord], order: [String]) {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode(IndexFile.self, from: data) else {
            return ([:], [])
        }
        var stored: [String: DownloadRecord] = [:]
        var order: [String] = []
        for var record in decoded.records {
            if record.status == .downloading || record.status == .queued {
                record.status = .paused
            }
            stored[record.id] = record
            order.append(record.id)
        }
        return (stored, order)
    }

    private func persist() {
        let index = IndexFile(records: order.compactMap { stored[$0] })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(index) else { return }
        let directory = indexURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: indexURL, options: .atomic)
    }
}

private enum StopIntent {
    case pause
    case cancel
}
