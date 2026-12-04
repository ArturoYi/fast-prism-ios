import FastDownload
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
final class DownloadSampleModel: ObservableObject {
    @Published var urlText = "https://www.apple.com/robots.txt"
    @Published var records: [DownloadRecord] = []
    @Published var message = ""
    private var downloader: FastDownloader?

    init() {
        let directory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FastDownload", isDirectory: true)
        Task { await prepare(directory) }
    }

    private func prepare(_ directory: URL) async {
        do {
            let created = try await FastDownloader.create(DownloaderConfig(namespace: "sample", root: directory))
            downloader = created
            created.addSnapshotListener { [weak self] records in
                Task { @MainActor in
                    self?.records = records
                }
            }
            await reload()
        } catch {
            message = "下载器没有准备好"
        }
    }

    func reload() async {
        guard let downloader else { return }
        records = await downloader.query.query()
    }

    func start() async {
        message = ""
        guard let downloader else {
            message = "正在准备"
            return
        }
        guard let url = URL(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            message = "地址无法解析"
            return
        }
        let name = url.lastPathComponent.isEmpty ? "download.bin" : url.lastPathComponent
        do {
            let request = try DownloadRequest(url: url, relativePath: "downloads/\(name)")
            _ = try await downloader.tasks.enqueue(request)
            await reload()
        } catch {
            message = "不能开始下载"
        }
    }
}

struct DownloadSampleView: View {
    @StateObject private var model = DownloadSampleModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("下载")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(Ink.text)
                Text("文件写在应用内部目录。")
                    .font(.system(size: 16))
                    .foregroundStyle(Ink.secondary)

                TextField("https://", text: $model.urlText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(16)
                    .background(Ink.card)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .foregroundStyle(Ink.text)
                    .tint(Ink.text)

                Button {
                    Task { await model.start() }
                } label: {
                    Text("开始下载")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Ink.buttonText)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(Ink.button)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                if !model.message.isEmpty {
                    Text(model.message)
                        .font(.system(size: 13))
                        .foregroundStyle(Ink.secondary)
                }

                if model.records.isEmpty {
                    Text("还没有任务")
                        .font(.system(size: 16))
                        .foregroundStyle(Ink.secondary)
                        .frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    ForEach(model.records) { record in
                        recordRow(record)
                    }
                }
            }
            .padding(16)
        }
        .background(Ink.background)
        .preferredColorScheme(.dark)
    }

    private func recordRow(_ record: DownloadRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(record.request.destination.relativePath)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Ink.text)
            Text("\(statusText(record.status))  \(byteText(record))")
                .font(.system(size: 13))
                .foregroundStyle(Ink.secondary)
            progressBar(record)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Ink.card)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Ink.line, lineWidth: 1)
        )
    }

    private func progressBar(_ record: DownloadRecord) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Rectangle().fill(Ink.line)
                Rectangle()
                    .fill(Ink.text)
                    .frame(width: proxy.size.width * fraction(record))
            }
        }
        .frame(height: 8)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func fraction(_ record: DownloadRecord) -> CGFloat {
        guard record.totalBytes > 0 else { return 0 }
        return CGFloat(record.downloadedBytes) / CGFloat(record.totalBytes)
    }

    private func statusText(_ status: Status) -> String {
        switch status {
        case .added: return "已登记"
        case .queued: return "排队"
        case .waitingNetwork: return "等待网络"
        case .downloading: return "下载中"
        case .paused: return "已暂停"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        case .removed: return "已移出"
        case .deleted: return "已删除"
        }
    }

    private func byteText(_ record: DownloadRecord) -> String {
        if record.totalBytes >= 0 {
            return "\(record.downloadedBytes)/\(record.totalBytes) 字节"
        }
        return "\(record.downloadedBytes) 字节"
    }
}
