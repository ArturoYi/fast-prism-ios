import Foundation
import Network
import os
import FastDownloadCore

/// 把状态、重试和落盘失败写到统一日志，并累计计数。
public final class LoggingMonitor: DownloadMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private let logger = Logger(subsystem: "fastdownload", category: "engine")
    private var debugEnabled: Bool
    private var writes = 0
    private var retries: [ErrorCode: Int] = [:]
    private var errors: [ErrorCode: Int] = [:]
    private var persistenceFailures = 0

    /// 创建日志监视器。
    /// - Parameter debug: 为真时输出调试记录。
    public init(debug: Bool) {
        debugEnabled = debug
    }

    public func stateChanged(id: String, status: Status) {
        logger.info("stage=STATE id=\(id, privacy: .public) status=\(String(describing: status), privacy: .public)")
    }

    public func retried(id: String, attempts: Int, delayMillis: Int64, code: ErrorCode) {
        lock.lock()
        retries[code, default: 0] += 1
        lock.unlock()
        logger.warning("stage=RETRY id=\(id, privacy: .public) attempt=\(attempts) delayMs=\(delayMillis) code=\(code.rawValue)")
    }

    public func failed(id: String, code: ErrorCode) {
        lock.lock()
        errors[code, default: 0] += 1
        lock.unlock()
        logger.error("stage=TERMINAL id=\(id, privacy: .public) code=\(code.rawValue)")
    }

    public func persistenceFailed(_ message: String) {
        lock.lock()
        persistenceFailures += 1
        lock.unlock()
        logger.error("stage=PERSIST \(message, privacy: .public)")
    }

    public func debug(_ message: String) {
        lock.lock()
        let enabled = debugEnabled
        lock.unlock()
        guard enabled else { return }
        logger.debug("\(message, privacy: .public)")
    }

    public func wroteRepository() {
        lock.lock()
        writes += 1
        lock.unlock()
    }

    public func snapshot() -> MonitorSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return MonitorSnapshot(
            repositoryWrites: writes,
            retryCounts: retries,
            errorCounts: errors,
            persistenceFailures: persistenceFailures
        )
    }

    public func setDebug(_ enabled: Bool) {
        lock.lock()
        debugEnabled = enabled
        lock.unlock()
    }
}

/// 用 `NWPathMonitor` 提供网络快照。首次路径到达前最多等 0.3 秒。
public final class SystemNetworkGate: NetworkControlling, @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "fastdownload.network")
    private let lock = NSLock()
    private var snapshot = NetworkSnapshot.wifi
    private var handler: (@Sendable (NetworkSnapshot) -> Void)?
    private var waiter: CheckedContinuation<Void, Never>?
    private var ready = false

    public init() {}

    public func prepare() async {
        monitor.pathUpdateHandler = { [weak self] path in
            self?.receive(path)
        }
        monitor.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.finishWaiting()
        }
        await withCheckedContinuation { continuation in
            lock.lock()
            if ready {
                lock.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    private func finishWaiting() {
        lock.lock()
        let continuation = waiter
        waiter = nil
        ready = true
        lock.unlock()
        continuation?.resume()
    }

    public func current() -> NetworkSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    public func observe(_ handler: @escaping @Sendable (NetworkSnapshot) -> Void) {
        lock.lock()
        self.handler = handler
        let current = snapshot
        let isReady = ready
        lock.unlock()
        if isReady {
            handler(current)
        }
    }

    public func stop() {
        monitor.cancel()
    }

    private func receive(_ path: NWPath) {
        let next = NetworkSnapshot(
            available: path.status == .satisfied,
            cellular: path.usesInterfaceType(.cellular),
            expensive: path.isExpensive,
            constrained: path.isConstrained
        )
        lock.lock()
        snapshot = next
        let handler = handler
        let continuation = waiter
        waiter = nil
        ready = true
        lock.unlock()
        continuation?.resume()
        handler?(next)
    }
}
