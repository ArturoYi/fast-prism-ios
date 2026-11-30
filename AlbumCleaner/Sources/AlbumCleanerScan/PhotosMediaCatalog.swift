#if os(iOS)
import Photos
#endif
import AlbumCleanerStorage

public enum CatalogError: Error, Sendable, Equatable {
    case permissionDenied
}

/// 从系统相册读取元数据。不计算哈希，也不删除照片。
public enum PhotosMediaCatalog {
    #if os(iOS)
    public static var isAuthorized: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    public static func requestAccess() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return status == .authorized || status == .limited
    }

    public static func loadAssets() throws -> [MediaAsset] {
        guard isAuthorized else { throw CatalogError.permissionDenied }
        let result = PHAsset.fetchAssets(with: nil)
        var assets: [MediaAsset] = []
        assets.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in
            let kind: MediaKind
            switch asset.mediaType {
            case .video:
                kind = .video
            case .audio:
                kind = .audio
            default:
                kind = .image
            }
            assets.append(
                MediaAsset(
                    id: asset.localIdentifier,
                    createdAt: asset.creationDate ?? .distantPast,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight,
                    mediaType: kind
                )
            )
        }
        return assets
    }
    #endif
}
