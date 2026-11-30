import FastDownloadCore
import FastDownloadEngine
import XCTest

final class ScriptedHTTPClient: HTTPClient, @unchecked Sendable {
    struct Step: Sendable {
        var head: HTTPHead
        var chunks: [Data]
        var hangAfter: Bool
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var recorded: [EngineHTTPRequest] = []

    init(steps: [Step]) {
        self.steps = steps
    }

    func requests() -> [EngineHTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func open(_ request: EngineHTTPRequest) async throws -> HTTPDownload {
        let step: Step? = {
            lock.lock()
            defer { lock.unlock() }
            recorded.append(request)
            guard !steps.isEmpty else { return nil }
            return steps.removeFirst()
        }()
        guard let step else { throw DownloadFailure.failed(.unknown) }
        let body = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                for chunk in step.chunks {
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    continuation.yield(chunk)
                }
                if step.hangAfter {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 20_000_000)
                    }
                    continuation.finish(throwing: CancellationError())
                    return
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return HTTPDownload(head: step.head, body: body)
    }
}

final class DownloadEngineTests: XCTestCase {
    func testPublicIDIsStable() throws {
        let id = try PublicID.generate(
            url: "https://example.com/a.bin",
            relativePath: "downloads/a.bin",
            namespace: "default"
        )
        XCTAssertEqual(id, "a27b0a8b7bee092f193a124d787fcd7a")
    }

    func testRejectsPathEscape() {
        XCTAssertThrowsError(
            try DownloadRequest(
                url: URL(string: "https://example.com/a.bin")!,
                relativePath: "../secret"
            )
        )
    }

    func testWritesBodyAndReloadsCompletedRecord() async throws {
        let root = try makeRoot()
        let client = ScriptedHTTPClient(steps: [
            .init(head: HTTPHead(statusCode: 200, totalLength: 5), chunks: [Data("hello".utf8)], hangAfter: false),
        ])
        let engine = try DownloadEngine(namespace: "default", root: root, client: client)
        let request = try DownloadRequest(
            url: URL(string: "https://example.com/a.bin")!,
            relativePath: "downloads/a.bin"
        )
        let record = try await engine.enqueue(request)
        await waitUntil { await engine.record(id: record.id)?.status == .completed }
        let file = root.appendingPathComponent("downloads/a.bin")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(text, "hello")

        let reloaded = try DownloadEngine(namespace: "default", root: root, client: client)
        let stored = await reloaded.record(id: record.id)
        XCTAssertEqual(stored?.status, .completed)
        XCTAssertEqual(stored?.receivedBytes, 5)
    }

    func testNotFoundDoesNotCreateFile() async throws {
        let root = try makeRoot()
        let client = ScriptedHTTPClient(steps: [
            .init(head: HTTPHead(statusCode: 404, totalLength: nil), chunks: [], hangAfter: false),
        ])
        let engine = try DownloadEngine(namespace: "default", root: root, client: client)
        let request = try DownloadRequest(
            url: URL(string: "https://example.com/missing.bin")!,
            relativePath: "downloads/missing.bin"
        )
        let record = try await engine.enqueue(request)
        await waitUntil { await engine.record(id: record.id)?.status == .failed }
        let stored = await engine.record(id: record.id)
        XCTAssertEqual(stored?.errorCode, .httpNotFound)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("downloads/missing.bin").path))
    }

    func testPauseKeepsPartialAndResumeAppends() async throws {
        let root = try makeRoot()
        let client = ScriptedHTTPClient(steps: [
            .init(head: HTTPHead(statusCode: 200, totalLength: 5), chunks: [Data("hel".utf8)], hangAfter: true),
            .init(head: HTTPHead(statusCode: 206, totalLength: 2), chunks: [Data("lo".utf8)], hangAfter: false),
        ])
        let engine = try DownloadEngine(namespace: "default", root: root, client: client)
        let request = try DownloadRequest(
            url: URL(string: "https://example.com/a.bin")!,
            relativePath: "downloads/a.bin"
        )
        let record = try await engine.enqueue(request)
        await waitUntil { await engine.record(id: record.id)?.receivedBytes == 3 }
        await engine.pause(id: record.id)
        await waitUntil { await engine.record(id: record.id)?.status == .paused }
        try await engine.resume(id: record.id)
        await waitUntil { await engine.record(id: record.id)?.status == .completed }
        let text = try String(contentsOf: root.appendingPathComponent("downloads/a.bin"), encoding: .utf8)
        XCTAssertEqual(text, "hello")
        let offsets = client.requests().map(\.byteOffset)
        XCTAssertEqual(offsets, [0, 3])
    }

    private func makeRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        _ predicate: () async -> Bool
    ) async {
        let clock = ContinuousClock()
        let start = clock.now
        while await !predicate() {
            if start.duration(to: clock.now) > timeout {
                XCTFail("等待条件超时")
                return
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
