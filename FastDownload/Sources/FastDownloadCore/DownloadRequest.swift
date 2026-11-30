import Foundation

/// 创建一条下载任务所需的参数。地址只允许 http 和 https，目标必须是根目录下的相对路径。
public struct DownloadRequest: Sendable, Equatable {
    public var url: URL
    public var relativePath: String
    public var headers: [String: String]
    public var groupID: String
    public var downloadOnEnqueue: Bool

    public init(
        url: URL,
        relativePath: String,
        headers: [String: String] = [:],
        groupID: String = "default",
        downloadOnEnqueue: Bool = true
    ) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw DownloadFailure.invalidArgument("地址只允许 http 和 https")
        }
        guard url.user == nil, url.password == nil else {
            throw DownloadFailure.invalidArgument("地址不能带用户信息")
        }
        guard url.host != nil else {
            throw DownloadFailure.invalidArgument("地址缺少主机")
        }
        try Self.validate(relativePath: relativePath)
        try Self.validate(headers: headers)
        guard !groupID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DownloadFailure.invalidArgument("groupID 不能为空")
        }
        self.url = url
        self.relativePath = relativePath
        self.headers = headers
        self.groupID = groupID
        self.downloadOnEnqueue = downloadOnEnqueue
    }

    public static func validate(relativePath: String) throws {
        guard !relativePath.isEmpty else {
            throw DownloadFailure.invalidArgument("相对路径不能为空")
        }
        guard !relativePath.hasPrefix("/"), !relativePath.contains("\\") else {
            throw DownloadFailure.invalidArgument("相对路径必须留在下载根目录里")
        }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ $0 != "." && $0 != ".." && !$0.isEmpty }) else {
            throw DownloadFailure.invalidArgument("相对路径不能包含空段或 ..")
        }
    }

    private static let reservedHeaders: Set<String> = ["range", "if-match", "if-range", "host"]

    static func validate(headers: [String: String]) throws {
        for (name, value) in headers {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DownloadFailure.invalidArgument("请求头名字不能为空")
            }
            guard !trimmed.contains("\r"), !trimmed.contains("\n"),
                  !value.contains("\r"), !value.contains("\n") else {
                throw DownloadFailure.invalidArgument("请求头不能包含换行")
            }
            guard !reservedHeaders.contains(trimmed.lowercased()) else {
                throw DownloadFailure.invalidArgument("\(trimmed) 由引擎填写")
            }
        }
    }
}
