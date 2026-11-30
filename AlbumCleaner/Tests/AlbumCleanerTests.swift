import AlbumCleaner
import AlbumCleanerStorage
import XCTest

actor MemoryIndex: AlbumIndex {
    private var storedAssets: [MediaAsset] = []
    private var storedGroups: [DuplicateGroup] = []

    func replace(assets: [MediaAsset], groups: [DuplicateGroup]) async throws {
        storedAssets = assets
        storedGroups = groups
    }

    func assets() async -> [MediaAsset] { storedAssets }

    func groups() async -> [DuplicateGroup] { storedGroups }
}

final class AlbumCleanerTests: XCTestCase {
    func testInitializeOnlyFromUninitialized() async throws {
        let cleaner = AlbumCleaner(index: MemoryIndex())
        try await cleaner.initialize()
        do {
            try await cleaner.initialize()
            XCTFail("重复初始化应该失败")
        } catch let error as CleanerError {
            XCTAssertEqual(error.code, .invalidState)
        } catch {
            XCTFail("意外错误 \(error)")
        }
    }

    func testScanRequiresReadyAndReleaseIsTerminal() async throws {
        let cleaner = AlbumCleaner(index: MemoryIndex())
        do {
            _ = try await cleaner.scan([])
            XCTFail("未初始化不能扫描")
        } catch let error as CleanerError {
            XCTAssertEqual(error.code, .invalidState)
        } catch {
            XCTFail("意外错误 \(error)")
        }
        try await cleaner.initialize()
        await cleaner.release()
        do {
            try await cleaner.initialize()
            XCTFail("释放后不能初始化")
        } catch let error as CleanerError {
            XCTAssertEqual(error.code, .released)
        } catch {
            XCTFail("意外错误 \(error)")
        }
    }

    func testScanGroupsExactDuplicates() async throws {
        let earlier = Date(timeIntervalSince1970: 10)
        let later = Date(timeIntervalSince1970: 20)
        let assets = [
            MediaAsset(id: "b", createdAt: later, pixelWidth: 10, pixelHeight: 10, mediaType: .image, fingerprint: "same"),
            MediaAsset(id: "a", createdAt: earlier, pixelWidth: 10, pixelHeight: 10, mediaType: .image, fingerprint: "same"),
            MediaAsset(id: "c", createdAt: earlier, pixelWidth: 10, pixelHeight: 10, mediaType: .image, fingerprint: nil),
        ]
        let cleaner = AlbumCleaner(index: MemoryIndex())
        try await cleaner.initialize()
        let summary = try await cleaner.scan(assets)
        XCTAssertEqual(summary.assetCount, 3)
        XCTAssertEqual(summary.groupCount, 1)
        let groups = await cleaner.groups()
        XCTAssertEqual(groups.first?.keepID, "a")
        XCTAssertEqual(groups.first?.memberIDs, ["a", "b"])
    }

    func testFileIndexRoundTrip() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("index.json")
        let index = try FileAlbumIndex(fileURL: file)
        let asset = MediaAsset(
            id: "p",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            pixelWidth: 100,
            pixelHeight: 80,
            mediaType: .image,
            fingerprint: "abc"
        )
        let group = DuplicateGroup(id: "abc", kind: .exactDuplicate, keepID: "p", memberIDs: ["p", "q"])
        try await index.replace(assets: [asset], groups: [group])
        let reloaded = try FileAlbumIndex(fileURL: file)
        let assets = await reloaded.assets()
        let groups = await reloaded.groups()
        XCTAssertEqual(assets.map(\.id), ["p"])
        XCTAssertEqual(groups, [group])
    }
}
