import Foundation

/// Thread-safe ring buffer retaining recent sanitized diagnostic log lines
/// with lightweight disk persistence across app restarts.
nonisolated final class DebugLogBuffer: @unchecked Sendable {
    static let shared = DebugLogBuffer(storageURL: DebugLogBuffer.defaultStorageURL())

    private let lock = NSLock()
    private let maxEntries = 300
    private var entries: [String] = []
    private let storageURL: URL?
    private let ioQueue = DispatchQueue(label: "com.backupflow.debuglog.io", qos: .utility)
    private let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        if let storageURL,
           let content = try? String(contentsOf: storageURL, encoding: .utf8) {
            let loaded = content
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map(String.init)
            if !loaded.isEmpty {
                self.entries = Array(loaded.suffix(maxEntries))
            }
        }
    }

    private static func defaultStorageURL() -> URL? {
        guard let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return cachesDir.appendingPathComponent("backupflow_diagnostics.log")
    }

    func append(_ message: String) {
        let timestamp = formatter.string(from: Date())
        let sanitized = BackupDiagnosticsExporter.sanitize(message)
        let line = "[\(timestamp)] \(sanitized)"
        let snapshot: [String] = lock.withLock {
            entries.append(line)
            if entries.count > maxEntries {
                entries.removeFirst(entries.count - maxEntries)
            }
            return entries
        }
        persist(snapshot)
    }

    func recentEntries() -> [String] {
        lock.withLock { entries }
    }

    func clear() {
        lock.withLock { entries.removeAll() }
        if let storageURL {
            ioQueue.async {
                try? FileManager.default.removeItem(at: storageURL)
            }
        }
    }

    /// Blocks until any queued disk writes finish (used in unit tests).
    func flushForTesting() {
        ioQueue.sync {}
    }

    private func persist(_ snapshot: [String]) {
        guard let storageURL else { return }
        let payload = snapshot.joined(separator: "\n")
        ioQueue.async {
            do {
                let dir = storageURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try payload.write(to: storageURL, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: storageURL.path
                )
            } catch {
                // Best-effort diagnostics persistence; never crash or block app execution.
            }
        }
    }
}

nonisolated func debugLog(_ items: Any..., separator: String = " ", terminator: String = "\n") {
    let message = items.map { String(describing: $0) }.joined(separator: separator)
    DebugLogBuffer.shared.append(message)
#if DEBUG
    Swift.print(message, terminator: terminator)
#endif
}
