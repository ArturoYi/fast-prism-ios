import Foundation
import FastDownloadCore

/// 把相对路径限制在下载根目录里，并给出正式文件和未完成文件的位置。
struct DownloadPaths {
    let root: URL

    init(root: URL) throws {
        let standardized = root.standardizedFileURL
        try FileManager.default.createDirectory(at: standardized, withIntermediateDirectories: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw DownloadFailure.failed(.fileNotCreated)
        }
        self.root = standardized
    }

    func fileURL(_ relativePath: String) throws -> URL {
        try resolve(relativePath)
    }

    func partialURL(_ relativePath: String) throws -> URL {
        try resolve(relativePath + ".partial")
    }

    private func resolve(_ relativePath: String) throws -> URL {
        try DownloadRequest.validate(relativePath: relativePath)
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let target = root.appendingPathComponent(relativePath).standardizedFileURL
        guard target.path == root.path || target.path.hasPrefix(rootPath) else {
            throw DownloadFailure.failed(.securityPathTraversal)
        }
        return target
    }
}

enum DownloadIO {
    static func fileSize(_ url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            return 0
        }
        return size.int64Value
    }

    static func append(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                    throw DownloadFailure.failed(.fileNotCreated)
                }
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch let failure as DownloadFailure {
            throw failure
        } catch {
            throw DownloadFailure.failed(.writeIOError)
        }
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    static func replace(_ source: URL, withDestination destination: URL) throws {
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            throw DownloadFailure.failed(.writeIOError)
        }
    }
}
