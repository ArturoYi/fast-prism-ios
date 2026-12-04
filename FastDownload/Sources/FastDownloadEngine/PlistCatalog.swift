import Foundation
import FastDownloadCore

/// 每个命名空间一份二进制 plist。未知键和适配器私有字典原样保留。
final class PlistCatalog {
    let fileURL: URL
    private let root: NSMutableDictionary
    private let records: NSMutableDictionary

    /// 打开或创建该命名空间的二进制 plist。已有文件必须能读成字典。
    /// - Parameter fileURL: 记录文件路径。父目录不存在时会创建。
    /// - Throws: 文件是空的，或内容不是字典。
    init(fileURL: URL) throws {
        self.fileURL = fileURL
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let data = try Data(contentsOf: fileURL)
            guard !data.isEmpty else {
                throw DownloadFailure.invalidArgument("记录文件是空的")
            }
            var format = PropertyListSerialization.PropertyListFormat.binary
            let object: Any
            do {
                object = try PropertyListSerialization.propertyList(
                    from: data,
                    options: [.mutableContainersAndLeaves],
                    format: &format
                )
            } catch {
                throw DownloadFailure.invalidArgument("记录文件无法读取")
            }
            guard let root = object as? NSMutableDictionary else {
                throw DownloadFailure.invalidArgument("记录文件无法读取")
            }
            self.root = root
            if root["schemaVersion"] == nil {
                root["schemaVersion"] = NSNumber(value: 1)
            }
            if let existing = root["records"] as? NSMutableDictionary {
                records = existing
            } else if let existing = root["records"] as? NSDictionary {
                let copy = existing.mutableCopy() as! NSMutableDictionary
                root["records"] = copy
                records = copy
            } else {
                let created = NSMutableDictionary()
                root["records"] = created
                records = created
            }
        } else {
            let records = NSMutableDictionary()
            let root = NSMutableDictionary()
            root["schemaVersion"] = NSNumber(value: 1)
            root["records"] = records
            self.root = root
            self.records = records
        }
    }

    /// 读出能还原的记录。损坏的条目跳过。
    func decodeAll() -> [DownloadRecord] {
        records.allKeys.compactMap { key in
            guard let id = key as? String, let raw = dictionary(records[id]) else { return nil }
            return RecordCoding.decode(raw)
        }
    }

    /// 把这条记录合并进内存字典，尚未落盘。
    /// - Parameter record: 要写入的快照。速度和剩余时间不在其中。
    func apply(_ record: DownloadRecord) {
        let raw = mutableRecord(record.id)
        RecordCoding.apply(record, to: raw)
    }

    /// 先写同目录临时文件，再替换正式文件。失败时正式文件保持上一份。
    func flush() throws {
        let data: Data
        do {
            data = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        } catch {
            throw DownloadFailure.failed(.writeIOError)
        }
        let temporary = fileURL.deletingLastPathComponent().appendingPathComponent(fileURL.lastPathComponent + ".writing")
        do {
            try data.write(to: temporary, options: .atomic)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: fileURL)
            }
        } catch {
            StorageLayout.remove(temporary)
            throw DownloadFailure.failed(.writeIOError)
        }
    }

    private func mutableRecord(_ id: String) -> NSMutableDictionary {
        if let existing = records[id] as? NSMutableDictionary {
            return existing
        }
        if let existing = records[id] as? NSDictionary, let copy = existing.mutableCopy() as? NSMutableDictionary {
            records[id] = copy
            return copy
        }
        let created = NSMutableDictionary()
        records[id] = created
        return created
    }

    private func dictionary(_ value: Any?) -> NSDictionary? {
        value as? NSDictionary
    }
}

/// 把 `DownloadRecord` 写进 plist 字典。读不出来的记录跳过。
enum RecordCoding {
    static func decode(_ raw: NSDictionary) -> DownloadRecord? {
        guard let request = decodeRequest(raw["request"]) else { return nil }
        let id = string(raw["id"]) ?? ""
        guard !id.isEmpty else { return nil }
        let createdAt = max(int(raw["createdAt"]) ?? 0, 0)
        var updatedAt = int(raw["updatedAt"]) ?? createdAt
        if updatedAt < createdAt {
            updatedAt = createdAt
        }
        let status = Status(rawValue: Int(int(raw["status"]) ?? 0)) ?? .added
        let adapter = string(raw["adapterId"]).flatMap { $0.isEmpty ? nil : $0 } ?? Defaults.fileAdapterID
        let total = int(raw["totalBytes"]) ?? -1
        let committed = max(int(raw["committedBytes"]) ?? 0, 0)
        let attempts = Int(max(int(raw["retryAttempts"]) ?? 0, 0))
        let integrity = string(raw["integrity"]).flatMap(IntegritySpec.decode)
        var decodedRequest = request
        if decodedRequest.integrity == nil {
            decodedRequest.integrity = integrity
        }
        let error = decodeError(raw, traceID: id)
        let adapterState = (raw["adapterState"] as? [String: Any]).flatMap { value -> [String: PlistValue]? in
            guard case .dictionary(let entries)? = PlistValue.decode(value) else { return nil }
            return entries
        } ?? [:]
        return try? DownloadRecord(
            id: id,
            request: decodedRequest,
            adapterID: adapter,
            status: status,
            createdAt: createdAt,
            updatedAt: updatedAt,
            totalBytes: total >= -1 ? total : -1,
            downloadedBytes: committed,
            committedBytes: committed,
            error: error,
            retryAttempts: attempts,
            resumeLocation: string(raw["resumeLocation"]),
            contentMD5: string(raw["contentMD5"]),
            adapterState: adapterState
        )
    }

