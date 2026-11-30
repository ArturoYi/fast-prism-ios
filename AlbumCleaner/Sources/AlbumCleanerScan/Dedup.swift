import Foundation
import AlbumCleanerStorage

/// 按指纹把完全相同的媒体分成一组，留下创建时间最早的那条。
public enum Dedup {
    public static func exactGroups(_ assets: [MediaAsset]) -> [DuplicateGroup] {
        let keyed = Dictionary(grouping: assets) { asset -> String? in
            guard let fingerprint = asset.fingerprint, !fingerprint.isEmpty else { return nil }
            return fingerprint
        }
        return keyed.compactMap { fingerprint, members in
            guard let fingerprint, members.count > 1 else { return nil }
            let sorted = members.sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id < rhs.id
            }
            return DuplicateGroup(
                id: fingerprint,
                kind: .exactDuplicate,
                keepID: sorted[0].id,
                memberIDs: sorted.map(\.id)
            )
        }
        .sorted { $0.id < $1.id }
    }
}
