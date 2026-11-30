import AlbumCleanerScan
import AlbumCleanerStorage

@_exported import AlbumCleanerScan
@_exported import AlbumCleanerStorage

/// 相册清理入口。没有界面，也不联网。宿主自己申请读取权限。
public actor AlbumCleaner {
    public private(set) var state: CleanerState = .uninitialized
    public private(set) var lastSummary: ScanSummary?
    private let index: any AlbumIndex

    public init(index: any AlbumIndex) {
        self.index = index
    }

    public func initialize() throws {
        switch state {
        case .released:
            throw CleanerError(code: .released, message: "已经释放，不能再初始化")
        case .uninitialized:
            state = .ready
        case .ready, .scanning:
            throw CleanerError(code: .invalidState, message: "不能再 initialize()")
        }
    }

    public func release() {
        state = .released
    }

    /// 用调用方给的媒体列表刷新索引，并按指纹分组。
    @discardableResult
    public func scan(_ assets: [MediaAsset]) async throws -> ScanSummary {
        guard state != .released else {
            throw CleanerError(code: .released, message: "已经释放")
        }
        guard state == .ready else {
            throw CleanerError(code: .invalidState, message: "不能开始扫描")
        }
        state = .scanning
        let groups = Dedup.exactGroups(assets)
        do {
            try await index.replace(assets: assets, groups: groups)
        } catch {
            if state == .scanning {
                state = .ready
            }
            throw error
        }
        let summary = ScanSummary(assetCount: assets.count, groupCount: groups.count)
        if state == .scanning {
            state = .ready
            lastSummary = summary
        }
        return summary
    }

    public func assets() async -> [MediaAsset] {
        await index.assets()
    }

    public func groups() async -> [DuplicateGroup] {
        await index.groups()
    }
}
