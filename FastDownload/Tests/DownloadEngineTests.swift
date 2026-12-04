import CryptoKit
import FastDownload
import FastDownloadCore
import FastDownloadEngine
import XCTest

final class DownloadEngineTests: XCTestCase {
    func testPublicIDIsStable() throws {
        let id = try PublicID.generate(
            url: "https://example.com/a.bin",
            relativePath: "downloads/a.bin",
            namespace: "default"
        )
        XCTAssertEqual(id, "a27b0a8b7bee092f193a124d787fcd7a")
        XCTAssertEqual(Status.added.rawValue, 0)
        XCTAssertEqual(Status.deleted.rawValue, 9)
        XCTAssertEqual(ErrorCode.serverCanceled.rawValue, 13)
        XCTAssertEqual(ErrorCode.interrupted.rawValue, 23)
        XCTAssertEqual(ErrorCode.fileAllocationFailed.rawValue, 30)
        XCTAssertEqual(ErrorCode.noStorageSpace.rawValue, 31)
        XCTAssertFalse(ErrorCode.httpNotFound.retryable)
        XCTAssertTrue(ErrorCode.connectionTimeout.retryable)
        XCTAssertFalse(ErrorCode.invalidContentHash.retryable)
    }

    func testRejectsIllegalRequests() {
        let url = URL(string: "https://example.com/a.bin")!
        XCTAssertThrowsError(try DownloadRequest(url: url, relativePath: "../secret"))
        XCTAssertThrowsError(try DownloadRequest(url: url, relativePath: "/secret"))
        XCTAssertThrowsError(try DownloadRequest(url: url, relativePath: "a//b"))
        XCTAssertThrowsError(try DownloadRequest(url: url, relativePath: "a/./b"))
        XCTAssertThrowsError(try DownloadRequest(url: url, relativePath: "a/../b"))
        XCTAssertThrowsError(try DownloadRequest(url: url, relativePath: "a/\u{0}b"))
        XCTAssertThrowsError(try Destination(String(repeating: "a", count: 256)))
        XCTAssertEqual(try Destination("downloads\\a.bin").relativePath, "downloads\\a.bin")
        XCTAssertThrowsError(try DownloadRequest(url: URL(string: "ftp://example.com/a.bin")!, relativePath: "a.bin"))
        XCTAssertThrowsError(try DownloadRequest(url: URL(string: "https://user:secret@example.com/a.bin")!, relativePath: "a.bin"))
        XCTAssertThrowsError(try DownloadRequest(url: url, relativePath: "a.bin", headers: ["Range": "bytes=0-1"]))
        XCTAssertThrowsError(try DownloadRequest(url: url, relativePath: "a.bin", headers: ["Host": "evil.example"]))
        XCTAssertThrowsError(try DownloadRequest(url: url, relativePath: "a.bin", headers: ["X-Line": "a\nb"]))
    }

    func testStateMachineMatchesTheContract() {
        let table: [Status: Set<Status>] = [
            .added: [.queued, .removed, .deleted],
            .queued: [.queued, .waitingNetwork, .downloading, .paused, .cancelled, .removed, .deleted],
            .waitingNetwork: [.queued, .waitingNetwork, .downloading, .paused, .cancelled, .removed, .deleted],
            .downloading: [.queued, .waitingNetwork, .paused, .completed, .failed, .cancelled, .removed, .deleted],
            .paused: [.queued, .waitingNetwork, .cancelled, .removed, .deleted],
            .failed: [.queued, .waitingNetwork, .cancelled, .removed, .deleted],
            .cancelled: [.queued, .removed, .deleted],
            .completed: [.removed, .deleted],
            .removed: [],
            .deleted: [],
        ]
        for status in Status.allCases {
            XCTAssertEqual(StateMachine.allowed(from: status), table[status])
        }
        XCTAssertThrowsError(try StateMachine.require(from: .queued, to: .failed))
        XCTAssertThrowsError(try StateMachine.require(from: .added, to: .paused))
        XCTAssertFalse(Status.paused.isActive)
        XCTAssertFalse(Status.added.isActive)
        XCTAssertTrue(Status.waitingNetwork.isActive)
    }