    static func apply(_ record: DownloadRecord, to raw: NSMutableDictionary) {
        raw["id"] = record.id
        raw["adapterId"] = record.adapterID
        raw["status"] = NSNumber(value: record.status.rawValue)
        raw["createdAt"] = NSNumber(value: record.createdAt)
        raw["updatedAt"] = NSNumber(value: record.updatedAt)
        raw["totalBytes"] = NSNumber(value: record.totalBytes)
        raw["committedBytes"] = NSNumber(value: record.committedBytes)
        raw["retryAttempts"] = NSNumber(value: record.retryAttempts)
        if let integrity = record.request.integrity {
            raw["integrity"] = integrity.encoded
        } else {
            raw.removeObject(forKey: "integrity")
        }
        if let resume = record.resumeLocation {
            raw["resumeLocation"] = resume
        } else {
            raw.removeObject(forKey: "resumeLocation")
        }
        if let contentMD5 = record.contentMD5 {
            raw["contentMD5"] = contentMD5
        } else {
            raw.removeObject(forKey: "contentMD5")
        }
        if let error = record.error {
            raw["errorCode"] = NSNumber(value: error.code.rawValue)
            raw["errorMessage"] = error.message
            raw["errorRetryable"] = NSNumber(value: error.retryable)
            if let httpCode = error.httpCode {
                raw["errorHTTP"] = NSNumber(value: httpCode)
            } else {
                raw.removeObject(forKey: "errorHTTP")
            }
            if let cause = error.resumeFailedCause {
                raw["resumeFailedCause"] = cause.rawValue
            } else {
                raw.removeObject(forKey: "resumeFailedCause")
            }
        } else {
            raw.removeObject(forKey: "errorCode")
            raw.removeObject(forKey: "errorMessage")
            raw.removeObject(forKey: "errorRetryable")
            raw.removeObject(forKey: "errorHTTP")
            raw.removeObject(forKey: "resumeFailedCause")
        }
        let request = mutableDictionary(raw["request"]) ?? NSMutableDictionary()
        apply(record.request, to: request)
        raw["request"] = request
    }

    private static func apply(_ request: DownloadRequest, to raw: NSMutableDictionary) {
        raw["url"] = request.urlText
        raw["relativePath"] = request.destination.relativePath
        raw["headers"] = request.headers as NSDictionary
        raw["priority"] = NSNumber(value: request.priority.rawValue)
        raw["groupId"] = request.groupID
        raw["tags"] = request.tags as NSDictionary
        raw["networkType"] = request.networkType.rawValue
        raw["enqueueAction"] = request.enqueueAction.rawValue
        raw["bufferSize"] = NSNumber(value: request.bufferSize)
        raw["downloadOnEnqueue"] = NSNumber(value: request.downloadOnEnqueue)
        raw["extras"] = request.extras as NSDictionary
        if let connectionCount = request.connectionCount {
            raw["connectionCount"] = NSNumber(value: connectionCount)
        } else {
            raw.removeObject(forKey: "connectionCount")
        }
        if let interval = request.progressIntervalMillis {
            raw["progressIntervalMs"] = NSNumber(value: interval)
        } else {
            raw.removeObject(forKey: "progressIntervalMs")
        }
        if let speed = request.speedLimit {
            raw["speedLimit"] = NSNumber(value: speed)
        } else {
            raw.removeObject(forKey: "speedLimit")
        }
        if let output = request.outputURI {
            raw["outputUri"] = output
        } else {
            raw.removeObject(forKey: "outputUri")
        }
        let retry = mutableDictionary(raw["retry"]) ?? NSMutableDictionary()
        let policy = request.retryPolicy
        retry["maxAttempts"] = NSNumber(value: policy.maxAttempts)
        retry["initialDelayMs"] = NSNumber(value: policy.initialDelayMillis)
        retry["multiplier"] = NSNumber(value: policy.multiplier)
        retry["maxDelayMs"] = NSNumber(value: policy.maxDelayMillis)
        retry["jitter"] = NSNumber(value: policy.jitter)
        retry["retryOnNetworkGain"] = NSNumber(value: policy.retryOnNetworkGain)
        retry["codes"] = policy.retryableCodes.map(\.rawValue).sorted() as NSArray
        raw["retry"] = retry
    }

