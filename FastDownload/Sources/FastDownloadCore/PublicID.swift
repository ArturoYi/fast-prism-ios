import CryptoKit
import Foundation

/// 由地址、相对路径和命名空间生成稳定的任务标识。路径不展开成绝对路径。
public enum PublicID {
    /// 用地址原文、相对路径和命名空间做 SHA-256，取前 16 字节的十六进制。
    /// - Parameters:
    ///   - url: 参与标识的地址文本，不重新编码。
    ///   - relativePath: 根目录下的相对路径，不展开成绝对路径。
    ///   - namespace: 下载器命名空间。
    /// - Returns: 32 位十六进制标识。
    /// - Throws: 地址或命名空间为空。
    public static func generate(url: String, relativePath: String, namespace: String) throws -> String {
        guard !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DownloadFailure.invalidArgument("url 不能为空")
        }
        guard !namespace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DownloadFailure.invalidArgument("namespace 不能为空")
        }
        let payload = "\(url)|\(relativePath)|\(namespace)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// 用目标的相对路径生成同一套标识。
    /// - Parameters:
    ///   - url: 参与标识的地址文本。
    ///   - destination: 提供相对路径。
    ///   - namespace: 下载器命名空间。
    /// - Throws: 地址或命名空间为空。
    public static func generate(url: String, destination: Destination, namespace: String) throws -> String {
        try generate(url: url, relativePath: destination.relativePath, namespace: namespace)
    }
}
