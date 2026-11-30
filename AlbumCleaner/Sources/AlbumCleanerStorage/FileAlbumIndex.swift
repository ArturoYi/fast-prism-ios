import Foundation

/// 相册索引。第一版把快照写成 JSON，接口留成 `AlbumIndex`，以后可以换成 SQLite。
public actor FileAlbumIndex: AlbumIndex {
    private struct Snapshot: Codable {
        var assets: [MediaAsset]
        var groups: [DuplicateGroup]
    }

    private let fileURL: URL
    private var snapshot: Snapshot

    public init(fileURL: URL) throws {
        self.fileURL = fileURL
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? decoder.decode(Snapshot.self, from: data) {
            self.snapshot = decoded
        } else {
            self.snapshot = Snapshot(assets: [], groups: [])
        }
    }

    public func replace(assets: [MediaAsset], groups: [DuplicateGroup]) async throws {
        snapshot = Snapshot(assets: assets, groups: groups)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        try data.write(to: fileURL, options: .atomic)
    }

    public func assets() async -> [MediaAsset] {
        snapshot.assets
    }

    public func groups() async -> [DuplicateGroup] {
        snapshot.groups
    }
}