    private static func decodeRequest(_ value: Any?) -> DownloadRequest? {
        guard let raw = value as? NSDictionary else { return nil }
        guard let urlText = string(raw["url"]), let url = URL(string: urlText) else { return nil }
        guard let relative = string(raw["relativePath"]), let destination = try? Destination(relative) else { return nil }
        let headers = stringMap(raw["headers"])
        let tags = stringMap(raw["tags"])
        let extras = stringMap(raw["extras"])
        let priority = Priority(rawValue: Int(int(raw["priority"]) ?? 0)) ?? .normal
        let network = NetworkType(rawValue: string(raw["networkType"]) ?? "") ?? .all
        let action = EnqueueAction(rawValue: string(raw["enqueueAction"]) ?? "") ?? .updateAccordingly
        let connection = int(raw["connectionCount"]).map(Int.init).flatMap { (1...8).contains($0) ? $0 : nil }
        let buffer = Int(int(raw["bufferSize"]) ?? Int64(Defaults.bufferSize))
        let interval = int(raw["progressIntervalMs"]).flatMap { $0 >= 0 ? $0 : nil }
        let speed = int(raw["speedLimit"]).flatMap { $0 > 0 ? $0 : nil }
        let integrity = string(raw["integrity"]).flatMap(IntegritySpec.decode)
        let retry = decodeRetry(raw["retry"])
        return try? DownloadRequest(
            url: url,
            destination: destination,
            headers: headers,
            priority: priority,
            groupID: string(raw["groupId"]) ?? Defaults.group,
            tags: tags,
            networkType: network,
            enqueueAction: action,
            connectionCount: connection,
            bufferSize: max(buffer, 1),
            progressIntervalMillis: interval,
            speedLimit: speed,
            integrity: integrity,
            retryPolicy: retry,
            downloadOnEnqueue: bool(raw["downloadOnEnqueue"]) ?? true,
            extras: extras,
            outputURI: string(raw["outputUri"]),
            urlText: urlText
        )
    }

    private static func decodeRetry(_ value: Any?) -> RetryPolicy? {
        guard let raw = value as? NSDictionary else { return nil }
        let codes = (raw["codes"] as? [Any])?.compactMap { item -> ErrorCode? in
            guard let number = int(item) else { return nil }
            return ErrorCode(rawValue: Int(number))
        }
        return try? RetryPolicy(
            maxAttempts: Int(int(raw["maxAttempts"]) ?? Int64(Defaults.maxRetryAttempts)),
            initialDelayMillis: int(raw["initialDelayMs"]) ?? Defaults.retryInitialDelayMillis,
            multiplier: double(raw["multiplier"]) ?? Defaults.retryMultiplier,
            maxDelayMillis: int(raw["maxDelayMs"]) ?? Defaults.retryMaxDelayMillis,
            jitter: double(raw["jitter"]) ?? Defaults.retryJitter,
            retryOnNetworkGain: bool(raw["retryOnNetworkGain"]) ?? Defaults.retryOnNetworkGain,
            retryableCodes: codes.map(Set.init) ?? Defaults.retryableCodes
        )
    }

    private static func decodeError(_ raw: NSDictionary, traceID: String) -> DownloadError? {
        guard let codeValue = int(raw["errorCode"]), let code = ErrorCode(rawValue: Int(codeValue)) else {
            return nil
        }
        let cause = string(raw["resumeFailedCause"]).flatMap(ResumeFailedCause.init(rawValue:))
        return try? DownloadError(
            code: code,
            message: string(raw["errorMessage"]) ?? "下载失败",
            traceID: traceID,
            httpCode: int(raw["errorHTTP"]).map(Int.init),
            resumeFailedCause: cause,
            retryable: bool(raw["errorRetryable"])
        )
    }

    private static func mutableDictionary(_ value: Any?) -> NSMutableDictionary? {
        if let dictionary = value as? NSMutableDictionary {
            return dictionary
        }
        if let dictionary = value as? NSDictionary {
            return dictionary.mutableCopy() as? NSMutableDictionary
        }
        return nil
    }

    private static func stringMap(_ value: Any?) -> [String: String] {
        guard let raw = value as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (key, item) in raw {
            if let text = item as? String {
                result[key] = text
            }
        }
        return result
    }

    private static func string(_ value: Any?) -> String? {
        value as? String
    }

    private static func int(_ value: Any?) -> Int64? {
        (value as? NSNumber)?.int64Value
    }

    private static func double(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    private static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber else { return nil }
        return number.boolValue
    }
}
