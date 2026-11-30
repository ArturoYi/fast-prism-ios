import Foundation

public enum CleanerState: String, Sendable, Equatable, Codable {
    case uninitialized
    case ready
    case scanning
    case released
}

public struct CleanerError: Error, Sendable, Equatable {
    public enum Code: Sendable, Equatable {
        case invalidState
        case released
    }

    public var code: Code
    public var message: String

    public init(code: Code, message: String) {
        self.code = code
        self.message = message
    }
}

public struct ScanSummary: Sendable, Equatable {
    public var assetCount: Int
    public var groupCount: Int

    public init(assetCount: Int, groupCount: Int) {
        self.assetCount = assetCount
        self.groupCount = groupCount
    }
}
