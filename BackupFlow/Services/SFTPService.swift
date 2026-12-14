import Foundation
import Crypto
import FilesProvider
import OSLog
import UIKit
import Network

struct SFTPHostKeyResult {
    let isNewHostKey: Bool
    let fingerprint: String?
}

@preconcurrency import Citadel
import NIO
import UserNotifications

private enum SFTPFailureKind {
    case authentication
    case timeout
    case hostKeyMismatch
    case connection
    case fileOperation
    case unavailable
}

private enum SFTPFailureCode: Int {
    case authentication = 1001
    case timeout = 1002
    case hostKeyMismatch = 1003
    case connection = 1004
    case fileOperation = 1005
    case unavailable = 1006
}

private func makeSFTPError(
    _ kind: SFTPFailureKind,
    details: String? = nil,
    underlying: Error? = nil
) -> NSError {
    let message: String
    let code: Int
    switch kind {
    case .authentication:
        code = SFTPFailureCode.authentication.rawValue
        message = "error.sftp.authentication".localized
    case .timeout:
        code = SFTPFailureCode.timeout.rawValue
        message = "error.sftp.timeout".localized
    case .hostKeyMismatch:
        code = SFTPFailureCode.hostKeyMismatch.rawValue
        message = "error.sftp.host_key_mismatch".localized
    case .connection:
        code = SFTPFailureCode.connection.rawValue
        message = "error.sftp.connection".localized
    case .fileOperation:
        code = SFTPFailureCode.fileOperation.rawValue
        message = "error.sftp.file_operation".localized
    case .unavailable:
        code = SFTPFailureCode.unavailable.rawValue
        message = "error.sftp.unavailable".localized
    }

    var userInfo: [String: Any] = [NSLocalizedDescriptionKey: message]
    if let details, !details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        userInfo[NSLocalizedDescriptionKey] = "error.with_detail".localized(with: message, details)
    }
    if let underlying {
        userInfo[NSUnderlyingErrorKey] = underlying
    }
    return NSError(domain: "SFTPError", code: code, userInfo: userInfo)
}

private func classifySFTPError(_ error: Error, defaultKind: SFTPFailureKind) -> Error {
    if let backupError = error as? BackupServiceError, case .cancelled = backupError {
        return backupError
    }

    if let hostKeyError = error as? SFTPHostKeyValidationError {
        switch hostKeyError {
        case .changedHostKey:
            return makeSFTPError(.hostKeyMismatch, details: hostKeyError.localizedDescription, underlying: error)
        case .keychainFailure:
            return makeSFTPError(.connection, details: hostKeyError.localizedDescription, underlying: error)
        }
    }

    let nsError = error as NSError
    if nsError.domain == "SFTPError" {
        return error
    }

    if let urlError = error as? URLError {
        switch urlError.code {
        case .timedOut:
            return makeSFTPError(.timeout, details: urlError.localizedDescription, underlying: error)
        case .userAuthenticationRequired, .userCancelledAuthentication:
            return makeSFTPError(.authentication, details: urlError.localizedDescription, underlying: error)
        case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
            return makeSFTPError(.connection, details: urlError.localizedDescription, underlying: error)
        default:
            return makeSFTPError(defaultKind, details: urlError.localizedDescription, underlying: error)
        }
    }

    let message = nsError.localizedDescription.lowercased()
    if message.contains("host key") || message.contains("fingerprint") || message.contains("known host") || message.contains("mismatch") {
        return makeSFTPError(.hostKeyMismatch, details: nsError.localizedDescription, underlying: error)
    }
    if message.contains("timed out") || message.contains("timeout") {
        return makeSFTPError(.timeout, details: nsError.localizedDescription, underlying: error)
    }
    if message.contains("auth") || message.contains("password") || message.contains("permission denied") || message.contains("userauth") || message.contains("access denied") {
        return makeSFTPError(.authentication, details: nsError.localizedDescription, underlying: error)
    }
    if message.contains("socket") || message.contains("connect") || message.contains("handshake") || message.contains("network") || message.contains("active session") {
        return makeSFTPError(.connection, details: nsError.localizedDescription, underlying: error)
    }
    if message.contains("file") || message.contains("directory") || message.contains("stat") || message.contains("read") || message.contains("write") || message.contains("sftp") {
        return makeSFTPError(.fileOperation, details: nsError.localizedDescription, underlying: error)
    }

    return makeSFTPError(defaultKind, details: nsError.localizedDescription, underlying: error)
}

final class SFTPService: NSObject, @unchecked Sendable {
    static let shared = SFTPService()
    private let logger = Logger(subsystem: "com.backupflow.app", category: "SFTPService")
    private let cancellationLock = NSLock()
    private let stateLock = NSLock()
    nonisolated(unsafe) private var isCancelled = false
    private var backgroundExpirationRequested = false
    private let connectionLock = NSLock()
    private struct StoredConnection {
        let host: String
        let port: Int
        let username: String
        let password: String?
        let privateKey: String?
        let passphrase: String?
    }
    private var lastConnection: StoredConnection?
    
    private var sshClient: SSHClient?
    private var sftpClient: SFTPClient?
    private var _ensuredDirectories = Set<String>()
    private var _isBackupRunActive = false
    private let partialFileMarker = ".backupflow-partial-"
    nonisolated private static let uploadChunkSize = 128 * 1024
    nonisolated private static let maxInFlightWrites = 4
    nonisolated private static let downloadChunkSize: UInt32 = 256 * 1024
    private var _currentFile: String = ""

    private var isBackupRunActive: Bool {
        get { stateLock.withLock { _isBackupRunActive } }
        set { stateLock.withLock { _isBackupRunActive = newValue } }
    }
    private var _progress: Double = 0
    private var _currentFileBytesTransferred: Int64 = 0
    private var _currentFileTotalBytes: Int64 = 0
    private var _transferSpeedBytesPerSecond: Double = 0
    private var lastProgressSample: (date: Date, bytes: Int64)?
    private var currentUploadProgressHandler: ((Double) -> Void)?
    private let backgroundTaskCoordinator = SFTPBackgroundTaskCoordinator()
    private let prefetchTimeoutSeconds: TimeInterval = 60
    private let resumeCheckpointStore = ResumeCheckpointStore(keyPrefix: "sftp.resume.checkpoint.")
    
    private override init() {
        super.init()
        backgroundTaskCoordinator.onExpiration = { [weak self] in
            // A continued processing task keeps the app alive past the UIKit window.
            guard !ContinuedBackupRunner.isRunning else { return }
            self?.handleBackgroundExpiration()
        }
    }

