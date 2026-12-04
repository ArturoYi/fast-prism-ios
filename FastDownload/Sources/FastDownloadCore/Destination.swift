import Foundation

/// 根目录下的相对路径。分隔符可以是 `/` 或 `\`，解析后必须留在根目录里。
public struct Destination: Sendable, Equatable, Hashable {
    /// 调用方传入的相对路径，保留原来的分隔符。
    public var relativePath: String

    /// 校验相对路径。空段、`.`、`..`、绝对路径和空字节都会被拒绝。
    /// - Parameter relativePath: 使用 `/` 或 `\` 分隔的相对路径。
    /// - Throws: 路径会离开根目录，或某一段超过 255 个字符。
    public init(_ relativePath: String) throws {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DownloadFailure.invalidArgument("相对路径不能为空")
        }
        guard !relativePath.hasPrefix("/"), !relativePath.hasPrefix("\\") else {
            throw DownloadFailure.invalidArgument("相对路径不能以分隔符开头")
        }
        guard !relativePath.contains("\0") else {
            throw DownloadFailure.invalidArgument("相对路径不能包含空字节")
        }
        let parts = relativePath.split(omittingEmptySubsequences: false) { $0 == "/" || $0 == "\\" }
        guard !parts.isEmpty else {
            throw DownloadFailure.invalidArgument("相对路径不能为空")
        }
        for part in parts {
            guard !part.isEmpty, part != ".", part != ".." else {
                throw DownloadFailure.invalidArgument("相对路径不能包含空段、. 或 ..")
            }
            guard part.count <= 255 else {
                throw DownloadFailure.invalidArgument("路径段不能超过 255 个字符")
            }
        }
        self.relativePath = relativePath
    }

    /// 选出一个尚未被占用的相对路径。占用时在最后一个扩展名之前插入 ` (1)`。
    public func nextFree(isTaken: (String) -> Bool) throws -> Destination {
        if !isTaken(relativePath) {
            return self
        }
        let parts = relativePath.split(omittingEmptySubsequences: false) { $0 == "/" || $0 == "\\" }.map(String.init)
        let fileName = parts.last ?? relativePath
        let parent = parts.dropLast().joined(separator: "/")
        let dot = fileName.lastIndex(of: ".")
        let stem: String
        let extensionText: String
        if let dot, dot != fileName.startIndex {
            stem = String(fileName[..<dot])
            extensionText = String(fileName[dot...])
        } else {
            stem = fileName
            extensionText = ""
        }
        for index in 1...10_000 {
            let candidateName = "\(stem) (\(index))\(extensionText)"
            let relative = parent.isEmpty ? candidateName : "\(parent)/\(candidateName)"
            if !isTaken(relative) {
                return try Destination(relative)
            }
        }
        throw DownloadFailure.invalidArgument("没有可用的文件名")
    }

    /// 把相对路径解析到根目录之内。指向根外的符号链接会被拒绝。
    public func resolve(inside root: URL) throws -> URL {
        let fileManager = FileManager.default
        let rootURL = root.standardizedFileURL.resolvingSymlinksInPath()
        var current = rootURL
        let parts = relativePath.split(omittingEmptySubsequences: false) { $0 == "/" || $0 == "\\" }.map(String.init)
        for (index, part) in parts.enumerated() {
            current = current.appendingPathComponent(part, isDirectory: index < parts.count - 1)
            if fileManager.fileExists(atPath: current.path) {
                let resolved = current.resolvingSymlinksInPath()
                guard Self.contains(resolved, root: rootURL) else {
                    throw DownloadFailure.failed(.securityPathTraversal)
                }
                current = resolved
            }
        }
        guard Self.contains(current, root: rootURL) else {
            throw DownloadFailure.failed(.securityPathTraversal)
        }
        return current
    }

    private static func contains(_ url: URL, root: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return path.hasPrefix(prefix)
    }
}
