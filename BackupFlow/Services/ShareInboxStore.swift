import Foundation

/// Secret-free snapshot of a configured BackupFlow server destination exposed to the Share Extension.
/// Credentials and SSH keys NEVER leave the main app's Keychain.
nonisolated struct ShareTargetDestination: Codable, Identifiable, Hashable, Sendable {
    let taskID: UUID
    let displayName: String
    let protocolRaw: String // "ftp", "sftp", "webdav"
    let host: String
    let port: Int
    let destinationPath: String

    var id: UUID { taskID }

    var protocolBadge: String {
        switch protocolRaw.lowercased() {
        case "sftp": return "SFTP"
        case "webdav": return "WebDAV"
        case "ftp": return "FTP"
        case "s3": return "S3"
        default: return protocolRaw.uppercased()
        }
    }

    var formattedHostSummary: String {
        var cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = cleanHost.range(of: "://") {
            cleanHost = String(cleanHost[range.upperBound...])
        }
        if let slash = cleanHost.firstIndex(of: "/") {
            cleanHost = String(cleanHost[..<slash])
        }
        let pathPart: String = {
            let p = destinationPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if p.isEmpty || p == "/" { return "/" }
            return p.hasPrefix("/") ? p : "/\(p)"
        }()
        return "\(cleanHost)\(pathPart)"
    }
}

nonisolated struct ShareQueuedItem: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let fileName: String
    let relativeStagingPath: String
    let byteSize: Int64
}

nonisolated struct ShareUploadBatch: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let targetTaskID: UUID
    let targetDisplayName: String
    let subfolderName: String?
    let createdAt: Date
    let items: [ShareQueuedItem]

    var totalBytes: Int64 {
        items.reduce(0) { $0 + max(0, $1.byteSize) }
    }
}