    func testWritesBodyAndReloadsCompletedRecord() async throws {
        let root = try makeRoot()
        let client = ScriptedHTTPClient(steps: [
            .init(head: HTTPHead(statusCode: 200, totalLength: 5), chunks: [Data("hello".utf8)], hangAfter: false),
        ])
        let engine = try await makeRangedEngine(root: root, client: client)
        let request = try DownloadRequest(url: URL(string: "https://example.com/a.bin")!, relativePath: "downloads/a.bin")
        let id = try await engine.enqueue(request)
        try await waitUntil { await engine.record(id: id)?.status == .completed }
        let text = try String(contentsOf: root.appendingPathComponent("downloads/a.bin"), encoding: .utf8)
        XCTAssertEqual(text, "hello")
        await engine.close()

        let reloaded = try await makeRangedEngine(root: root, client: client, autoStart: false)
        let stored = await reloaded.record(id: id)
        XCTAssertEqual(stored?.status, .completed)
        XCTAssertEqual(stored?.downloadedBytes, 5)
        await reloaded.close()
    }

    func testNotFoundDoesNotRetryOrCreateFile() async throws {
        let root = try makeRoot()
        let client = ScriptedHTTPClient(steps: [
            .init(head: HTTPHead(statusCode: 404, totalLength: nil), chunks: [], hangAfter: false),
        ])
        let policy = try RetryPolicy(maxAttempts: 3, initialDelayMillis: 20, multiplier: 1, maxDelayMillis: 20, jitter: 0)
        let engine = try await makeRangedEngine(root: root, client: client)
        let request = try DownloadRequest(
            url: URL(string: "https://example.com/missing.bin")!,
            relativePath: "downloads/missing.bin",
            retryPolicy: policy
        )
        let id = try await engine.enqueue(request)
        try await waitUntil { await engine.record(id: id)?.status == .failed }
        let stored = await engine.record(id: id)
        XCTAssertEqual(stored?.error?.code, .httpNotFound)
        XCTAssertEqual(stored?.retryAttempts, 0)
        XCTAssertEqual(client.requests().count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("downloads/missing.bin").path))
        let dump = await engine.dumpState()
        XCTAssertFalse(dump.contains("missing.bin"))
        XCTAssertTrue(dump.contains("example.com"))
        await engine.close()
    }

    func testPauseKeepsPartialAndResumeAppends() async throws {
        let root = try makeRoot()
        let client = ScriptedHTTPClient(steps: [
            .init(head: HTTPHead(statusCode: 200, totalLength: 5), chunks: [Data("hel".utf8)], hangAfter: true),
            .init(head: HTTPHead(statusCode: 206, totalLength: 2, contentRangeStart: 3, resourceTotal: 5), chunks: [Data("lo".utf8)], hangAfter: false),
        ])
        let engine = try await makeRangedEngine(root: root, client: client)
        let request = try DownloadRequest(url: URL(string: "https://example.com/a.bin")!, relativePath: "downloads/a.bin")
        let id = try await engine.enqueue(request)
        try await waitUntil { await engine.record(id: id)?.downloadedBytes == 3 }
        await engine.pause(id: id)
        let paused = await engine.record(id: id)
        XCTAssertEqual(paused?.status, .paused)
        let resume = root.appendingPathComponent(".fastdownload/resume/\(id).resume")
        XCTAssertTrue(FileManager.default.fileExists(atPath: resume.path))
        await engine.resume(id: id)
        try await waitUntil { await engine.record(id: id)?.status == .completed }
        let text = try String(contentsOf: root.appendingPathComponent("downloads/a.bin"), encoding: .utf8)
        XCTAssertEqual(text, "hello")
        XCTAssertEqual(client.requests().map(\.byteOffset), [0, 3])
        await engine.close()
    }

    func testStatus200DropsPartialAndDownloadsOnceFromZero() async throws {
        let root = try makeRoot()
        let client = ScriptedHTTPClient(steps: [
            .init(head: HTTPHead(statusCode: 200, totalLength: 5), chunks: [Data("hel".utf8)], hangAfter: true),
            .init(head: HTTPHead(statusCode: 200, totalLength: 3), chunks: [Data("XXX".utf8)], hangAfter: false),
            .init(head: HTTPHead(statusCode: 200, totalLength: 5), chunks: [Data("hello".utf8)], hangAfter: false),
        ])
        let notices = NoticeLog()
        let engine = try await makeRangedEngine(root: root, client: client, onNotice: { notices.add($0) })
        let request = try DownloadRequest(url: URL(string: "https://example.com/a.bin")!, relativePath: "downloads/a.bin")
        let id = try await engine.enqueue(request)
        try await waitUntil { await engine.record(id: id)?.downloadedBytes == 3 }
        await engine.pause(id: id)
        await engine.resume(id: id)
        try await waitUntil { await engine.record(id: id)?.status == .completed }
        let text = try String(contentsOf: root.appendingPathComponent("downloads/a.bin"), encoding: .utf8)
        XCTAssertEqual(text, "hello")
        XCTAssertEqual(client.requests().map(\.byteOffset), [0, 3, 0])
        XCTAssertTrue(notices.containsResumeFailure(.responseResetRangeNotFromZero))
        await engine.close()
    }

    func testHashMismatchLeavesPreviousFileAndDoesNotRetry() async throws {
        let root = try makeRoot()
        let destination = root.appendingPathComponent("downloads/a.bin")
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: destination)
        let client = ScriptedHTTPClient(steps: [
            .init(head: HTTPHead(statusCode: 200, totalLength: 5), chunks: [Data("hello".utf8)], hangAfter: false),
        ])
        let engine = try await makeRangedEngine(root: root, client: client)
        let request = try DownloadRequest(
            url: URL(string: "https://example.com/a.bin")!,
            relativePath: "downloads/a.bin",
            integrity: try IntegritySpec.sha256Hex(String(repeating: "ab", count: 32))
        )
        let id = try await engine.enqueue(request)
        try await waitUntil { await engine.record(id: id)?.status == .failed }
        try await Task.sleep(for: .milliseconds(80))
        let stored = await engine.record(id: id)
        XCTAssertEqual(stored?.error?.code, .invalidContentHash)
        XCTAssertEqual(stored?.retryAttempts, 0)
        XCTAssertEqual(client.requests().count, 1)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "old")
        await engine.close()
    }

    func testRetryThenFail() async throws {
        let root = try makeRoot()
        let client = ThrowingHTTPClient(error: URLError(.timedOut))
        let policy = try RetryPolicy(maxAttempts: 1, initialDelayMillis: 20, multiplier: 1, maxDelayMillis: 20, jitter: 0)
        let engine = try await makeRangedEngine(root: root, client: client)
        let request = try DownloadRequest(
            url: URL(string: "https://example.com/a.bin")!,
            relativePath: "downloads/a.bin",
            retryPolicy: policy
        )
        let id = try await engine.enqueue(request)
        try await waitUntil { await engine.record(id: id)?.status == .failed }
        let stored = await engine.record(id: id)
        XCTAssertEqual(stored?.error?.code, .connectionTimeout)
        XCTAssertEqual(stored?.retryAttempts, 1)
        XCTAssertEqual(client.opens, 2)
        await engine.close()
    }

    func testConcurrencyLimitReleasesTheNextTask() async throws {
        let root = try makeRoot()
        let transport = GateTransport(root: root)
        let clock = ManualClock()
        let engine = try await makeEngine(root: root, transport: transport, limit: 2, clock: clock)
        var ids: [String] = []
        for index in 0..<4 {
            clock.advance(10)
            let request = try DownloadRequest(
                url: URL(string: "https://example.com/\(index).bin")!,
                relativePath: "downloads/\(index).bin"
            )
            ids.append(try await engine.enqueue(request))
        }
        try await waitUntil { transport.startCount() == 2 }
        expectEqual(await engine.records(statuses: [.downloading]).count, 2)
        expectEqual(await engine.records(statuses: [.queued]).count, 2)
        try transport.succeed(ids[0], root: root)
        try await waitUntil { transport.startCount() == 3 }
        try transport.succeed(ids[1], root: root)
        try await waitUntil { transport.startCount() == 4 }
        try transport.succeed(ids[2], root: root)
        try transport.succeed(ids[3], root: root)
        try await waitUntil { await engine.records(statuses: [.completed]).count == 4 }
        await engine.close()
    }

    func testCellularWaitsUntilTheNetworkIsAllowed() async throws {
        let root = try makeRoot()
        let transport = GateTransport(root: root)
        let network = ManualNetwork(.cellular)
        let engine = try await makeEngine(root: root, transport: transport, network: network, global: .wifiOnly)
        let request = try DownloadRequest(
            url: URL(string: "https://example.com/a.bin")!,
            relativePath: "downloads/a.bin",
            networkType: .all
        )
        let id = try await engine.enqueue(request)
        try await waitUntil { await engine.record(id: id)?.status == .waitingNetwork }
        XCTAssertEqual(transport.startCount(), 0)
        await engine.setGlobalNetwork(.all)
        try await waitUntil { await engine.record(id: id)?.status == .downloading }
        XCTAssertEqual(transport.startCount(), 1)
        network.publish(.wifi)
        await engine.setGlobalNetwork(.wifiOnly)
        try await waitUntil { transport.startCount() == 1 }
        expectEqual(await engine.record(id: id)?.status, .downloading)
        await engine.close()
    }

    func testProgressDoesNotRewriteThePlist() async throws {
        let root = try makeRoot()
        let transport = GateTransport(root: root)
        let engine = try await makeEngine(root: root, transport: transport, limit: 1)
        let id = try await engine.enqueue(request(path: "downloads/a.bin"))
        try await waitUntil { await engine.record(id: id)?.status == .downloading }
        let before = try plistStatus(root: root, id: id)
        let stamp = try modificationDate(plistURL(root))
        transport.emitProgress(id, bytes: 32, total: 100)
        try await waitUntil { await engine.record(id: id)?.downloadedBytes == 32 }
        XCTAssertEqual(try plistStatus(root: root, id: id), before)
        XCTAssertEqual(try modificationDate(plistURL(root)), stamp)
        XCTAssertFalse(try plistKeys(root: root, id: id).contains("downloadedBytes"))
        await engine.pause(id: id)
        XCTAssertEqual(try plistStatus(root: root, id: id), Status.paused.rawValue)
        XCTAssertGreaterThan(try modificationDate(plistURL(root)), stamp)
        let writing = plistURL(root).deletingLastPathComponent().appendingPathComponent("default.plist.writing")
        try Data("partial".utf8).write(to: writing)
        await engine.close()
        let reloaded = try await makeEngine(root: root, transport: GateTransport(root: root), autoStart: false)
        expectEqual(await reloaded.record(id: id)?.status, .paused)
        await reloaded.close()
    }

    func testCorruptPlistIsRejectedAndLeftInPlace() async throws {
        let root = try makeRoot()
        let file = plistURL(root)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let junk = Data("not-a-plist".utf8)
        try junk.write(to: file)
        do {
            _ = try await makeEngine(root: root, transport: GateTransport(root: root))
            XCTFail("空损坏的记录文件应该拒绝打开")
        } catch {
            XCTAssertEqual(try Data(contentsOf: file), junk)
        }
        try Data().write(to: file)
        await XCTAssertThrowsErrorAsync(try await makeEngine(root: root, transport: GateTransport(root: root)))
    }

    func testStartupReconcile() async throws {
        let completedID = try PublicID.generate(url: "https://example.com/ok.bin", relativePath: "downloads/ok.bin", namespace: "default")
        let missingID = try PublicID.generate(url: "https://example.com/gone.bin", relativePath: "downloads/gone.bin", namespace: "default")
        let resumeID = try PublicID.generate(url: "https://example.com/resume.bin", relativePath: "downloads/resume.bin", namespace: "default")
        let freshID = try PublicID.generate(url: "https://example.com/fresh.bin", relativePath: "downloads/fresh.bin", namespace: "default")
        let liveID = try PublicID.generate(url: "https://example.com/live.bin", relativePath: "downloads/live.bin", namespace: "default")

        let root = try makeRoot()
        let ok = root.appendingPathComponent("downloads/ok.bin")
        try FileManager.default.createDirectory(at: ok.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: ok)
        let partial = root.appendingPathComponent(".fastdownload/partial/\(freshID).part")
        try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: partial)
        let resume = root.appendingPathComponent(".fastdownload/resume/\(resumeID).resume")
        try FileManager.default.createDirectory(at: resume.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("resume".utf8).write(to: resume)

        try writeCatalog(root: root, records: [
            recordDictionary(id: completedID, status: .completed, url: "https://example.com/ok.bin", path: "downloads/ok.bin", total: 5),
            recordDictionary(id: missingID, status: .completed, url: "https://example.com/gone.bin", path: "downloads/gone.bin", total: 5),
            recordDictionary(id: resumeID, status: .downloading, url: "https://example.com/resume.bin", path: "downloads/resume.bin", total: 9, committed: 4, resume: ".fastdownload/resume/\(resumeID).resume"),
            recordDictionary(id: freshID, status: .downloading, url: "https://example.com/fresh.bin", path: "downloads/fresh.bin", total: 9, committed: 4),
            recordDictionary(id: liveID, status: .downloading, url: "https://example.com/live.bin", path: "downloads/live.bin", total: 9, committed: 4),
        ])

        let held = GateTransport(root: root, inflight: [liveID])
        let engine = try await makeEngine(root: root, transport: held, autoStart: false)
        expectEqual(await engine.record(id: completedID)?.status, .completed)
        expectEqual(await engine.record(id: missingID)?.status, .queued)
        expectEqual(await engine.record(id: resumeID)?.status, .paused)
        expectEqual(await engine.record(id: freshID)?.status, .queued)
        expectEqual(await engine.record(id: freshID)?.downloadedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        expectEqual(await engine.record(id: liveID)?.status, .downloading)
        XCTAssertEqual(held.startCount(), 0)
        await engine.close()

        let restartRoot = try makeRoot()
        let restartResume = restartRoot.appendingPathComponent(".fastdownload/resume/\(resumeID).resume")
        try FileManager.default.createDirectory(at: restartResume.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("resume".utf8).write(to: restartResume)
        try writeCatalog(root: restartRoot, records: [
            recordDictionary(id: resumeID, status: .downloading, url: "https://example.com/resume.bin", path: "downloads/resume.bin", total: 9, committed: 4, resume: ".fastdownload/resume/\(resumeID).resume"),
        ])
        let transport = GateTransport(root: restartRoot)
        let restarted = try await makeEngine(root: restartRoot, transport: transport, autoStart: true)
        try await waitUntil { transport.startCount() == 1 }
        XCTAssertEqual(transport.starts().first?.resumeRelativePath, ".fastdownload/resume/\(resumeID).resume")
        expectNotEqual(await restarted.record(id: resumeID)?.downloadedBytes, 0)
        await restarted.close()
    }

    func testPauseAllGroupDeleteAndAwaitFinish() async throws {
        let root = try makeRoot()
        let transport = GateTransport(root: root)
        let clock = ManualClock()
        let engine = try await makeEngine(root: root, transport: transport, limit: 1, clock: clock)
        clock.advance(10)
        let first = try await engine.enqueue(try DownloadRequest(
            url: URL(string: "https://example.com/a.bin")!,
            relativePath: "downloads/a.bin",
            groupID: "alpha"
        ))
        clock.advance(10)
        let second = try await engine.enqueue(try DownloadRequest(
            url: URL(string: "https://example.com/b.bin")!,
            relativePath: "downloads/b.bin",
            groupID: "beta",
            downloadOnEnqueue: false
        ))
        clock.advance(10)
        let third = try await engine.enqueue(try DownloadRequest(
            url: URL(string: "https://example.com/c.bin")!,
            relativePath: "downloads/c.bin",
            groupID: "alpha"
        ))
        try await waitUntil { await engine.record(id: first)?.status == .downloading }
        expectEqual(await engine.record(id: second)?.status, .added)
        expectEqual(await engine.record(id: third)?.status, .queued)

        let idle = Task { await engine.awaitIdle() }
        try transport.succeed(first, root: root)
        try await waitUntil { await engine.record(id: third)?.status == .downloading }
        try transport.succeed(third, root: root)
        await idle.value
        expectEqual(await engine.record(id: first)?.status, .completed)
        expectEqual(await engine.record(id: third)?.status, .completed)
        expectFalse(await engine.hasActiveDownloads())

        await engine.pauseAll()
        expectEqual(await engine.record(id: second)?.status, .added)
        let again = try await engine.enqueue(try DownloadRequest(
            url: URL(string: "https://example.com/d.bin")!,
            relativePath: "downloads/d.bin",
            groupID: "alpha"
        ))
        try await waitUntil { await engine.record(id: again)?.status == .downloading }
        await engine.pauseAll()
        expectEqual(await engine.record(id: again)?.status, .paused)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".fastdownload/resume/\(again).resume").path))

        let target = root.appendingPathComponent("downloads/a.bin")
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        await engine.deleteGroup("alpha")
        expectEqual(await engine.record(id: first)?.status, .deleted)
        expectEqual(await engine.record(id: again)?.status, .deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        expectEqual(await engine.record(id: second)?.status, .added)
        let listed = await engine.records(statuses: [])
        XCTAssertEqual(listed.map(\.request.priority), listed.map(\.request.priority).sorted(by: >))
        await engine.close()
    }

    func testEnqueueIdentityAdapterAndUnknownPlistKeys() async throws {
        let root = try makeRoot()
        let transport = GateTransport(root: root)
        let engine = try await makeEngine(root: root, transport: transport, autoStart: false, adapters: [])
        let request = try DownloadRequest(
            url: URL(string: "https://example.com/a.m3u8")!,
            relativePath: "downloads/a.m3u8",
            priority: .low,
            tags: ["protocol": "hls"],
            enqueueAction: .doNotEnqueueIfExisting
        )
        let id = try await engine.enqueue(request)
        var changed = request
        changed.priority = .high
        let again = try await engine.enqueue(changed)
        XCTAssertEqual(again, id)
        expectEqual(await engine.record(id: id)?.request.priority, .low)
        expectEqual(await engine.record(id: id)?.adapterID, "file")
        expectEqual(await engine.record(id: id)?.request.tags["protocol"], "hls")
        await engine.delete(id: id)
        let revived = try await engine.enqueue(try DownloadRequest(
            url: URL(string: "https://example.com/a.m3u8")!,
            relativePath: "downloads/a.m3u8",
            tags: ["protocol": "hls"]
        ))
        XCTAssertEqual(revived, id)
        expectEqual(await engine.record(id: id)?.status, .queued)
        _ = try await engine.enqueue(try DownloadRequest(
            url: URL(string: "https://example.com/later.bin")!,
            relativePath: "downloads/later.bin",
            priority: .high
        ))
        let ordered = await engine.records(statuses: [])
        XCTAssertEqual(ordered.first?.request.priority, .high)
        XCTAssertEqual(ordered.last?.request.priority, .normal)
        await engine.close()

        let legacyRoot = try makeRoot()
        let legacyID = try PublicID.generate(url: "https://example.com/a.bin", relativePath: "downloads/a.bin", namespace: "default")
        try writeCatalog(
            root: legacyRoot,
            schemaVersion: 2,
            vendor: "keep",
            records: [recordDictionary(
                id: legacyID,
                status: .paused,
                url: "https://example.com/a.bin",
                path: "downloads/a.bin",
                adapterID: nil,
                future: "yes",
                adapterToken: "abc"
            )]
        )
        let legacy = try await makeEngine(root: legacyRoot, transport: GateTransport(root: legacyRoot), autoStart: false)
        expectEqual(await legacy.record(id: legacyID)?.adapterID, "file")
        await legacy.resume(id: legacyID)
        try await waitUntil { await legacy.record(id: legacyID)?.status == .queued }
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL(legacyRoot)), format: nil) as! [String: Any]
        XCTAssertEqual(plist["schemaVersion"] as? Int, 2)
        XCTAssertEqual(plist["vendor"] as? String, "keep")
        let records = plist["records"] as! [String: Any]
        let raw = records[legacyID] as! [String: Any]
        XCTAssertEqual(raw["future"] as? String, "yes")
        XCTAssertEqual(raw["adapterId"] as? String, "file")
        let adapterState = raw["adapterState"] as! [String: Any]
        XCTAssertEqual(adapterState["token"] as? String, "abc")
        await legacy.close()
    }

    func testSameDestinationCannotBeWrittenTwice() async throws {
        let root = try makeRoot()
        let transport = GateTransport(root: root)
        let clock = ManualClock()
        let engine = try await makeEngine(root: root, transport: transport, clock: clock)
        clock.advance(10)
        let first = try await engine.enqueue(request(url: "https://example.com/a.bin", path: "downloads/same.bin"))
        clock.advance(10)
        let second = try await engine.enqueue(request(url: "https://example.com/b.bin", path: "downloads/same.bin"))
        try await waitUntil { await engine.record(id: second)?.status == .failed }
        expectEqual(await engine.record(id: first)?.status, .downloading)
        expectEqual(await engine.record(id: second)?.error?.code, .unknown)
        XCTAssertEqual(transport.startCount(), 1)
        await engine.close()
    }

    func testFacadeListenerIsOnTheMainThread() async throws {
        let root = try makeRoot()
        let transport = GateTransport(root: root)
        let config = DownloaderConfig(
            namespace: "facade-\(UUID().uuidString)",
            root: root,
            transport: transport,
            network: ManualNetwork(.wifi),
            monitor: SilentMonitor()
        )
        let downloader = try await FastDownloader.create(config)
        let expectation = expectation(description: "主线程回调")
        let listener = MainThreadListener(expectation: expectation)
        downloader.addListener(listener)
        _ = try await downloader.tasks.enqueue(request(path: "downloads/a.bin"))
        await fulfillment(of: [expectation], timeout: 2)
        XCTAssertTrue(listener.onMain)
        let idle = Task { await downloader.query.awaitFinish() }
        await Task.yield()
        let id = await downloader.query.query().first?.id
        try transport.succeed(try XCTUnwrap(id), root: root)
        await idle.value
        expectEqual(await downloader.query.get(id: try XCTUnwrap(id))?.status, .completed)
        downloader.close()
    }
}

