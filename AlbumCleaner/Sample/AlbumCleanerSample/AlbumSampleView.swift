import AlbumCleaner
import SwiftUI

private enum Ink {
    static let background = Color(red: 17 / 255, green: 17 / 255, blue: 17 / 255)
    static let card = Color(red: 28 / 255, green: 28 / 255, blue: 28 / 255)
    static let text = Color(red: 245 / 255, green: 245 / 255, blue: 245 / 255)
    static let secondary = Color(red: 163 / 255, green: 163 / 255, blue: 163 / 255)
    static let line = Color(red: 46 / 255, green: 46 / 255, blue: 46 / 255)
    static let button = Color(red: 245 / 255, green: 245 / 255, blue: 245 / 255)
    static let buttonText = Color(red: 17 / 255, green: 17 / 255, blue: 17 / 255)
}

@MainActor
final class AlbumSampleModel: ObservableObject {
    @Published var stateText = "未初始化"
    @Published var detail = "宿主自己申请读取权限。当前只读元数据，不删除照片。"
    private let cleaner: AlbumCleaner

    init() {
        let file = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlbumCleaner/index.json")
        cleaner = AlbumCleaner(index: try! FileAlbumIndex(fileURL: file))
    }

    func initialize() async {
        do {
            try await cleaner.initialize()
            await refresh()
        } catch {
            detail = "现在不能初始化"
        }
    }

    func scan() async {
        #if os(iOS)
        var allowed = PhotosMediaCatalog.isAuthorized
        if !allowed {
            allowed = await PhotosMediaCatalog.requestAccess()
        }
        guard allowed else {
            detail = "没有相册读取权限"
            return
        }
        do {
            let assets = try PhotosMediaCatalog.loadAssets()
            _ = try await cleaner.scan(assets)
            await refresh()
        } catch {
            detail = "扫描没有开始"
        }
        #endif
    }

    func release() async {
        await cleaner.release()
        await refresh()
    }

    private func refresh() async {
        let state = await cleaner.state
        switch state {
        case .uninitialized: stateText = "未初始化"
        case .ready: stateText = "就绪"
        case .scanning: stateText = "扫描中"
        case .released: stateText = "已释放"
        }
        if let summary = await cleaner.lastSummary {
            detail = "\(summary.assetCount) 条媒体，\(summary.groupCount) 组重复"
        }
    }
}

struct AlbumSampleView: View {
    @StateObject private var model = AlbumSampleModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("相册")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(Ink.text)
                Text(model.stateText)
                    .font(.system(size: 40, weight: .bold))
                    .foregroundStyle(Ink.text)
                Text(model.detail)
                    .font(.system(size: 16))
                    .foregroundStyle(Ink.secondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Ink.card)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Ink.line, lineWidth: 1)
                    )

                action("初始化") { await model.initialize() }
                action("扫描") { await model.scan() }
                action("释放") { await model.release() }
            }
            .padding(16)
        }
        .background(Ink.background)
        .preferredColorScheme(.dark)
    }

    private func action(_ title: String, perform: @escaping () async -> Void) -> some View {
        Button {
            Task { await perform() }
        } label: {
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Ink.buttonText)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(Ink.button)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}
