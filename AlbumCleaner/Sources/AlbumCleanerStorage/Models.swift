import Foundation

public enum MediaKind: String, Sendable, Codable, Equatable {
    case image
    case video
    case audio
}

/// 一条媒体记录。`fingerprint` 有值时，扫描可以用它做字节级去重。
public struct MediaAsset: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var createdAt: Date
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var mediaType: MediaKind
    public var fingerprint: String?

    public init(
        id: String,
        createdAt: Date,
        pixelWidth: Int,
        pixelHeight: Int,
        mediaType: MediaKind,
        fingerprint: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.mediaType = mediaType
        self.fingerprint = fingerprint
    }
}

public enum GroupKind: String, Sendable, Codable, Equatable {
    case exactDuplicate
}

/// 一组可清理的媒体。`keepID` 是建议留下的那条。
public struct DuplicateGroup: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var kind: GroupKind
    public var keepID: String
    public var memberIDs: [String]

    public init(id: String, kind: GroupKind, keepID: String, memberIDs: [String]) {
        self.id = id
        self.kind = kind
        self.keepID = keepID
        self.memberIDs = memberIDs
    }
}

public protocol AlbumIndex: Sendable {
    func replace(assets: [MediaAsset], groups: [DuplicateGroup]) async throws
    func assets() async -> [MediaAsset]
    func groups() async -> [DuplicateGroup]
}