private final class ScriptedHTTPClient: HTTPClient, @unchecked Sendable {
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
        guard let step = nextStep(request) else { throw DownloadFailure.failed(.unknown) }
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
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
        continuation.onTermination = { _ in task.cancel() }
        return HTTPDownload(head: step.head, body: stream, cancel: { task.cancel() })
    }

    private func nextStep(_ request: EngineHTTPRequest) -> Step? {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(request)
        guard !steps.isEmpty else { return nil }
        return steps.removeFirst()
    }
}

private final class ThrowingHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private let error: Error
    private(set) var opens = 0

    init(error: Error) {
        self.error = error
    }

    func open(_ request: EngineHTTPRequest) async throws -> HTTPDownload {
        recordOpen()
        throw error
    }

    private func recordOpen() {
        lock.lock()
        opens += 1
        lock.unlock()
    }
}

private final class GateTransport: DownloadTransport, @unchecked Sendable {
    private let root: URL
    private let lock = NSLock()
    private var inflight: Set<String>
    private var jobs: [String: TransportJob] = [:]
    private var handler: (@Sendable (TransportEvent) -> Void)?

    init(root: URL, inflight: Set<String> = []) {
        self.root = root
        self.inflight = inflight
    }

    func setEventHandler(_ handler: @escaping @Sendable (TransportEvent) -> Void) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func prepare() async -> Set<String> {
        inflight
    }

