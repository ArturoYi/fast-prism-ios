import CryptoKit
import Foundation

/// 由地址、相对路径和命名空间生成稳定的任务标识。同一组输入永远得到同一个 32 位十六进制字符串。
public enum PublicID {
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
}
