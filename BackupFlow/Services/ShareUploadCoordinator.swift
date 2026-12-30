import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class ShareUploadCoordinator {
    static let shared = ShareUploadCoordinator()

    var isPresentingStatusSheet = false
    private(set) var isUploading = false
    private(set) var isWaitingForActiveBackup = false
    private(set) var activeTargetName = ""
    private(set) var currentFileName = ""
    private(set) var completedItems = 0
    private(set) var totalItems = 0
    private(set) var overallProgress: Double = 0
    private(set) var lastSuccessSummary: String?
    private(set) var lastErrorMessage: String?

    private init() {}

    /// Publishes zero-secret task destinations to the App Group so `BackupFlowShareExtension` always shows up-to-date servers.
    static func syncTargets(from tasks: [BackupTask]) {
        if let appGroupDefaults = UserDefaults(suiteName: ShareInboxStore.appGroupID) {
            let selectedLang = UserDefaults.standard.string(forKey: "selectedLanguageCode")
            if let selectedLang, selectedLang != "system", !selectedLang.isEmpty {
                appGroupDefaults.set(selectedLang, forKey: "selectedLanguageCode")
            } else {
                appGroupDefaults.removeObject(forKey: "selectedLanguageCode")
            }
        }
        let targets = tasks
            .filter { $0.isLiveInContext }
            .map { task in
                ShareTargetDestination(
                    taskID: task.id,
                    displayName: task.displayName,
                    protocolRaw: task.backupType.rawValue,
                    host: task.backupType == .s3 ? (task.s3BucketName ?? task.serverHost) : task.serverHost,
                    port: task.serverPort,
                    destinationPath: task.destinationPath
                )
            }
        ShareInboxStore.saveAvailableTargets(targets)
    }

    func handleIncomingURL(_ url: URL, container: ModelContainer) {
        guard url.scheme?.lowercased() == ShareInboxStore.urlScheme else { return }
        if ShareInboxStore.isShareUploadURL(url) {
            lastErrorMessage = nil
            lastSuccessSummary = nil
            isPresentingStatusSheet = true
            Task {
                _ = await processPendingBatches(in: container, userInitiated: true)
            }
        }
    }

    @discardableResult
    func processPendingBatches(in container: ModelContainer, userInitiated: Bool) async -> Bool {
        if isUploading {
            if userInitiated {
                isPresentingStatusSheet = true
            }
            return true
        }

        let initialBatches = ShareInboxStore.loadPendingBatches()
        guard !initialBatches.isEmpty else {
            return false
        }

        isUploading = true
        isWaitingForActiveBackup = false
        lastErrorMessage = nil
        lastSuccessSummary = nil
        if userInitiated {
            isPresentingStatusSheet = true
        }

        defer {
            isUploading = false
            isWaitingForActiveBackup = false
        }

        // Wait safely if a scheduled or manual backup is currently using the singleton protocol services
        var waitCycles = 0
        while BackupScheduler.shared.isProcessing {
            isWaitingForActiveBackup = true
            currentFileName = "share.status.waiting_active_backup".localized
            if !userInitiated && waitCycles >= 60 {
                // In background task mode, leave batch queued for next wake
                return false
            }
            waitCycles += 1
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        isWaitingForActiveBackup = false

        let context = ModelContext(container)
        let allTasks = (try? context.fetch(FetchDescriptor<BackupTask>())) ?? []
        ShareUploadCoordinator.syncTargets(from: allTasks)

        let batches = ShareInboxStore.loadPendingBatches()
        var totalUploadedAcrossBatches = 0
        var anyFailureMessage: String?

        for batch in batches {
            guard let targetTask = allTasks.first(where: { $0.isLiveInContext && $0.id == batch.targetTaskID }) else {
                // Target task was deleted after queuing; clean up staged files safely
                ShareInboxStore.removeBatch(id: batch.id)
                anyFailureMessage = "share.error.target_missing".localized
                continue
            }

            activeTargetName = targetTask.displayName
            totalItems = batch.items.count
            completedItems = 0
            overallProgress = 0

            let startTime = Date()
            var uploadedCount = 0
            var uploadedBytes: Int64 = 0

            do {
                try await uploadBatch(
                    batch,
                    to: targetTask,
                    onItemStart: { index, name in
                        self.completedItems = index
                        self.currentFileName = name
                        self.overallProgress = Double(index) / Double(max(batch.items.count, 1))
                    },
                    onItemProgress: { index, fileFraction in
                        let base = Double(index) / Double(max(batch.items.count, 1))
                        let share = 1.0 / Double(max(batch.items.count, 1))
                        self.overallProgress = min(max(base + (fileFraction * share), 0.0), 1.0)
                    },
                    onItemComplete: { bytes in
                        uploadedCount += 1
                        uploadedBytes += bytes
                        self.completedItems = uploadedCount
                        self.overallProgress = Double(uploadedCount) / Double(max(batch.items.count, 1))
                    }
                )

                let duration = max(0.01, Date().timeIntervalSince(startTime))
                let history = BackupHistory(
                    timestamp: Date(),
                    status: BackupStatus.completed.rawValue,
                    filesProcessed: uploadedCount,
                    totalFiles: batch.items.count,
                    bytesTransferred: uploadedBytes,
                    totalBytes: uploadedBytes,
                    duration: duration,
                    skippedFiles: 0,
                    deletedFiles: 0,
                    newFiles: uploadedCount,
                    updatedFiles: 0,
                    verifiedFiles: 0,
                    taskDisplayName: targetTask.displayName,
                    taskSourcePath: "SHARE_SHEET",
                    taskServerHost: targetTask.serverHost,
                    taskServerPort: targetTask.serverPort,
                    taskUsername: targetTask.serverUsername,
                    taskIsAnonymous: targetTask.isAnonymous,
                    taskMediaTypeRaw: targetTask.mediaType.rawValue,
                    taskBackupTypeRaw: targetTask.backupType.rawValue,
                    task: targetTask
                )
                context.insert(history)
                targetTask.lastBackupDate = Date()
                try? context.save()

                ShareInboxStore.removeBatch(id: batch.id)
                totalUploadedAcrossBatches += uploadedCount
            } catch {
                let duration = max(0.01, Date().timeIntervalSince(startTime))
                let history = BackupHistory(
                    timestamp: Date(),
                    status: BackupStatus.failed.rawValue,
                    filesProcessed: uploadedCount,
                    totalFiles: batch.items.count,
                    bytesTransferred: uploadedBytes,
                    totalBytes: batch.totalBytes,
                    errorMessage: error.localizedDescription,
                    duration: duration,
                    newFiles: uploadedCount,
                    failureCategory: .network,
                    taskDisplayName: targetTask.displayName,
                    taskSourcePath: "SHARE_SHEET",
                    taskServerHost: targetTask.serverHost,
                    taskServerPort: targetTask.serverPort,
                    taskUsername: targetTask.serverUsername,
                    taskIsAnonymous: targetTask.isAnonymous,
                    taskMediaTypeRaw: targetTask.mediaType.rawValue,
                    taskBackupTypeRaw: targetTask.backupType.rawValue,
                    task: targetTask
                )
                context.insert(history)
                try? context.save()

                anyFailureMessage = error.localizedDescription
            }
        }

        if let anyFailureMessage {
            lastErrorMessage = anyFailureMessage
            return false
        }

        if totalUploadedAcrossBatches > 0 {
            overallProgress = 1.0
            lastSuccessSummary = "share.status.completed_summary".localized(with: totalUploadedAcrossBatches)
        }
        return totalUploadedAcrossBatches > 0
    }

    // MARK: - Protocol Upload Dispatch

    private func uploadBatch(
        _ batch: ShareUploadBatch,
        to task: BackupTask,
        onItemStart: @escaping @MainActor (Int, String) -> Void,
        onItemProgress: @escaping @MainActor (Int, Double) -> Void,
        onItemComplete: @escaping @MainActor (Int64) -> Void
    ) async throws {
        let baseRemoteFolder = resolvedRemoteBaseDirectory(for: task, subfolder: batch.subfolderName)

        switch task.backupType {
        case .ftp:
            let ftp = FTPService.shared
            try await ftp.connect(
                host: task.serverHost,
                port: task.serverPort,
                username: task.isAnonymous ? nil : task.serverUsername,
                password: task.isAnonymous ? nil : task.resolvedServerPassword
            )
            defer { ftp.disconnect() }

            try await ensureRemoteHierarchy(baseRemoteFolder) { dir in
                try await ftp.createDirectory(at: dir)
            }

            for (index, item) in batch.items.enumerated() {
                let localURL = try ShareInboxStore.resolvedStagedFileURL(for: item)
                let cleanName = ShareInboxStore.sanitizeFileName(item.fileName)
                let remoteFilePath = BackupArchive.safeRemotePath(basePath: baseRemoteFolder, relativePath: cleanName)
                onItemStart(index, cleanName)
                try await ftp.uploadFile(localURL: localURL, remotePath: remoteFilePath) { progress in
                    Task { @MainActor in onItemProgress(index, progress) }
                }
                onItemComplete(item.byteSize)
            }

        case .sftp:
            let sftp = SFTPService.shared
            let store = BackupCredentialStore.shared
            let privateKey = task.sftpAuthMethod == .privateKey ? store.privateKey(for: task.id) : nil
            let passphrase = task.sftpAuthMethod == .privateKey ? store.passphrase(for: task.id) : nil

            try await sftp.connect(
                host: task.serverHost,
                port: task.serverPort,
                username: task.serverUsername,
                password: task.sftpAuthMethod == .password ? task.resolvedServerPassword : nil,
                privateKey: privateKey,
                passphrase: passphrase
            )
            defer {
                Task { await sftp.disconnectAsync() }
            }

            let effectiveBase: String
            if let cleanSub = ShareInboxStore.sanitizeSubfolder(batch.subfolderName) {
                let rootResolved = try await sftp.resolveEffectiveRemotePath(
                    destinationPath: task.destinationPath,
                    sourcePath: task.sourcePath ?? "PHOTOS_LIBRARY"
                )
                effectiveBase = BackupArchive.safeRemotePath(basePath: rootResolved, relativePath: cleanSub)
            } else {
                effectiveBase = try await sftp.resolveEffectiveRemotePath(
                    destinationPath: task.destinationPath,
                    sourcePath: task.sourcePath ?? "PHOTOS_LIBRARY"
                )
            }

            try await sftp.createDirectory(at: effectiveBase)

            for (index, item) in batch.items.enumerated() {
                let localURL = try ShareInboxStore.resolvedStagedFileURL(for: item)
                let cleanName = ShareInboxStore.sanitizeFileName(item.fileName)
                let remoteFilePath = BackupArchive.safeRemotePath(basePath: effectiveBase, relativePath: cleanName)
                onItemStart(index, cleanName)
                try await sftp.uploadFile(localURL: localURL, remotePath: remoteFilePath) { progress in
                    Task { @MainActor in onItemProgress(index, progress) }
                }
                onItemComplete(item.byteSize)
            }

        case .webdav:
            let webdav = WebDAVService.shared
            let username = task.serverUsername.isEmpty ? nil : task.serverUsername
            let resolvedPass = task.resolvedServerPassword
            let password = resolvedPass.isEmpty ? nil : resolvedPass
            let (hostForConnect, port) = Self.resolveWebDAVConnectEndpoint(task: task)

            try await webdav.connect(
                host: hostForConnect,
                port: port,
                username: username,
                password: password
            )
            defer { webdav.disconnect() }

            try await ensureRemoteHierarchy(baseRemoteFolder) { dir in
                try await webdav.createDirectory(at: dir)
            }

            for (index, item) in batch.items.enumerated() {
                let localURL = try ShareInboxStore.resolvedStagedFileURL(for: item)
                let cleanName = ShareInboxStore.sanitizeFileName(item.fileName)
                let remoteFilePath = BackupArchive.safeRemotePath(basePath: baseRemoteFolder, relativePath: cleanName)
                onItemStart(index, cleanName)
                try await webdav.uploadFileAwaitingCompletion(localURL: localURL, remotePath: remoteFilePath) { progress in
                    Task { @MainActor in onItemProgress(index, progress) }
                }
                onItemComplete(item.byteSize)
            }

        case .s3:
            let s3 = S3Service.shared
            try await s3.connect(
                endpoint: task.serverHost,
                port: task.serverPort,
                bucket: task.s3BucketName ?? "",
                region: task.s3Region,
                accessKeyID: task.serverUsername,
                secretAccessKey: task.resolvedServerPassword
            )
            defer { s3.disconnect() }

            let s3Base: String
            if let cleanSub = ShareInboxStore.sanitizeSubfolder(batch.subfolderName) {
                let root = S3Service.resolveEffectiveRemoteBase(
                    destinationPath: task.destinationPath,
                    sourcePath: task.sourcePath ?? "PHOTOS_LIBRARY"
                )
                s3Base = BackupArchive.safeRemotePath(basePath: root, relativePath: cleanSub)
            } else {
                s3Base = S3Service.resolveEffectiveRemoteBase(
                    destinationPath: task.destinationPath,
                    sourcePath: task.sourcePath ?? "PHOTOS_LIBRARY"
                )
            }

            for (index, item) in batch.items.enumerated() {
                let localURL = try ShareInboxStore.resolvedStagedFileURL(for: item)
                let cleanName = ShareInboxStore.sanitizeFileName(item.fileName)
                let remoteFilePath = BackupArchive.safeRemotePath(basePath: s3Base, relativePath: cleanName)
                onItemStart(index, cleanName)
                try await s3.uploadFileAwaitingCompletion(localURL: localURL, remotePath: remoteFilePath) { progress in
                    Task { @MainActor in onItemProgress(index, progress) }
                }
                onItemComplete(item.byteSize)
            }
        }
    }

    private func resolvedRemoteBaseDirectory(for task: BackupTask, subfolder: String?) -> String {
        let trimmedDest = task.destinationPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseRoot: String = {
            if !trimmedDest.isEmpty && trimmedDest != "/" {
                return trimmedDest.hasPrefix("/") ? trimmedDest : "/\(trimmedDest)"
            }
            if (task.sourcePath ?? "") == "PHOTOS_LIBRARY" {
                return "/photos"
            }
            let folderName = URL(fileURLWithPath: task.sourcePath ?? "").lastPathComponent
            return folderName.isEmpty ? "/shared" : "/\(folderName)"
        }()

        if let cleanSub = ShareInboxStore.sanitizeSubfolder(subfolder) {
            return BackupArchive.safeRemotePath(basePath: baseRoot, relativePath: cleanSub)
        }
        return baseRoot
    }

    private func ensureRemoteHierarchy(
        _ fullDirectoryPath: String,
        create: (String) async throws -> Void
    ) async throws {
        let parts = fullDirectoryPath.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        guard !parts.isEmpty else { return }
        var current = ""
        for part in parts {
            current += "/\(part)"
            try? await create(current)
        }
    }

    private static func resolveWebDAVConnectEndpoint(task: BackupTask) -> (host: String, port: Int) {
        let rawHost = task.serverHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerRawHost = rawHost.lowercased()
        let hasScheme = lowerRawHost.hasPrefix("http://") || lowerRawHost.hasPrefix("https://")
        let schemeFromPort: String = {
            if task.serverPort == 5005 || task.serverPort == 80 { return "http" }
            if task.serverPort == 5006 || task.serverPort == 443 { return "https" }
            return "https"
        }()
        let hostWithScheme = hasScheme ? rawHost : "\(schemeFromPort)://\(rawHost)"
        guard let url = URL(string: hostWithScheme) else {
            return (hostWithScheme, task.serverPort > 0 ? task.serverPort : 443)
        }
        let port = url.port ?? (task.serverPort > 0 ? task.serverPort : ((url.scheme?.lowercased() == "https") ? 443 : 80))
        let path = url.path
        guard let scheme = url.scheme, let host = url.host else {
            return (hostWithScheme, port)
        }
        let normalizedPath = (path.isEmpty || path == "/") ? "" : path
        return ("\(scheme)://\(host)\(normalizedPath)", port)
    }
}