    func start(_ job: TransportJob) {
        lock.lock()
        jobs[job.id] = job
        lock.unlock()
    }

    func requestStop(id: String) {
        let relative = ".fastdownload/resume/\(id).resume"
        let url = root.appendingPathComponent(relative)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("resume".utf8).write(to: url)
        lock.lock()
        let job = jobs[id]
        lock.unlock()
        guard let job else { return }
        emit(.stopped(id: id, generation: job.generation, resumeRelativePath: relative, downloadedBytes: 3))
    }

    func contentLength(url: URL, headers: [String: String]) async -> Int64 { -1 }
    func shutdown() {}

    func startCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return jobs.count
    }

    func starts() -> [TransportJob] {
        lock.lock()
        defer { lock.unlock() }
        return Array(jobs.values)
    }

    func emitProgress(_ id: String, bytes: Int64, total: Int64) {
        lock.lock()
        let job = jobs[id]
        lock.unlock()
        guard let job else { return }
        emit(.progress(id: id, generation: job.generation, downloadedBytes: bytes, totalBytes: total))
    }

    func succeed(_ id: String, root: URL, bytes: Data = Data("done".utf8)) throws {
        lock.lock()
        let job = jobs[id]
        lock.unlock()
        let file = root.appendingPathComponent(".fastdownload/partial/\(id).part")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file)
        guard let job else { return }
        emit(.finished(id: id, generation: job.generation, temporaryFile: file, totalBytes: Int64(bytes.count), headers: [:]))
    }

    private func emit(_ event: TransportEvent) {
        lock.lock()
        let handler = handler
        lock.unlock()
        handler?(event)
    }
}