    var currentFile: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentFile
    }

    var progress: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _progress
    }

    var currentFileBytesTransferred: Int64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentFileBytesTransferred
    }

    var currentFileTotalBytes: Int64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentFileTotalBytes
    }

    var transferSpeedBytesPerSecond: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _transferSpeedBytesPerSecond
    }

    private func normalizedHost(_ rawHost: String) throws -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            throw makeSFTPError(.connection)
        }

        if host.hasPrefix("http:/") && !host.hasPrefix("http://") {
            host = host.replacingOccurrences(of: "http:/", with: "http://")
        }
        if host.hasPrefix("https:/") && !host.hasPrefix("https://") {
            host = host.replacingOccurrences(of: "https:/", with: "https://")
        }
        if host.hasPrefix("sftp:/") && !host.hasPrefix("sftp://") {
            host = host.replacingOccurrences(of: "sftp:/", with: "sftp://")
        }

        if host.contains("://"), let components = URLComponents(string: host), let parsedHost = components.host, !parsedHost.isEmpty {
            host = parsedHost
        } else {
            if let schemeRange = host.range(of: "://") {
                host = String(host[schemeRange.upperBound...])
            }
            if let atRange = host.lastIndex(of: "@") {
                host = String(host[host.index(after: atRange)...])
            }
            if let slashRange = host.firstIndex(of: "/") {
                host = String(host[..<slashRange])
            }
            if host.hasPrefix("["), let closeBracket = host.firstIndex(of: "]") {
                host = String(host[host.index(after: host.startIndex)..<closeBracket])
            } else if let colonRange = host.lastIndex(of: ":") {
                let portPart = host[host.index(after: colonRange)...]
                if !portPart.isEmpty && Int(portPart) != nil {
                    host = String(host[..<colonRange])
                }
            }
        }

        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "/[] ").union(.whitespacesAndNewlines))
        let lowerHost = host.lowercased()
        if host.isEmpty || lowerHost == "http" || lowerHost == "https" || lowerHost == "sftp" || lowerHost == "ftp" {
            throw makeSFTPError(.connection, details: rawHost)
        }

        var validation = URLComponents()
        validation.scheme = "sftp"
        validation.host = host
        guard validation.url != nil else {
            throw makeSFTPError(.connection, details: rawHost)
        }

        return host
    }
    
    func testConnection(
        host: String,
        port: Int,
        username: String,
        password: String,
        privateKey: String? = nil,
        passphrase: String? = nil
    ) async throws -> SFTPHostKeyResult {
        let normalizedHost = try normalizedHost(host)
        let result = try await connectInternal(
            host: normalizedHost,
            port: port,
            username: username,
            password: password,
            privateKey: privateKey,
            passphrase: passphrase,
            notifyOnNewHostKey: false
        )
        await disconnectInternal()
        return result ?? SFTPHostKeyResult(isNewHostKey: false, fingerprint: nil)
    }
    
    func connect(
        host: String,
        port: Int,
        username: String?,
        password: String?,
        privateKey: String? = nil,
        passphrase: String? = nil
    ) async throws {
        let normalizedHost = try normalizedHost(host)
        if let username {
            storeConnection(
                host: normalizedHost,
                port: port,
                username: username,
                password: password,
                privateKey: privateKey,
                passphrase: passphrase
            )
        }
        _ = try await connectInternal(
            host: normalizedHost,
            port: port,
            username: username,
            password: password,
            privateKey: privateKey,
            passphrase: passphrase,
            notifyOnNewHostKey: true
        )
    }
    
    func uploadFile(localURL: URL, remotePath: String, progressHandler: (@Sendable (Double) -> Void)?) async throws {
        let size = try localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        _ = try await uploadFileWithRetry(
            localURL: localURL,
            remotePath: remotePath,
            expectedSize: Int64(size),
            skipRemoteStat: false,
            progressHandler: progressHandler
        )
        progressHandler?(1.0)
    }
    
    private func normalizedDirectoryCacheKey(_ path: String) -> String {
        var clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.contains("//") {
            clean = clean.replacingOccurrences(of: "//", with: "/")
        }
        if clean.count > 1 && clean.hasSuffix("/") {
            clean.removeLast()
        }
        return clean
    }

    private func isDirectoryEnsured(_ path: String) -> Bool {
        let key = normalizedDirectoryCacheKey(path)
        return stateLock.withLock { _ensuredDirectories.contains(key) }
    }

    private func markDirectoryEnsured(_ path: String) {
        var current = normalizedDirectoryCacheKey(path)
        stateLock.withLock {
            while !current.isEmpty, current != "/" {
                let (inserted, _) = _ensuredDirectories.insert(current)
                if !inserted { break }
                let parent = (current as NSString).deletingLastPathComponent
                if parent == current { break }
                current = parent
            }
        }
    }

    func createDirectory(at path: String) async throws {
        guard let sftp = currentSFTPClient() else {
            throw BackupServiceError.connectionFailed
        }
        
        let normalizedPath = normalizedDirectoryCacheKey(path)
        guard !normalizedPath.isEmpty, normalizedPath != "/" else {
            return
        }
        if isDirectoryEnsured(normalizedPath) {
            return
        }

        // Önce hedef dizinin zaten var olup olmadığını kontrol et (router/chroot SFTP sunucularında /tmp üst dizin hatalarını önler)
        if (try? await sftp.getAttributes(at: normalizedPath)) != nil {
            markDirectoryEnsured(normalizedPath)
            logger.debug("SFTP directory already exists: \(normalizedPath)")
            return
        }
        
        // Hedef yoksa ve parent henüz doğrulanmadıysa parent directory'yi oluşturmayı dene
        let parentPath = (normalizedPath as NSString).deletingLastPathComponent
        if !parentPath.isEmpty && parentPath != "/" && parentPath != normalizedPath && !isDirectoryEnsured(parentPath) {
            do {
                try await createDirectory(at: parentPath)
            } catch {
                logger.warning("SFTP parent directory creation warning for \(parentPath): \(error.localizedDescription)")
            }
        }
        
        // Şimdi hedef directory'yi oluştur
        logger.debug("SFTP directory not found, creating: \(normalizedPath)")
        do {
            try await sftp.createDirectory(atPath: normalizedPath)
            markDirectoryEnsured(normalizedPath)
            logger.debug("SFTP directory created successfully: \(normalizedPath)")
        } catch {
            // Eşzamanlı başka bir worker oluşturmuş olabilir; tekrar kontrol et
            if (try? await sftp.getAttributes(at: normalizedPath)) != nil {
                markDirectoryEnsured(normalizedPath)
                return
            }
            logger.error("SFTP directory creation failed for \(normalizedPath): \(error.localizedDescription)")
            throw error
        }
    }

    func cancelCurrentTask() {
        logger.info("SFTP işlemi iptal ediliyor...")
        markCancelled()
        disconnect()
    }
    
    func listDirectory(at path: String) async throws -> [FileObject] {
        try await listDirectory(at: path, timeout: nil)
    }

    private func listDirectory(at path: String, timeout: TimeInterval?) async throws -> [FileObject] {
        guard let sftp = currentSFTPClient() else {
            throw BackupServiceError.connectionFailed
        }

        // Local function — avoids needing to name the Citadel entry type explicitly
        func fetch() async throws -> [FileObject] {
            let entries = try await sftp.listDirectory(atPath: path)
            return entries.flatMap(\.components)
                .filter { $0.filename != "." && $0.filename != ".." }
                .map { item in
                    var values: [URLResourceKey: Any] = [:]
                    let entryPath = BackupArchive.safeRemotePath(basePath: path, relativePath: item.filename)
                    values[.nameKey] = item.filename
                    values[.pathKey] = entryPath
                    values[.fileSizeKey] = Int64(item.attributes.size ?? 0)
                    let permissions = item.attributes.permissions ?? 0
                    let isDirectory = (permissions & 0o170000) == 0o040000
                    values[.fileResourceTypeKey] = isDirectory ? URLFileResourceType.directory : URLFileResourceType.regular
                    let modified = item.attributes.accessModificationTime?.modificationTime
                    values[.contentModificationDateKey] = modified
                    values[.creationDateKey] = modified
                    return FileObject(allValues: values)
                }
        }

        guard let timeout else {
            return try await fetch()
        }

        let timeoutError = makeSFTPError(.timeout)
        return try await withThrowingTaskGroup(of: [FileObject].self) { group in
            group.addTask { try await fetch() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw timeoutError
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func prefetchRemoteFileMap(at path: String, timeout: TimeInterval) async throws -> [String: Int64] {
        var allFiles: [String: Int64] = [:]

        func listAll(at currentPath: String, relativeTo basePath: String) async throws {
            let files = try await listDirectory(at: currentPath, timeout: timeout)
            markDirectoryEnsured(currentPath)
            for file in files {
                let relativePath = basePath.isEmpty ? file.name : "\(basePath)/\(file.name)"
                if BackupArchive.isReserved(relativePath: relativePath) {
                    continue
                }
                let childPath = currentPath == "/" ? "/\(file.name)" : "\(currentPath)/\(file.name)"
                if file.isDirectory {
                    markDirectoryEnsured(childPath)
                    try await listAll(at: childPath, relativeTo: relativePath)
                } else if file.name.contains(partialFileMarker) {
                    try? await deleteFile(at: childPath)
                    logger.info("Removed stale SFTP partial file: \(childPath)")
                } else {
                    allFiles[relativePath] = file.size
                }
            }
        }

        do {
            try await listAll(at: path, relativeTo: "")
        } catch where Self.isNoSuchFile(error) {
            // A new destination folder doesn't exist yet; uploads create it.
            logger.info("SFTP remote dir does not exist yet, treating as empty: \(path)")
            return [:]
        }
        return allFiles
    }
    
    func deleteFile(at path: String) async throws {
        guard let sftp = currentSFTPClient() else {
            throw BackupServiceError.connectionFailed
        }
        try await sftp.remove(at: path)
    }
    
    func disconnect() {
        Task { [weak self] in
            await self?.disconnectInternal()
        }
    }

    func disconnectAsync() async {
        await disconnectInternal()
    }

    func resolveEffectiveRemotePath(destinationPath: String, sourcePath: String) async throws -> String {
        let isPhotosSource = sourcePath == "PHOTOS_LIBRARY"
        let sourceFolderName = URL(fileURLWithPath: sourcePath).lastPathComponent
        let relativeRemoteBase = normalizedRemoteBase(
            destinationPath: destinationPath,
            fallback: isPhotosSource ? "photos" : sourceFolderName,
            allowRelative: true
        )
        return try await resolveRemoteBase(relativeRemoteBase)
    }
    
    @MainActor
    func updateBackgroundMode(isBackground: Bool) {
        guard isBackground else {
            backgroundTaskCoordinator.end()
            return
        }
        if isBackupRunActive || currentSFTPClient() != nil {
            backgroundTaskCoordinator.begin()
        }
    }

    func performBackup(
        host: String,
        port: Int,
        username: String,
        password: String,
        privateKey: String? = nil,
        passphrase: String? = nil,
        sourcePath: String,
        destinationPath: String,
        mediaType: MediaType,
        includeICloudAssets: Bool,
        options: BackupExecutionOptions = .defaults,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> FTPService.SyncResult {
        resetCancellation()
        if !options.isDryRun {
            isBackupRunActive = true
        }
        defer {
            isBackupRunActive = false
            backgroundTaskCoordinator.end()
        }
        let normalizedHost = try normalizedHost(host)
        storeConnection(
            host: normalizedHost,
            port: port,
            username: username,
            password: password,
            privateKey: privateKey,
            passphrase: passphrase
        )
        try await connect(
            host: normalizedHost,
            port: port,
            username: username,
            password: password,
            privateKey: privateKey,
            passphrase: passphrase
        )
        defer { disconnect() }
        
        let isPhotosSource = sourcePath == "PHOTOS_LIBRARY"
        let sourceURL = URL(fileURLWithPath: sourcePath)
        let effectiveRemotePath = try await resolveEffectiveRemotePath(
            destinationPath: destinationPath,
            sourcePath: sourcePath
        )
        let checkpointID = makeResumeCheckpointID(
            host: normalizedHost,
            port: port,
            username: username,
            sourcePath: isPhotosSource ? "PHOTOS_LIBRARY" : sourcePath,
            destinationPath: effectiveRemotePath,
            mediaType: mediaType
        )

        let engine = SFTPSyncEngine(
            prefetchRemoteFiles: { [weak self] path in
                guard let self else { return [:] }
                return try await self.prefetchRemoteFileMap(at: path, timeout: self.prefetchTimeoutSeconds)
            },
            createDirectory: { [weak self] path in
                guard let self else { return }
                try await self.createDirectory(at: path)
            },
            deleteFile: { [weak self] path in
                guard let self else { return }
                try await self.deleteFile(at: path)
            },
            archiveFile: { [weak self] sourcePath, destinationPath in
                guard let self else { throw BackupServiceError.connectionFailed }
                try await self.archiveFile(from: sourcePath, to: destinationPath)
            },
            uploadFile: { [weak self] localURL, remotePath, expectedSize, skipRemoteStat, progressHandler in
                guard let self else { return false }
                return try await self.uploadFileWithRetry(
                    localURL: localURL,
                    remotePath: remotePath,
                    expectedSize: expectedSize,
                    skipRemoteStat: skipRemoteStat,
                    progressHandler: progressHandler
                )
            },
            verifyUpload: { [weak self] localURL, remotePath in
                guard let self else { throw BackupServiceError.connectionFailed }
                try await self.verifyUploadChecksum(localURL: localURL, remotePath: remotePath)
            },
            beginTransferBackgroundTask: { [weak self] in
                self?.beginTransferBackgroundTask()
            },
            endTransferBackgroundTask: { [weak self] in
                self?.endTransferBackgroundTask()
            },
            isCancelled: { [weak self] in
                return self?.isCancelledState() ?? false
            },
            loadCheckpoint: { [weak self] in
                guard let self else { return [] }
                return await self.resumeCheckpointStore.load(id: checkpointID)
            },
            markCheckpoint: { [weak self] relativePath in
                guard let self else { return }
                await self.resumeCheckpointStore.mark(id: checkpointID, item: relativePath)
            },
            clearCheckpoint: { [weak self] in
                guard let self else { return }
                await self.resumeCheckpointStore.clear(id: checkpointID)
            }
        )

        if isPhotosSource {
            logger.info("SFTP health-check host=\(normalizedHost):\(port), source=PHOTOS_LIBRARY, remote=\(effectiveRemotePath)")
            logger.info("SFTP photos remote dir: \(effectiveRemotePath)")
            let result = try await engine.syncBackupPhotoLibrary(
                mediaType: mediaType,
                remotePath: effectiveRemotePath,
                includeICloudAssets: includeICloudAssets,
                options: options,
                progressHandler: progressHandler
            )
            if !options.isDryRun {
                try await uploadManifest(syncResult: result, remoteBasePath: effectiveRemotePath, options: options)
            }
            return result
        }

        logger.info("SFTP health-check host=\(normalizedHost):\(port), source=FOLDER, remote=\(effectiveRemotePath)")
        logger.info("SFTP folder remote dir: \(effectiveRemotePath)")
        let result = try await engine.syncUploadDirectory(
            localURL: sourceURL,
            remotePath: effectiveRemotePath,
            options: options,
            progressHandler: progressHandler
        )
        if !options.isDryRun {
            try await uploadManifest(syncResult: result, remoteBasePath: effectiveRemotePath, options: options)
        }
        return result
    }

    func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await ensureConnected()
        guard let sftp = currentSFTPClient() else {
            throw makeSFTPError(.connection)
        }
        FileManager.default.createFile(atPath: localURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: localURL)
        defer { try? handle.close() }

        try await sftp.withFile(filePath: remotePath, flags: .read) { remoteFile in
            var offset: UInt64 = 0
            while true {
                try Task.checkCancellation()
                do {
                    let buffer = try await remoteFile.read(from: offset, length: Self.downloadChunkSize)
                    guard buffer.readableBytes > 0 else { break }
                    try handle.write(contentsOf: Data(buffer.readableBytesView))
                    offset += UInt64(buffer.readableBytes)
                } catch let status as SFTPMessage.Status where status.errorCode == .eof {
                    break
                } catch SFTPError.errorStatus(let status) where status.errorCode == .eof {
                    break
                }
            }
        }
    }

    private func verifyUploadChecksum(localURL: URL, remotePath: String) async throws {
        guard let sftp = currentSFTPClient() else {
            throw makeSFTPError(.connection)
        }

        let remoteChecksum = try await sftp.withFile(filePath: remotePath, flags: .read) { remoteFile in
            var remoteHasher = SHA256()
            var offset: UInt64 = 0
            while true {
                let buffer = try await remoteFile.read(from: offset, length: 256 * 1024)
                guard buffer.readableBytes > 0 else { break }
                remoteHasher.update(data: Data(buffer.readableBytesView))
                offset += UInt64(buffer.readableBytes)
            }
            return remoteHasher.finalize().map { String(format: "%02x", $0) }.joined()
        }

        let localChecksum = try await BackupChecksum.sha256Async(of: localURL)
        guard localChecksum == remoteChecksum else {
            throw BackupIntegrityError.checksumMismatch(path: remotePath)
        }
    }

    private func archiveFile(from sourcePath: String, to destinationPath: String) async throws {
        guard let sftp = currentSFTPClient() else {
            throw makeSFTPError(.connection)
        }
        let parentPath = (destinationPath as NSString).deletingLastPathComponent
        if !parentPath.isEmpty && parentPath != "/" {
            try await createDirectory(at: parentPath)
        }
        try await sftp.rename(at: sourcePath, to: destinationPath)
    }

    private func uploadManifest(syncResult: FTPService.SyncResult, remoteBasePath: String, options: BackupExecutionOptions) async throws {
        let manifest = """
        {
          "generatedAt": "\(ISO8601DateFormatter().string(from: Date()))",
          "newFiles": \(syncResult.newFiles),
          "updatedFiles": \(syncResult.updatedFiles),
          "skippedFiles": \(syncResult.skippedFiles),
          "deletedFiles": \(syncResult.deletedFiles),
          "verifiedFiles": \(syncResult.verifiedFiles),
          "totalBytes": \(syncResult.totalBytes),
          "deletionPolicy": "\(options.deletionPolicy.rawValue)",
          "checksumMode": "\(options.checksumMode.rawValue)"
        }
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("backupflow_manifest_\(UUID().uuidString).json")
        try manifest.data(using: .utf8)?.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let remotePath = remoteBasePath.hasSuffix("/") ? remoteBasePath + ".backupflow_manifest.json" : "\(remoteBasePath)/.backupflow_manifest.json"
        try await uploadFile(localURL: url, remotePath: remotePath, progressHandler: nil)
    }

    private func normalizedRemoteBase(
        destinationPath: String,
        fallback: String,
        allowRelative: Bool
    ) -> String {
        let trimmed = destinationPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTrimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeFallback = fallbackTrimmed.isEmpty ? "backup" : fallbackTrimmed

        guard !trimmed.isEmpty, trimmed != "/" else {
            return safeFallback
        }
        var path = trimmed
        if !allowRelative && !path.hasPrefix("/") {
            path = "/" + path
        }
        while path.contains("//") {
            path = path.replacingOccurrences(of: "//", with: "/")
        }
        if path.hasSuffix("/") {
            path.removeLast()
        }
        return path.isEmpty ? safeFallback : path
    }

    private func resolveRemoteBase(_ basePath: String) async throws -> String {
        let trimmed = basePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "backup"
        }
        if trimmed.hasPrefix("/") {
            return trimmed
        }
        guard let sftp = currentSFTPClient() else {
            return trimmed
        }
        do {
            let home = try await sftp.getRealPath(atPath: ".")
            let homeTrimmed = home.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !homeTrimmed.isEmpty else {
                return trimmed
            }
            var combined = homeTrimmed.hasSuffix("/") ? homeTrimmed + trimmed : "\(homeTrimmed)/\(trimmed)"
            while combined.contains("//") {
                combined = combined.replacingOccurrences(of: "//", with: "/")
            }
            if combined.hasSuffix("/") {
                combined.removeLast()
            }
            return combined
        } catch {
            logger.error("SFTP realpath lookup failed, using relative path: \(error.localizedDescription)")
            return trimmed
        }
    }

    private func makeResumeCheckpointID(
        host: String,
        port: Int,
        username: String,
        sourcePath: String,
        destinationPath: String,
        mediaType: MediaType
    ) -> String {
        [
            "host=\(host.lowercased())",
            "port=\(port)",
            "user=\(username.lowercased())",
            "source=\(sourcePath)",
            "dest=\(destinationPath)",
            "media=\(mediaType.rawValue)"
        ].joined(separator: "|")
    }

    private func storeConnection(
        host: String,
        port: Int,
        username: String,
        password: String?,
        privateKey: String?,
        passphrase: String?
    ) {
        connectionLock.lock()
        lastConnection = StoredConnection(
            host: host,
            port: port,
            username: username,
            password: password,
            privateKey: privateKey,
            passphrase: passphrase
        )
        connectionLock.unlock()
    }

    private func fetchConnection() -> StoredConnection? {
        connectionLock.lock()
        let value = lastConnection
        connectionLock.unlock()
        return value
    }

    private func setClients(ssh: SSHClient?, sftp: SFTPClient?) {
        stateLock.lock()
        sshClient = ssh
        sftpClient = sftp
        stateLock.unlock()
    }

    private func currentSFTPClient() -> SFTPClient? {
        stateLock.lock()
        let sftp = sftpClient
        stateLock.unlock()
        return sftp
    }

    private func currentSSHClient() -> SSHClient? {
        stateLock.lock()
        let ssh = sshClient
        stateLock.unlock()
        return ssh
    }

    func clearStoredConnection() {
        connectionLock.lock()
        lastConnection = nil
        connectionLock.unlock()
    }

    private func disconnectInternal() async {
        let ssh: SSHClient?
        let sftp: SFTPClient?
        (ssh, sftp) = stateLock.withLock {
            let currentSSH = sshClient
            let currentSFTP = sftpClient
            sshClient = nil
            sftpClient = nil
            _ensuredDirectories.removeAll()
            return (currentSSH, currentSFTP)
        }

        clearStoredConnection()

        if let sftp {
            try? await sftp.close()
        }
        if let ssh {
            try? await ssh.close()
        }
    }

    private func ensureConnected() async throws {
        if isCancelledState() {
            throw BackupServiceError.cancelled
        }
        let isAlive = (currentSSHClient()?.isConnected == true) && (currentSFTPClient()?.isActive == true)
        if isAlive {
            return
        }
        logger.info("SFTP session not alive, reconnecting...")
        guard let conn = fetchConnection() else {
            throw makeSFTPError(.connection)
        }
        _ = try await connectInternal(
            host: conn.host,
            port: conn.port,
            username: conn.username,
            password: conn.password,
            privateKey: conn.privateKey,
            passphrase: conn.passphrase,
            notifyOnNewHostKey: false
        )
    }

    private func remoteFileSize(at path: String) async throws -> Int64? {
        guard let sftp = currentSFTPClient() else {
            throw makeSFTPError(.connection)
        }
        do {
            let attrs = try await sftp.getAttributes(at: path)
            return attrs.size.map(Int64.init)
        } catch where Self.isNoSuchFile(error) {
            return nil
        }
    }

    /// Citadel reports a missing path either wrapped in SFTPError or as a bare status.
    private static func isNoSuchFile(_ error: Error) -> Bool {
        if let status = error as? SFTPMessage.Status {
            return status.errorCode == .noSuchFile
        }
        if case .errorStatus(let status)? = error as? SFTPError {
            return status.errorCode == .noSuchFile
        }
        return false
    }

    private func prepareCurrentUpload(
        localURL: URL,
        expectedSize: Int64,
        progressHandler: ((Double) -> Void)?
    ) {
        stateLock.lock()
        _currentFile = localURL.lastPathComponent
        _progress = 0
        _currentFileBytesTransferred = 0
        _currentFileTotalBytes = expectedSize
        _transferSpeedBytesPerSecond = 0
        lastProgressSample = (Date(), 0)
        currentUploadProgressHandler = progressHandler
        stateLock.unlock()

        progressHandler?(0.0)
    }

    private func updateCurrentUploadProgress(bytesSent: Int64, totalBytes: Int64) {
        let now = Date()
        let safeTotal = max(totalBytes, 0)
        let safeBytes = max(0, min(bytesSent, safeTotal > 0 ? safeTotal : bytesSent))
        let safeProgress = safeTotal > 0 ? Double(safeBytes) / Double(safeTotal) : 0
        var handler: ((Double) -> Void)?

        stateLock.lock()
        if let sample = lastProgressSample {
            let elapsed = now.timeIntervalSince(sample.date)
            let delta = safeBytes - sample.bytes
            if elapsed > 0.35, delta >= 0 {
                _transferSpeedBytesPerSecond = Double(delta) / elapsed
                lastProgressSample = (now, safeBytes)
            }
        } else {
            lastProgressSample = (now, safeBytes)
        }

        _progress = min(max(safeProgress, 0), 1)
        _currentFileBytesTransferred = safeBytes
        _currentFileTotalBytes = safeTotal
        handler = currentUploadProgressHandler
        let progress = _progress
        stateLock.unlock()

        handler?(progress)
    }

    private func temporaryRemotePath(for finalPath: String) -> String {
        "\(finalPath)\(partialFileMarker)\(UUID().uuidString.prefix(8).lowercased())"
    }

    private func uploadLocalFile(
        localURL: URL,
        remotePath: String,
        expectedSize: Int64,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws {
        guard let sftp = currentSFTPClient() else {
            throw makeSFTPError(.connection)
        }
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }

        let fileName = (remotePath as NSString).lastPathComponent
        let parentPath = (remotePath as NSString).deletingLastPathComponent
        let temporaryPath = temporaryRemotePath(for: remotePath)
        let chunkSize = Self.uploadChunkSize
        let maxInFlight = Self.maxInFlightWrites
        
        logger.debug("SFTP uploading file: \(fileName) to \(parentPath)")
        
        do {
            try await sftp.withFile(
                filePath: temporaryPath,
                flags: [.write, .create, .truncate]
            ) { remoteFile in
                var readOffset: UInt64 = 0
                var completedBytes: UInt64 = 0
                var reachedEOF = false

                func readNextChunk() throws -> (offset: UInt64, buffer: ByteBuffer, count: Int)? {
                    guard !reachedEOF else { return nil }
                    let chunk: Data? = try autoreleasepool {
                        try handle.read(upToCount: chunkSize)
                    }
                    guard let chunk, !chunk.isEmpty else {
                        reachedEOF = true
                        return nil
                    }
                    let chunkOffset = readOffset
                    readOffset += UInt64(chunk.count)
                    var buffer = ByteBufferAllocator().buffer(capacity: chunk.count)
                    buffer.writeBytes(chunk)
                    return (chunkOffset, buffer, chunk.count)
                }

                try await withThrowingTaskGroup(of: Int.self) { group in
                    for _ in 0..<maxInFlight {
                        if self.isCancelledState() {
                            group.cancelAll()
                            throw BackupServiceError.cancelled
                        }
                        guard let next = try readNextChunk() else { break }
                        group.addTask {
                            try await remoteFile.write(next.buffer, at: next.offset)
                            return next.count
                        }
                    }

                    while let writtenCount = try await group.next() {
                        if self.isCancelledState() {
                            group.cancelAll()
                            throw BackupServiceError.cancelled
                        }
                        completedBytes += UInt64(writtenCount)
                        let safeProgress = expectedSize > 0
                            ? min(max(Double(completedBytes) / Double(expectedSize), 0.0), 1.0)
                            : 0.0
                        progressHandler?(safeProgress)
                        await self.updateCurrentUploadProgress(bytesSent: Int64(completedBytes), totalBytes: expectedSize)

                        if let next = try readNextChunk() {
                            group.addTask {
                                try await remoteFile.write(next.buffer, at: next.offset)
                                return next.count
                            }
                        }
                    }
                }

                if self.isCancelledState() {
                    throw BackupServiceError.cancelled
                }
            }

            if self.isCancelledState() {
                try? await sftp.remove(at: temporaryPath)
                throw BackupServiceError.cancelled
            }

            do {
                try await sftp.rename(at: temporaryPath, to: remotePath)
            } catch {
                // SFTP v3 rename fails if destination already exists; remove target and retry atomically
                try? await sftp.remove(at: remotePath)
                try await sftp.rename(at: temporaryPath, to: remotePath)
            }
            logger.debug("SFTP upload successful: \(fileName)")
        } catch {
            try? await sftp.remove(at: temporaryPath)
            logger.error("SFTP upload failed for \(fileName): \(error.localizedDescription)")
            throw error
        }
    }

    private func uploadFileWithRetry(
        localURL: URL,
        remotePath: String,
        expectedSize: Int64,
        skipRemoteStat: Bool,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Bool {
        let retryDelays: [TimeInterval] = [5, 10, 10]
        
        for attempt in 0..<retryDelays.count {
            if isCancelledState() {
                throw BackupServiceError.cancelled
            }
            
            try await ensureConnected()
            
            if !skipRemoteStat {
                if let remoteSize = try await remoteFileSize(at: remotePath) {
                    if remoteSize == expectedSize {
                        logger.info("SFTP remote file already uploaded, skipping")
                        prepareCurrentUpload(localURL: localURL, expectedSize: expectedSize, progressHandler: progressHandler)
                        updateCurrentUploadProgress(bytesSent: expectedSize, totalBytes: expectedSize)
                        return false
                    } else if remoteSize > 0 {
                        try? await deleteFile(at: remotePath)
                    }
                }
            }
            
            do {
                prepareCurrentUpload(localURL: localURL, expectedSize: expectedSize, progressHandler: progressHandler)
                try await uploadLocalFile(
                    localURL: localURL,
                    remotePath: remotePath,
                    expectedSize: expectedSize,
                    progressHandler: progressHandler
                )
                updateCurrentUploadProgress(bytesSent: expectedSize, totalBytes: expectedSize)
                return true
            } catch {
                logger.warning("SFTP upload attempt \(attempt + 1) failed: \(error.localizedDescription)")
                await disconnectInternal()
                if attempt == retryDelays.count - 1 {
                    throw classifySFTPError(error, defaultKind: .fileOperation)
                }
                logger.info("SFTP retrying after \(retryDelays[attempt])s")
                await waitForReachable(timeout: retryDelays[attempt])
                continue
            }
        }
        
        throw makeSFTPError(.fileOperation)
    }

    private func waitForReachable(timeout: TimeInterval) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "com.backupflow.sftp.reachability")
            let resumptionManager = VoidResumptionManager(continuation)

            monitor.pathUpdateHandler = { path in
                if path.status == .satisfied {
                    Task { @MainActor in
                        if resumptionManager.resume() {
                            monitor.cancel()
                        }
                    }
                }
            }

            monitor.start(queue: queue)

            queue.asyncAfter(deadline: .now() + timeout) {
                Task { @MainActor in
                    if resumptionManager.resume() {
                        monitor.cancel()
                    }
                }
            }
        }
    }

    static func makeAuthenticationMethod(
        username: String,
        password: String?,
        privateKey: String?,
        passphrase: String?
    ) throws -> SSHAuthenticationMethod {
        if let rawKey = privateKey?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKey.isEmpty {
            return try SSHPrivateKeyParser.makeAuthenticationMethod(
                username: username,
                rawKey: rawKey,
                passphrase: passphrase
            )
        }

        guard let password else {
            throw makeSFTPError(.authentication)
        }
        return .passwordBased(username: username, password: password)
    }

    private func connectInternal(
        host: String,
        port: Int,
        username: String?,
        password: String?,
        privateKey: String? = nil,
        passphrase: String? = nil,
        notifyOnNewHostKey: Bool
    ) async throws -> SFTPHostKeyResult? {
        guard let username else {
            throw makeSFTPError(.authentication)
        }

        let authMethod = try Self.makeAuthenticationMethod(
            username: username,
            password: password,
            privateKey: privateKey,
            passphrase: passphrase
        )

        let authLabel = privateKey != nil ? "privateKey" : "password"
        debugLog("🔐 SFTP connecting to \(host):\(port) as \(username) (auth: \(authLabel))")

        // Trigger iOS Local Network permission & surface LAN/VPN routing errors
        // before Citadel's NIOPosix ClientBootstrap opens a raw BSD socket.
        try await preflightTCPConnection(host: host, port: port)

        let hostKeyValidator = SFTPHostKeyValidator(host: host, port: port)
        do {
            await disconnectInternal()

            var settings = SSHClientSettings(
                host: host,
                port: port,
                authenticationMethod: { authMethod },
                hostKeyValidator: .custom(hostKeyValidator)
            )
            settings.algorithms = SSHAlgorithms()
            settings.connectTimeout = .seconds(20)

            let ssh = try await SSHClient.connect(to: settings)
            let sftp = try await Self.openSFTPWithTimeout(on: ssh, seconds: 12)
            setClients(ssh: ssh, sftp: sftp)
            debugLog("✅ SFTP connected and subsystem opened: \(host):\(port)")
        } catch {
            debugLog("❌ SFTP connect failed (\(host):\(port)): \(String(reflecting: error))")
            await disconnectInternal()
            throw classifySFTPError(error, defaultKind: .connection)
        }

        let validationOutcome = hostKeyValidator.outcome
        let hostKeyResult = SFTPHostKeyResult(
            isNewHostKey: validationOutcome?.isNewHostKey ?? false,
            fingerprint: validationOutcome?.fingerprint
        )
        if notifyOnNewHostKey, hostKeyResult.isNewHostKey {
            await sendHostKeyNotification(fingerprint: hostKeyResult.fingerprint)
        }

        return hostKeyResult
    }

    private enum SubsystemRaceOutcome<Value: Sendable>: Sendable {
        case opened(Value)
        case timedOut
    }

    static func runWithSubsystemTimeout<T: Sendable>(
        seconds: TimeInterval,
        onTimeoutClose: @escaping @Sendable () async -> Void,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: SubsystemRaceOutcome<T>.self) { group in
            group.addTask {
                .opened(try await operation())
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
                await onTimeoutClose()
                return .timedOut
            }

            guard let first = try await group.next() else {
                throw makeSFTPError(.unavailable)
            }
            group.cancelAll()
            switch first {
            case .opened(let value):
                return value
            case .timedOut:
                throw makeSFTPError(.unavailable)
            }
        }
    }

    private static func openSFTPWithTimeout(on ssh: SSHClient, seconds: TimeInterval) async throws -> SFTPClient {
        final class UncheckedSSHBox: @unchecked Sendable {
            let client: SSHClient
            init(_ client: SSHClient) { self.client = client }
        }
        let box = UncheckedSSHBox(ssh)
        return try await runWithSubsystemTimeout(
            seconds: seconds,
            onTimeoutClose: {
                try? await box.client.close()
            },
            operation: {
                try await box.client.openSFTP()
            }
        )
    }

    private enum PreflightOutcome: Sendable {
        case success
        case timedOut
        case failed(details: String, error: NWError?)
    }

    private nonisolated final class PreflightState: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<PreflightOutcome, Never>?
        private let connection: NWConnection

        init(connection: NWConnection, continuation: CheckedContinuation<PreflightOutcome, Never>) {
            self.connection = connection
            self.continuation = continuation
        }

        func finish(_ outcome: PreflightOutcome) {
            lock.lock()
            guard let cont = continuation else {
                lock.unlock()
                return
            }
            continuation = nil
            lock.unlock()

            connection.stateUpdateHandler = nil
            connection.cancel()
            cont.resume(returning: outcome)
        }
    }

    private func preflightTCPConnection(host: String, port: Int) async throws {
        guard (1...65535).contains(port), let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw makeSFTPError(.connection, details: "Invalid port: \(port)")
        }

        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "com.backupflow.sftp.preflight")

        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<PreflightOutcome, Never>) in
            let state = PreflightState(connection: connection, continuation: continuation)

            connection.stateUpdateHandler = { connState in
                switch connState {
                case .ready:
                    state.finish(.success)
                case .waiting(let error):
                    debugLog("⚠️ SFTP preflight waiting (\(host):\(port)): \(error.localizedDescription)")
                    // Local network permission denied or no route surfaces immediately in .waiting
                    if case .posix(let code) = error, code == .EPERM || code == .EACCES || code == .ENETUNREACH || code == .EHOSTUNREACH {
                        state.finish(.failed(details: error.localizedDescription, error: error))
                    }
                case .failed(let error):
                    debugLog("❌ SFTP preflight failed (\(host):\(port)): \(error.localizedDescription)")
                    state.finish(.failed(details: error.localizedDescription, error: error))
                case .cancelled:
                    break
                default:
                    break
                }
            }

            connection.start(queue: queue)

            queue.asyncAfter(deadline: .now() + 6) {
                state.finish(.timedOut)
            }
        }

        switch outcome {
        case .success:
            return
        case .timedOut:
            throw makeSFTPError(.timeout, details: "TCP preflight timed out for \(host):\(port)")
        case .failed(let details, let error):
            throw makeSFTPError(.connection, details: details, underlying: error)
        }
    }

    private func beginTransferBackgroundTask() {
        let shouldStartImmediately: Bool = {
            if Thread.isMainThread {
                return MainActor.assumeIsolated { UIApplication.shared.applicationState != .active }
            }
            return DispatchQueue.main.sync { UIApplication.shared.applicationState != .active }
        }()
        guard shouldStartImmediately else { return }
        logger.info("SFTP background task started for transfer")
        backgroundTaskCoordinator.begin()
    }

    private func endTransferBackgroundTask() {
        logger.info("SFTP background task ended for transfer")
        backgroundTaskCoordinator.end()
    }

    private func handleBackgroundExpiration() {
        logger.warning("SFTP background time expired, cancelling transfer")
        cancelForBackgroundExpiration()
    }

    func cancelForBackgroundExpiration() {
        cancellationLock.lock()
        backgroundExpirationRequested = true
        isCancelled = true
        cancellationLock.unlock()
        disconnect()
    }

    func consumeBackgroundExpiration() -> Bool {
        cancellationLock.lock()
        defer {
            backgroundExpirationRequested = false
            cancellationLock.unlock()
        }
        return backgroundExpirationRequested
    }

    private func markCancelled() {
        cancellationLock.lock()
        defer { cancellationLock.unlock() }
        isCancelled = true
    }

    private func resetCancellation() {
        cancellationLock.lock()
        isCancelled = false
        backgroundExpirationRequested = false
        cancellationLock.unlock()
    }

    nonisolated private func isCancelledState() -> Bool {
        cancellationLock.lock()
        let value = isCancelled
        cancellationLock.unlock()
        return value
    }

    private func sendHostKeyNotification(fingerprint: String?) async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard settings.authorizationStatus == .authorized else {
            return
        }
        
        let content = UNMutableNotificationContent()
        content.title = "sftp.hostkey_title".localized
        if let fingerprint {
            content.body = String(format: "sftp.hostkey_message".localized, fingerprint)
        } else {
            content.body = "sftp.hostkey_message".localized
        }
        let request = UNNotificationRequest(
            identifier: "sftp-hostkey-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            logger.error("SFTP host key notification failed: \(error.localizedDescription)")
        }
    }
}

private final class SFTPBackgroundTaskCoordinator {
    private let lock = NSLock()
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    var onExpiration: (() -> Void)?
    
    func begin() {
        lock.lock()
        // Acquire the new task BEFORE ending the old one so BKSProcessAssertion refcount never drops to 0.
        let oldID = taskID
        let newID = UIApplication.shared.beginBackgroundTask(withName: "SFTPFileTransfer") { [weak self] in
            self?.handleExpiration()
        }
        taskID = newID
        if oldID != .invalid && oldID != newID {
            UIApplication.shared.endBackgroundTask(oldID)
        }
        lock.unlock()
    }
    
    func end() {
        lock.lock()
        endLocked()
        lock.unlock()
    }
    
    private func handleExpiration() {
        onExpiration?()
        end()
    }

    private func endLocked() {
        if taskID != .invalid {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
    }
}

private final class VoidResumptionManager: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resume() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if let c = continuation {
            continuation = nil
            c.resume()
            return true
        }
        return false
    }
}

// MARK: - SSH Private Key Parser (OpenSSH, PKCS#8, PKCS#1 RSA, SEC1 ECDSA)

enum SSHPrivateKeyParser {
    private static let ed25519OID: [UInt8] = [0x2B, 0x65, 0x70] // 1.3.101.112
    private static let rsaOID: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01] // 1.2.840.113549.1.1.1

    static func makeAuthenticationMethod(
        username: String,
        rawKey: String,
        passphrase: String?
    ) throws -> SSHAuthenticationMethod {
        let normalized = normalizePEM(rawKey)
        let decryptionKey = passphrase.flatMap { $0.isEmpty ? nil : $0.data(using: .utf8) }

        if normalized.contains("-----BEGIN ENCRYPTED PRIVATE KEY-----") {
            throw makeSFTPError(
                .authentication,
                details: "Encrypted PKCS#8 keys are not supported. Convert to OpenSSH format (ssh-keygen -p -m OPENSSH) or use an unencrypted PKCS#8 key."
            )
        }

        // 1. OpenSSH format (-----BEGIN OPENSSH PRIVATE KEY-----)
        if let cleanOpenSSH = extractCleanPEM(
            from: normalized,
            begin: "-----BEGIN OPENSSH PRIVATE KEY-----",
            end: "-----END OPENSSH PRIVATE KEY-----"
        ) {
            if let ed25519Key = try? Curve25519.Signing.PrivateKey(sshEd25519: cleanOpenSSH, decryptionKey: decryptionKey) {
                return .ed25519(username: username, privateKey: ed25519Key)
            }
            if let rsaKey = try? Insecure.RSA.PrivateKey(sshRsa: cleanOpenSSH, decryptionKey: decryptionKey) {
                return .rsa(username: username, privateKey: rsaKey)
            }
            if let ecdsaAuth = try? parseUnencryptedOpenSSHECDSA(pem: cleanOpenSSH, username: username) {
                return ecdsaAuth
            }
            throw makeSFTPError(
                .authentication,
                details: diagnoseOpenSSHFailure(pem: cleanOpenSSH, hasPassphrase: decryptionKey != nil)
            )
        }

        // 2. PKCS#8 format (-----BEGIN PRIVATE KEY-----): Ed25519, RSA, ECDSA (P256/P384/P521)
        if let pkcs8PEM = extractCleanPEM(
            from: normalized,
            begin: "-----BEGIN PRIVATE KEY-----",
            end: "-----END PRIVATE KEY-----"
        ), let der = decodePEMBody(pkcs8PEM, begin: "-----BEGIN PRIVATE KEY-----", end: "-----END PRIVATE KEY-----") {
            if let auth = try? parseECDSAPEM(pkcs8PEM, username: username) {
                return auth
            }
            if let auth = try parsePKCS8DER(der, username: username) {
                return auth
            }
            throw makeSFTPError(.authentication, details: "Unsupported PKCS#8 private key algorithm (supported: Ed25519, RSA, ECDSA P-256/P-384/P-521).")
        }

        // 3. Classic PKCS#1 RSA PEM (-----BEGIN RSA PRIVATE KEY-----)
        if let rsaPEM = extractCleanPEM(
            from: normalized,
            begin: "-----BEGIN RSA PRIVATE KEY-----",
            end: "-----END RSA PRIVATE KEY-----"
        ) {
            if normalized.contains("ENCRYPTED") || normalized.contains("DEK-Info:") {
                throw makeSFTPError(
                    .authentication,
                    details: "Encrypted legacy PEM RSA keys are not supported. Convert to OpenSSH format (ssh-keygen -p -m OPENSSH)."
                )
            }
            if let der = decodePEMBody(rsaPEM, begin: "-----BEGIN RSA PRIVATE KEY-----", end: "-----END RSA PRIVATE KEY-----"),
               let rsaKey = try? parsePKCS1RSADER(der) {
                return .rsa(username: username, privateKey: rsaKey)
            }
            throw makeSFTPError(.authentication, details: "Invalid PKCS#1 RSA private key.")
        }

        // 4. Classic SEC1 EC PEM (-----BEGIN EC PRIVATE KEY-----)
        if let ecPEM = extractCleanPEM(
            from: normalized,
            begin: "-----BEGIN EC PRIVATE KEY-----",
            end: "-----END EC PRIVATE KEY-----"
        ) {
            if let auth = try? parseECDSAPEM(ecPEM, username: username) {
                return auth
            }
            throw makeSFTPError(.authentication, details: "Invalid or unsupported EC private key (supported: P-256, P-384, P-521).")
        }

        throw makeSFTPError(.authentication, details: "Invalid or unsupported SSH private key (OpenSSH/PKCS#8/PEM for Ed25519, RSA, ECDSA).")
    }

    // MARK: - PEM Normalization

    private static func normalizePEM(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extracts a PEM block, strips extraneous whitespace/CR from the Base64 payload,
    /// and wraps lines at 64 characters (RFC 7468) so Citadel and swift-crypto PEM parsers
    /// never fail on CRLF, copy-paste spaces, or unwrapped lines.
    private static func extractCleanPEM(from text: String, begin: String, end: String) -> String? {
        guard let startRange = text.range(of: begin),
              let endRange = text.range(of: end, range: startRange.upperBound..<text.endIndex) else {
            return nil
        }
        let base64 = String(text[startRange.upperBound..<endRange.lowerBound].filter { !$0.isWhitespace })
        guard !base64.isEmpty else { return nil }
        var lines: [Substring] = []
        var idx = base64.startIndex
        while idx < base64.endIndex {
            let next = base64.index(idx, offsetBy: 64, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(base64[idx..<next])
            idx = next
        }
        return "\(begin)\n\(lines.joined(separator: "\n"))\n\(end)"
    }

    private static func decodePEMBody(_ cleanPEM: String, begin: String, end: String) -> Data? {
        guard let startRange = cleanPEM.range(of: begin),
              let endRange = cleanPEM.range(of: end, range: startRange.upperBound..<cleanPEM.endIndex) else {
            return nil
        }
        let base64 = cleanPEM[startRange.upperBound..<endRange.lowerBound].filter { !$0.isWhitespace }
        return Data(base64Encoded: String(base64))
    }

    // MARK: - ECDSA PEM (PKCS#8 & SEC1)

    private static func parseECDSAPEM(_ pem: String, username: String) throws -> SSHAuthenticationMethod? {
        if let p256 = try? P256.Signing.PrivateKey(pemRepresentation: pem) {
            return .p256(username: username, privateKey: p256)
        }
        if let p384 = try? P384.Signing.PrivateKey(pemRepresentation: pem) {
            return .p384(username: username, privateKey: p384)
        }
        if let p521 = try? P521.Signing.PrivateKey(pemRepresentation: pem) {
            return .p521(username: username, privateKey: p521)
        }
        return nil
    }

    // MARK: - PKCS#8 DER (Ed25519 & RSA)

    private static func parsePKCS8DER(_ der: Data, username: String) throws -> SSHAuthenticationMethod? {
        var root = DERReader(der)
        guard var seq = root.readSequence() else { return nil }
        guard seq.readInteger() != nil else { return nil } // version
        guard var algSeq = seq.readSequence(),
              let oid = algSeq.readOID() else { return nil }
        guard let privateKeyOctets = seq.readOctetString() else { return nil }

        if oid == ed25519OID {
            // RFC 8410 wraps the 32-byte Ed25519 seed inside a nested OCTET STRING.
            let seed: Data
            if privateKeyOctets.count == 32 {
                seed = privateKeyOctets
            } else {
                var inner = DERReader(privateKeyOctets)
                guard let nested = inner.readOctetString(), nested.count == 32 else { return nil }
                seed = nested
            }
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            return .ed25519(username: username, privateKey: key)
        }

        if oid == rsaOID {
            let rsaKey = try parsePKCS1RSADER(privateKeyOctets)
            return .rsa(username: username, privateKey: rsaKey)
        }

        return nil
    }

    // MARK: - PKCS#1 RSA DER -> OpenSSH ssh-rsa PEM (for Citadel)

    private static func parsePKCS1RSADER(_ der: Data) throws -> Insecure.RSA.PrivateKey {
        var root = DERReader(der)
        guard var seq = root.readSequence(),
              seq.readInteger() != nil, // version
              let n = seq.readInteger(),
              let e = seq.readInteger(),
              let d = seq.readInteger(),
              let p = seq.readInteger(),
              let q = seq.readInteger(),
              seq.readInteger() != nil, // d mod (p-1)
              seq.readInteger() != nil, // d mod (q-1)
              let iqmp = seq.readInteger() else {
            throw makeSFTPError(.authentication, details: "Invalid RSA DER structure.")
        }

        let openSSHPEM = buildUnencryptedOpenSSHRSAPEM(n: n, e: e, d: d, iqmp: iqmp, p: p, q: q)
        return try Insecure.RSA.PrivateKey(sshRsa: openSSHPEM, decryptionKey: nil)
    }

    private static func buildUnencryptedOpenSSHRSAPEM(
        n: Data, e: Data, d: Data, iqmp: Data, p: Data, q: Data
    ) -> String {
        func sshMPInt(_ raw: Data) -> Data {
            var bytes = Array(raw)
            while bytes.count > 1 && bytes[0] == 0x00 && (bytes[1] & 0x80) == 0 {
                bytes.removeFirst()
            }
            if let first = bytes.first, (first & 0x80) != 0 {
                bytes.insert(0x00, at: 0)
            }
            return Data(bytes)
        }

        func appendSSHString(_ data: Data, to out: inout Data) {
            var len = UInt32(data.count).bigEndian
            out.append(Data(bytes: &len, count: 4))
            out.append(data)
        }

        func appendSSHString(_ text: String, to out: inout Data) {
            appendSSHString(Data(text.utf8), to: &out)
        }

        let nMP = sshMPInt(n)
        let eMP = sshMPInt(e)
        let dMP = sshMPInt(d)
        let iqmpMP = sshMPInt(iqmp)
        let pMP = sshMPInt(p)
        let qMP = sshMPInt(q)

        var pubBlob = Data()
        appendSSHString("ssh-rsa", to: &pubBlob)
        appendSSHString(eMP, to: &pubBlob)
        appendSSHString(nMP, to: &pubBlob)

        var privBlob = Data()
        var check = UInt32(0x12345678).bigEndian
        privBlob.append(Data(bytes: &check, count: 4))
        privBlob.append(Data(bytes: &check, count: 4))
        appendSSHString("ssh-rsa", to: &privBlob)
        appendSSHString(nMP, to: &privBlob)
        appendSSHString(eMP, to: &privBlob)
        appendSSHString(dMP, to: &privBlob)
        appendSSHString(iqmpMP, to: &privBlob)
        appendSSHString(pMP, to: &privBlob)
        appendSSHString(qMP, to: &privBlob)
        appendSSHString("", to: &privBlob) // comment

        let padCount = (8 - (privBlob.count % 8)) % 8
        if padCount > 0 {
            for i in 1...padCount {
                privBlob.append(UInt8(i))
            }
        }

        var blob = Data("openssh-key-v1".utf8)
        blob.append(0x00)
        appendSSHString("none", to: &blob) // cipher
        appendSSHString("none", to: &blob) // kdf
        appendSSHString(Data(), to: &blob) // kdf options
        var keyCount = UInt32(1).bigEndian
        blob.append(Data(bytes: &keyCount, count: 4))
        appendSSHString(pubBlob, to: &blob)
        appendSSHString(privBlob, to: &blob)

        return "-----BEGIN OPENSSH PRIVATE KEY-----\n\(blob.base64EncodedString())\n-----END OPENSSH PRIVATE KEY-----"
    }

    // MARK: - OpenSSH ECDSA (Unencrypted) & Diagnostics

    private static func parseUnencryptedOpenSSHECDSA(pem: String, username: String) throws -> SSHAuthenticationMethod? {
        guard let data = decodePEMBody(pem, begin: "-----BEGIN OPENSSH PRIVATE KEY-----", end: "-----END OPENSSH PRIVATE KEY-----") else {
            return nil
        }
        var reader = SSHBinaryReader(data)
        guard reader.readMagic("openssh-key-v1"),
              let cipher = reader.readString(), cipher == "none",
              let kdf = reader.readString(), kdf == "none",
              reader.readBytes() != nil, // kdf options
              let keyCount = reader.readUInt32(), keyCount == 1,
              reader.readBytes() != nil, // public key blob
              let privBlob = reader.readBytes() else {
            return nil
        }

        var priv = SSHBinaryReader(privBlob)
        guard let c0 = priv.readUInt32(), let c1 = priv.readUInt32(), c0 == c1,
              let keyType = priv.readString(),
              priv.readString() != nil, // curve name
              priv.readBytes() != nil,  // public point Q
              let scalarRaw = priv.readBytes() else {
            return nil
        }

        func fixedScalar(_ raw: Data, size: Int) -> Data? {
            var bytes = Array(raw)
            while bytes.count > size && bytes.first == 0x00 {
                bytes.removeFirst()
            }
            guard bytes.count <= size else { return nil }
            if bytes.count < size {
                bytes.insert(contentsOf: repeatElement(0x00, count: size - bytes.count), at: 0)
            }
            return Data(bytes)
        }

        switch keyType {
        case "ecdsa-sha2-nistp256":
            guard let scalar = fixedScalar(scalarRaw, size: 32) else { return nil }
            return .p256(username: username, privateKey: try P256.Signing.PrivateKey(rawRepresentation: scalar))
        case "ecdsa-sha2-nistp384":
            guard let scalar = fixedScalar(scalarRaw, size: 48) else { return nil }
            return .p384(username: username, privateKey: try P384.Signing.PrivateKey(rawRepresentation: scalar))
        case "ecdsa-sha2-nistp521":
            guard let scalar = fixedScalar(scalarRaw, size: 66) else { return nil }
            return .p521(username: username, privateKey: try P521.Signing.PrivateKey(rawRepresentation: scalar))
        default:
            return nil
        }
    }

    private static func diagnoseOpenSSHFailure(pem: String, hasPassphrase: Bool) -> String {
        guard let data = decodePEMBody(pem, begin: "-----BEGIN OPENSSH PRIVATE KEY-----", end: "-----END OPENSSH PRIVATE KEY-----") else {
            return "Invalid OpenSSH private key (malformed Base64 payload)."
        }
        var reader = SSHBinaryReader(data)
        guard reader.readMagic("openssh-key-v1"),
              let cipher = reader.readString(),
              let kdf = reader.readString(),
              let kdfOptions = reader.readBytes() else {
            return "Invalid OpenSSH private key header."
        }
        if cipher != "none" && !hasPassphrase {
            return "Encrypted SSH key requires a passphrase."
        }
        if cipher != "none" && cipher != "aes128-ctr" && cipher != "aes256-ctr" {
            return "Unsupported OpenSSH cipher '\(cipher)'. Re-save with ssh-keygen -p -o or use an unencrypted key."
        }
        if kdf == "bcrypt" {
            var kdfReader = SSHBinaryReader(kdfOptions)
            _ = kdfReader.readBytes() // salt
            if let rounds = kdfReader.readUInt32(), rounds >= 32 {
                return "Unsupported OpenSSH bcrypt rounds (\(rounds); maximum supported is 31). Re-save with ssh-keygen -p -a 16."
            }
            if hasPassphrase {
                return "Incorrect passphrase or unsupported encrypted key type."
            }
        }
        return "Invalid or unsupported SSH private key (supported: Ed25519, RSA, ECDSA P-256/P-384/P-521)."
    }

    // MARK: - Minimal DER & SSH Binary Readers

    private struct DERReader {
        private let bytes: [UInt8]
        private var offset: Int = 0

        init(_ data: Data) {
            self.bytes = Array(data)
        }

        private mutating func readTLV() -> (tag: UInt8, content: Data)? {
            guard offset < bytes.count else { return nil }
            let tag = bytes[offset]
            offset += 1
            guard offset < bytes.count else { return nil }
            let firstLen = bytes[offset]
            offset += 1

            let length: Int
            if firstLen < 0x80 {
                length = Int(firstLen)
            } else {
                let count = Int(firstLen & 0x7F)
                guard count >= 1, count <= 4, offset + count <= bytes.count else { return nil }
                var value = 0
                for _ in 0..<count {
                    value = (value << 8) | Int(bytes[offset])
                    offset += 1
                }
                length = value
            }

            guard length >= 0, offset + length <= bytes.count else { return nil }
            let slice = Data(bytes[offset..<(offset + length)])
            offset += length
            return (tag, slice)
        }

        mutating func readSequence() -> DERReader? {
            guard let tlv = readTLV(), tlv.tag == 0x30 else { return nil }
            return DERReader(tlv.content)
        }

        mutating func readInteger() -> Data? {
            guard let tlv = readTLV(), tlv.tag == 0x02 else { return nil }
            return tlv.content
        }

        mutating func readOctetString() -> Data? {
            guard let tlv = readTLV(), tlv.tag == 0x04 else { return nil }
            return tlv.content
        }

        mutating func readOID() -> [UInt8]? {
            guard let tlv = readTLV(), tlv.tag == 0x06 else { return nil }
            return Array(tlv.content)
        }
    }

    private struct SSHBinaryReader {
        private let bytes: [UInt8]
        private var offset: Int = 0

        init(_ data: Data) {
            self.bytes = Array(data)
        }

        mutating func readMagic(_ magic: String) -> Bool {
            let expected = Array(magic.utf8) + [0x00]
            guard offset + expected.count <= bytes.count else { return false }
            let matched = Array(bytes[offset..<(offset + expected.count)]) == expected
            if matched { offset += expected.count }
            return matched
        }

        mutating func readUInt32() -> UInt32? {
            guard offset + 4 <= bytes.count else { return nil }
            let val = (UInt32(bytes[offset]) << 24)
                | (UInt32(bytes[offset + 1]) << 16)
                | (UInt32(bytes[offset + 2]) << 8)
                | UInt32(bytes[offset + 3])
            offset += 4
            return val
        }

        mutating func readBytes() -> Data? {
            guard let len = readUInt32() else { return nil }
            let count = Int(len)
            guard count >= 0, offset + count <= bytes.count else { return nil }
            let data = Data(bytes[offset..<(offset + count)])
            offset += count
            return data
        }

        mutating func readString() -> String? {
            guard let data = readBytes() else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }
}