/// Shared App Group storage coordinating zero-secret target discovery and disk-streamed file handoff
/// between `BackupFlowShareExtension` and the `BackupFlow` main application.
nonisolated enum ShareInboxStore {
    static let appGroupID = "group.tamersavasci.BackupFlow"
    static let urlScheme = "backupflow"
    static let shareUploadHost = "share-upload"

    private static let inboxFolderName = "ShareInbox"
    private static let targetsFileName = "share_targets.json"
    private static let queueFileName = "share_queue.json"
    private static let lastSelectedTargetKey = "backupflow.share.lastSelectedTargetID"
    private static let reservedNames: Set<String> = [
        ".backupflow_archive",
        ".backupflow_manifest.json"
    ]

    // MARK: - Container Resolution

    static func defaultContainerURL(fileManager: FileManager = .default) -> URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    static func inboxRootURL(containerOverride: URL? = nil, fileManager: FileManager = .default) throws -> URL {
        guard let base = containerOverride ?? defaultContainerURL(fileManager: fileManager) else {
            throw NSError(
                domain: "ShareInboxStore",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "App Group container unavailable."]
            )
        }
        let inbox = base.appendingPathComponent(inboxFolderName, isDirectory: true)
        if !fileManager.fileExists(atPath: inbox.path) {
            try fileManager.createDirectory(at: inbox, withIntermediateDirectories: true)
            try? fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: inbox.path
            )
        }
        return inbox
    }

    // MARK: - Target Destinations (Main App -> Share Extension)

    static func saveAvailableTargets(
        _ targets: [ShareTargetDestination],
        containerOverride: URL? = nil,
        fileManager: FileManager = .default
    ) {
        guard let root = try? inboxRootURL(containerOverride: containerOverride, fileManager: fileManager) else {
            return
        }
        let url = root.appendingPathComponent(targetsFileName)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(targets) else { return }
        try? data.write(to: url, options: [.atomic])
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }

    static func loadAvailableTargets(
        containerOverride: URL? = nil,
        fileManager: FileManager = .default
    ) -> [ShareTargetDestination] {
        guard let root = try? inboxRootURL(containerOverride: containerOverride, fileManager: fileManager) else {
            return []
        }
        let url = root.appendingPathComponent(targetsFileName)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([ShareTargetDestination].self, from: data) else {
            return []
        }
        return decoded
    }

    static func lastSelectedTargetID(defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) -> UUID? {
        guard let raw = defaults?.string(forKey: lastSelectedTargetKey) else { return nil }
        return UUID(uuidString: raw)
    }

    static func setLastSelectedTargetID(_ id: UUID, defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) {
        defaults?.set(id.uuidString, forKey: lastSelectedTargetKey)
    }

    // MARK: - Path & Filename Sanitization

    /// Sanitizes an individual shared filename so path traversal (`..`, `/`, `\`) and reserved names cannot occur.
    static func sanitizeFileName(_ rawName: String, fallback: String = "SharedItem") -> String {
        let precomposed = rawName.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if reservedNames.contains(precomposed.lowercased()) {
            return fallback
        }

        var candidate = precomposed
        while candidate.hasPrefix(".") {
            candidate.removeFirst()
        }
        candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)

        if candidate.isEmpty || candidate == "." || candidate == ".." || reservedNames.contains(candidate.lowercased()) {
            return fallback
        }
        return candidate
    }

    /// Sanitizes an optional user-entered remote subfolder (e.g. `Shared/2026`), dropping `.`, `..`, and reserved segments.
    static func sanitizeSubfolder(_ rawSubfolder: String?) -> String? {
        guard let rawSubfolder else { return nil }
        let normalized = rawSubfolder.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        var cleanSegments: [String] = []
        for piece in normalized.split(separator: "/") {
            let segment = String(piece).trimmingCharacters(in: .whitespacesAndNewlines)
            if segment.isEmpty || segment == "." || segment == ".." {
                continue
            }
            if reservedNames.contains(segment.lowercased()) {
                continue
            }
            cleanSegments.append(segment)
        }
        return cleanSegments.isEmpty ? nil : cleanSegments.joined(separator: "/")
    }

    /// Deduplicates filenames within a single batch (`photo.jpg`, `photo (2).jpg`, `photo (3).jpg`).
    static func uniqueFileName(for rawName: String, existingLowercased: inout Set<String>) -> String {
        let sanitized = sanitizeFileName(rawName)
        let lower = sanitized.lowercased()
        if existingLowercased.insert(lower).inserted {
            return sanitized
        }

        let ns = sanitized as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? sanitized : ns.deletingPathExtension

        var counter = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            if existingLowercased.insert(candidate.lowercased()).inserted {
                return candidate
            }
            counter += 1
        }
    }

    // MARK: - Staging & Batch Queue Management

    static func prepareBatchDirectory(
        batchID: UUID,
        containerOverride: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        let root = try inboxRootURL(containerOverride: containerOverride, fileManager: fileManager)
        let batchDir = root.appendingPathComponent(batchID.uuidString, isDirectory: true)
        if !fileManager.fileExists(atPath: batchDir.path) {
            try fileManager.createDirectory(at: batchDir, withIntermediateDirectories: true)
            try? fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: batchDir.path
            )
        }
        return batchDir
    }

    /// Copies a source file URL (e.g. from `NSItemProvider.loadFileRepresentation`) into the batch staging folder on disk.
    static func stageFile(
        from sourceURL: URL,
        preferredFileName: String,
        batchID: UUID,
        existingNames: inout Set<String>,
        containerOverride: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> ShareQueuedItem {
        let batchDir = try prepareBatchDirectory(batchID: batchID, containerOverride: containerOverride, fileManager: fileManager)
        let finalName = uniqueFileName(for: preferredFileName, existingLowercased: &existingNames)
        let destinationURL = batchDir.appendingPathComponent(finalName, isDirectory: false)

        if fileManager.fileExists(atPath: destinationURL.path) {
            try? fileManager.removeItem(at: destinationURL)
        }
        try fileManager.copyItem(at: sourceURL, to: destinationURL)
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: destinationURL.path
        )

        let size = Int64((try? destinationURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let relativeStagingPath = "\(batchID.uuidString)/\(finalName)"
        return ShareQueuedItem(
            id: UUID(),
            fileName: finalName,
            relativeStagingPath: relativeStagingPath,
            byteSize: max(0, size)
        )
    }

    /// Stages in-memory data (such as a shared URL `.url`/`.txt` snippet or plain text note) to disk.
    static func stageData(
        _ data: Data,
        preferredFileName: String,
        batchID: UUID,
        existingNames: inout Set<String>,
        containerOverride: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> ShareQueuedItem {
        let batchDir = try prepareBatchDirectory(batchID: batchID, containerOverride: containerOverride, fileManager: fileManager)
        let finalName = uniqueFileName(for: preferredFileName, existingLowercased: &existingNames)
        let destinationURL = batchDir.appendingPathComponent(finalName, isDirectory: false)
        try data.write(to: destinationURL, options: [.atomic])
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: destinationURL.path
        )

        let relativeStagingPath = "\(batchID.uuidString)/\(finalName)"
        return ShareQueuedItem(
            id: UUID(),
            fileName: finalName,
            relativeStagingPath: relativeStagingPath,
            byteSize: Int64(data.count)
        )
    }

    static func resolvedStagedFileURL(
        for item: ShareQueuedItem,
        containerOverride: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        let root = try inboxRootURL(containerOverride: containerOverride, fileManager: fileManager)
        // Guard against any tampered relative path escaping root
        let cleanComponents = item.relativeStagingPath
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        var resolved = root
        for part in cleanComponents {
            resolved.appendPathComponent(part)
        }
        return resolved
    }

    static func enqueueBatch(
        _ batch: ShareUploadBatch,
        containerOverride: URL? = nil,
        fileManager: FileManager = .default
    ) throws {
        guard !batch.items.isEmpty else { return }
        var current = loadPendingBatches(containerOverride: containerOverride, fileManager: fileManager)
        current.removeAll { $0.id == batch.id }
        current.append(batch)
        try savePendingBatches(current, containerOverride: containerOverride, fileManager: fileManager)
    }

    static func loadPendingBatches(
        containerOverride: URL? = nil,
        fileManager: FileManager = .default
    ) -> [ShareUploadBatch] {
        guard let root = try? inboxRootURL(containerOverride: containerOverride, fileManager: fileManager) else {
            return []
        }
        let queueURL = root.appendingPathComponent(queueFileName)
        guard let data = try? Data(contentsOf: queueURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ShareUploadBatch].self, from: data)) ?? []
    }

    static func removeBatch(
        id batchID: UUID,
        containerOverride: URL? = nil,
        fileManager: FileManager = .default
    ) {
        var current = loadPendingBatches(containerOverride: containerOverride, fileManager: fileManager)
        current.removeAll { $0.id == batchID }
        try? savePendingBatches(current, containerOverride: containerOverride, fileManager: fileManager)
        cleanupStagingDirectory(batchID: batchID, containerOverride: containerOverride, fileManager: fileManager)
    }

    static func cleanupStagingDirectory(
        batchID: UUID,
        containerOverride: URL? = nil,
        fileManager: FileManager = .default
    ) {
        guard let root = try? inboxRootURL(containerOverride: containerOverride, fileManager: fileManager) else {
            return
        }
        let batchDir = root.appendingPathComponent(batchID.uuidString, isDirectory: true)
        try? fileManager.removeItem(at: batchDir)
    }

    private static func savePendingBatches(
        _ batches: [ShareUploadBatch],
        containerOverride: URL? = nil,
        fileManager: FileManager = .default
    ) throws {
        let root = try inboxRootURL(containerOverride: containerOverride, fileManager: fileManager)
        let queueURL = root.appendingPathComponent(queueFileName)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(batches)
        try data.write(to: queueURL, options: [.atomic])
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: queueURL.path
        )
    }

    // MARK: - Deep Link URL

    static func makeHandoffURL(batchID: UUID) -> URL? {
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = shareUploadHost
        components.queryItems = [URLQueryItem(name: "batch", value: batchID.uuidString)]
        return components.url
    }

    static func isShareUploadURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == urlScheme && url.host?.lowercased() == shareUploadHost
    }
}