private final class ManualNetwork: NetworkControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: NetworkSnapshot
    private var handler: (@Sendable (NetworkSnapshot) -> Void)?

    init(_ snapshot: NetworkSnapshot) {
        self.snapshot = snapshot
    }

    func prepare() async {}

    func current() -> NetworkSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    func observe(_ handler: @escaping @Sendable (NetworkSnapshot) -> Void) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func stop() {}

    func publish(_ snapshot: NetworkSnapshot) {
        lock.lock()
        self.snapshot = snapshot
        let handler = handler
        lock.unlock()
        handler?(snapshot)
    }
}

private final class ManualClock: DownloadClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: Int64

    init(_ now: Int64 = 1_000) {
        self.now = now
    }

    func nowMillis() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return now
    }

    func advance(_ millis: Int64) {
        lock.lock()
        now += millis
        lock.unlock()
    }
}

private final class SilentMonitor: DownloadMonitoring, @unchecked Sendable {
    func stateChanged(id: String, status: Status) {}
    func retried(id: String, attempts: Int, delayMillis: Int64, code: ErrorCode) {}
    func failed(id: String, code: ErrorCode) {}
    func persistenceFailed(_ message: String) {}
    func debug(_ message: String) {}
    func wroteRepository() {}
    func snapshot() -> MonitorSnapshot { MonitorSnapshot() }
    func setDebug(_ enabled: Bool) {}
}

private final class NoticeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var causes: [ResumeFailedCause] = []

    func add(_ notice: DownloadNotice) {
        guard case .resumeFailed(let cause) = notice.event else { return }
        lock.lock()
        causes.append(cause)
        lock.unlock()
    }

    func containsResumeFailure(_ cause: ResumeFailedCause) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return causes.contains(cause)
    }
}

private final class MainThreadListener: DownloadListener, @unchecked Sendable {
    private let expectation: XCTestExpectation
    private let lock = NSLock()
    private var reported = false
    private(set) var onMain = false

    init(expectation: XCTestExpectation) {
        self.expectation = expectation
    }

    func onQueued(_ record: DownloadRecord, waitingOnNetwork: Bool) {
        lock.lock()
        if reported {
            lock.unlock()
            return
        }
        reported = true
        onMain = Thread.isMainThread
        lock.unlock()
        expectation.fulfill()
    }
}

private func makeRoot() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeEngine(
    root: URL,
    transport: any DownloadTransport,
    limit: Int = 4,
    autoStart: Bool = true,
    network: any NetworkControlling = ManualNetwork(.wifi),
    global: NetworkType? = nil,
    adapters: [AnyResourceAdapter] = ResourceClaim.builtinAdapters(),
    clock: any DownloadClock = SystemDownloadClock(),
    onNotice: @escaping @Sendable (DownloadNotice) -> Void = { _ in }
) async throws -> DownloadEngine {
    try await DownloadEngine(
        namespace: "default",
        root: root,
        concurrentLimit: limit,
        autoStart: autoStart,
        globalNetwork: global,
        adapters: adapters,
        transport: transport,
        network: network,
        monitor: SilentMonitor(),
        clock: clock,
        onNotice: onNotice
    )
}

private func makeRangedEngine(
    root: URL,
    client: any HTTPClient,
    autoStart: Bool = true,
    onNotice: @escaping @Sendable (DownloadNotice) -> Void = { _ in }
) async throws -> DownloadEngine {
    try await makeEngine(
        root: root,
        transport: RangedHTTPTransport(root: root, client: client),
        autoStart: autoStart,
        onNotice: onNotice
    )
}

private func request(url: String = "https://example.com/a.bin", path: String) throws -> DownloadRequest {
    try DownloadRequest(url: URL(string: url)!, relativePath: path)
}

private func plistURL(_ root: URL) -> URL {
    root.appendingPathComponent(".fastdownload/default.plist")
}

private func modificationDate(_ url: URL) throws -> Date {
    try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
}

private func plistObject(_ root: URL) throws -> [String: Any] {
    try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL(root)), format: nil) as! [String: Any]
}

private func plistStatus(root: URL, id: String) throws -> Int {
    let records = try plistObject(root)["records"] as! [String: Any]
    let raw = records[id] as! [String: Any]
    return (raw["status"] as! NSNumber).intValue
}

private func plistKeys(root: URL, id: String) throws -> Set<String> {
    let records = try plistObject(root)["records"] as! [String: Any]
    let raw = records[id] as! [String: Any]
    return Set(raw.keys)
}

private func recordDictionary(
    id: String,
    status: Status,
    url: String,
    path: String,
    total: Int64 = -1,
    committed: Int64 = 0,
    resume: String? = nil,
    adapterID: String? = "file",
    future: String? = nil,
    adapterToken: String? = nil
) -> [String: Any] {
    var raw: [String: Any] = [
        "id": id,
        "status": status.rawValue,
        "createdAt": 1,
        "updatedAt": 1,
        "totalBytes": total,
        "committedBytes": committed,
        "request": [
            "url": url,
            "relativePath": path,
        ],
    ]
    if let adapterID {
        raw["adapterId"] = adapterID
    }
    if let resume {
        raw["resumeLocation"] = resume
    }
    if let future {
        raw["future"] = future
    }
    if let adapterToken {
        raw["adapterState"] = ["token": adapterToken]
    }
    return raw
}

private func writeCatalog(root: URL, schemaVersion: Int = 1, vendor: String? = nil, records: [[String: Any]]) throws {
    var entries: [String: Any] = [:]
    for record in records {
        entries[record["id"] as! String] = record
    }
    var rootObject: [String: Any] = [
        "schemaVersion": schemaVersion,
        "records": entries,
    ]
    if let vendor {
        rootObject["vendor"] = vendor
    }
    let data = try PropertyListSerialization.data(fromPropertyList: rootObject, format: .binary, options: 0)
    let file = plistURL(root)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: file)
}

private func waitUntil(
    timeout: Duration = .seconds(2),
    file: StaticString = #filePath,
    line: UInt = #line,
    _ predicate: () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let start = clock.now
    while await !predicate() {
        if start.duration(to: clock.now) > timeout {
            XCTFail("等待条件超时", file: file, line: line)
            return
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}

private func expectEqual<T: Equatable>(
    _ actual: T,
    _ expected: T,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertEqual(actual, expected, file: file, line: line)
}

private func expectNotEqual<T: Equatable>(
    _ actual: T,
    _ expected: T,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertNotEqual(actual, expected, file: file, line: line)
}

private func expectFalse(
    _ actual: Bool,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertFalse(actual, file: file, line: line)
}

private func XCTAssertThrowsErrorAsync(_ expression: @autoclosure () async throws -> some Any) async {
    do {
        _ = try await expression()
        XCTFail("应该抛出错误")
    } catch {}
}
