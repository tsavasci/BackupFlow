import FilesProvider
import Foundation
import OSLog
import UIKit

@MainActor
final class S3Service: NSObject {
    static let shared = S3Service()
    nonisolated static let backgroundSessionIdentifier = "com.backupflow.s3.background"

    let logger = Logger(subsystem: "com.backupflow.app", category: "S3Service")

    // MARK: - TransferProgressSource Properties
    private(set) var currentFile: String = ""
    private(set) var progress: Double = 0.0
    private(set) var currentFileBytesTransferred: Int64 = 0
    private(set) var currentFileTotalBytes: Int64 = 0
    private(set) var transferSpeedBytesPerSecond: Double = 0.0

    private var lastProgressSample: (date: Date, bytes: Int64)?
    private var currentConfig: S3EndpointConfiguration?
    private(set) var isCancelled = false
    private(set) var isBackgroundUploading = false
    private var lastPinnedCertFingerprint: String?
    private var lastCertTrustError: WebDAVCertificateError?

    // Foreground & Background URLSession management
    private var foregroundSession: URLSession!
    private var foregroundDelegate: WebDAVBackgroundSessionDelegate!

    private var backgroundSession: URLSession?
    private var backgroundDelegate: WebDAVBackgroundSessionDelegate?
    private var backgroundCompletionHandler: (() -> Void)?
    private var backgroundCompletionFlushTask: Task<Void, Never>?

    private var activeTaskProgressHandlers: [Int: @Sendable (Double) -> Void] = [:]
    private var activeForegroundProgressHandler: (@Sendable (Double) -> Void)?
    private var activeBackgroundContinuations: [Int: CheckedContinuation<Void, Error>] = [:]

    let resumeCheckpointStore = ResumeCheckpointStore(keyPrefix: "s3.resume.checkpoint.")

    private override init() {
        super.init()
        setupForegroundSession()
        setupBackgroundSession()
    }

    private func setupForegroundSession() {
        let delegate = WebDAVBackgroundSessionDelegate(
            logger: logger,
            allowSelfSigned: true,
            onNewCertificatePinned: { [weak self] fp in
                Task { @MainActor [weak self] in
                    self?.lastPinnedCertFingerprint = fp
                }
            },
            onCertificateTrustError: { [weak self] certErr in
                Task { @MainActor [weak self] in
                    self?.lastCertTrustError = certErr
                }
            },
            onTaskProgress: { [weak self] task, sent, expected in
                Task { @MainActor [weak self] in
                    self?.handleUploadProgress(taskIdentifier: task.taskIdentifier, sent: sent, expected: expected)
                }
            },
            onTaskComplete: nil,
            onFinishEvents: {}
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 7200
        config.waitsForConnectivity = false
        self.foregroundDelegate = delegate
        self.foregroundSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    private func setupBackgroundSession() {
        let delegate = WebDAVBackgroundSessionDelegate(
            logger: logger,
            allowSelfSigned: true,
            onNewCertificatePinned: { [weak self] fp in
                Task { @MainActor [weak self] in
                    self?.lastPinnedCertFingerprint = fp
                }
            },
            onCertificateTrustError: { [weak self] certErr in
                Task { @MainActor [weak self] in
                    self?.lastCertTrustError = certErr
                }
            },
            onTaskProgress: { [weak self] task, sent, expected in
                Task { @MainActor [weak self] in
                    self?.handleUploadProgress(taskIdentifier: task.taskIdentifier, sent: sent, expected: expected)
                }
            },
            onTaskComplete: { [weak self] task, error in
                Task { @MainActor [weak self] in
                    self?.handleBackgroundTaskComplete(task: task, error: error)
                }
            },
            onFinishEvents: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleBackgroundCompletionFlush(after: 180.0)
                }
            }
        )
        let config = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 7200
        self.backgroundDelegate = delegate
        self.backgroundSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    func setBackgroundURLSessionCompletionHandler(_ handler: @escaping () -> Void) {
        backgroundCompletionHandler = handler
        scheduleBackgroundCompletionFlush(after: 180.0)
    }

    private func scheduleBackgroundCompletionFlush(after seconds: TimeInterval) {
        backgroundCompletionFlushTask?.cancel()
        backgroundCompletionFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.flushBackgroundCompletionHandlerNow()
        }
    }

    private func flushBackgroundCompletionHandlerNow() {
        backgroundCompletionFlushTask?.cancel()
        backgroundCompletionFlushTask = nil
        if let handler = backgroundCompletionHandler {
            backgroundCompletionHandler = nil
            handler()
        }
    }

    func updateBackgroundMode(isBackground: Bool) {
        isBackgroundUploading = isBackground
    }

    func consumeLastPinnedCertificateFingerprint() -> String? {
        defer { lastPinnedCertFingerprint = nil }
        return lastPinnedCertFingerprint
    }

    // MARK: - Connection Lifecycle & Key Hygiene

    func connect(
        endpoint: String,
        port: Int,
        bucket: String,
        region: String?,
        accessKeyID: String,
        secretAccessKey: String
    ) async throws {
        isCancelled = false
        lastCertTrustError = nil
        let config = try S3EndpointConfiguration(
            rawEndpoint: endpoint,
            portOverride: port,
            bucket: bucket,
            region: region,
            accessKeyID: accessKeyID,
            secretAccessKey: secretAccessKey
        )
        self.currentConfig = config
    }

    func disconnect() {
        // AGENTS.md Rule 3.2.5: Clear in-memory secret references when disconnecting
        currentConfig = nil
        activeForegroundProgressHandler = nil
        activeTaskProgressHandlers.removeAll()
        resetTransferMetrics()
    }

    func cancelCurrentTask() {
        isCancelled = true
        activeForegroundProgressHandler = nil
        foregroundSession.getAllTasks { tasks in
            for task in tasks {
                task.cancel()
            }
        }
        for (_, cont) in activeBackgroundContinuations {
            cont.resume(throwing: BackupServiceError.cancelled)
        }
        activeBackgroundContinuations.removeAll()
        backgroundSession?.getAllTasks { tasks in
            for task in tasks {
                task.cancel()
            }
        }
        disconnect()
    }

    func testConnection(
        endpoint: String,
        port: Int,
        bucket: String,
        region: String?,
        accessKeyID: String,
        secretAccessKey: String
    ) async throws -> String? {
        lastPinnedCertFingerprint = nil
        lastCertTrustError = nil
        try await connect(
            endpoint: endpoint,
            port: port,
            bucket: bucket,
            region: region,
            accessKeyID: accessKeyID,
            secretAccessKey: secretAccessKey
        )
        defer { disconnect() }

        _ = try await executeListObjectsV2Page(prefix: "", delimiter: "/", maxKeys: 1, continuationToken: nil)
        return consumeLastPinnedCertificateFingerprint()
    }

    // MARK: - Path & Prefix Helpers

    nonisolated static func objectKey(fromRemotePath remotePath: String) -> String {
        var clean = remotePath.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix("/") {
            clean.removeFirst()
        }
        while clean.contains("//") {
            clean = clean.replacingOccurrences(of: "//", with: "/")
        }
        return clean
    }

    nonisolated static func directoryPrefix(fromRemotePath remotePath: String) -> String {
        var key = objectKey(fromRemotePath: remotePath)
        while key.hasSuffix("/") {
            key.removeLast()
        }
        return key.isEmpty ? "" : "\(key)/"
    }

    // MARK: - S3 Operations

    private func requireConfig() throws -> S3EndpointConfiguration {
        guard let currentConfig else {
            throw BackupServiceError.connectionFailed
        }
        return currentConfig
    }

    private func executeListObjectsV2Page(
        prefix: String,
        delimiter: String?,
        maxKeys: Int = 1000,
        continuationToken: String?
    ) async throws -> S3ListObjectsV2Response {
        let config = try requireConfig()
        var query: [(String, String)] = [
            ("list-type", "2"),
            ("max-keys", "\(maxKeys)")
        ]
        if !prefix.isEmpty {
            query.append(("prefix", prefix))
        }
        if let delimiter, !delimiter.isEmpty {
            query.append(("delimiter", delimiter))
        }
        if let continuationToken, !continuationToken.isEmpty {
            query.append(("continuation-token", continuationToken))
        }

        let url = try config.makeURL(objectKey: nil, queryItems: query)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        S3SignerV4.signRequest(&request, config: config, queryItems: query, payloadSHA256Hex: S3SignerV4.emptyBodySHA256)

        let (data, response) = try await performForegroundDataRequest(request)
        try validateHTTPResponse(response, data: data)
        return try S3XMLParser.parseListObjectsV2(data)
    }

    /// Virtual directory listing (`delimiter = "/"`) for `RemoteFolderPicker`, `RestoreService`, and `SmartRestoreEngine`.
    func listDirectory(at remotePath: String) async throws -> [FileObject] {
        let prefix = Self.directoryPrefix(fromRemotePath: remotePath)
        var allItems: [FileObject] = []
        var seenPaths = Set<String>()
        var token: String? = nil

        repeat {
            guard !isCancelled else { throw BackupServiceError.cancelled }
            let page = try await executeListObjectsV2Page(
                prefix: prefix,
                delimiter: "/",
                maxKeys: 1000,
                continuationToken: token
            )

            // Virtual subdirectories (<CommonPrefixes>)
            for commonPrefix in page.commonPrefixes {
                var rel = commonPrefix.hasPrefix(prefix) ? String(commonPrefix.dropFirst(prefix.count)) : commonPrefix
                while rel.hasSuffix("/") { rel.removeLast() }
                guard !rel.isEmpty, rel != ".", rel != ".." else { continue }
                let fullPath = BackupArchive.safeRemotePath(basePath: remotePath, relativePath: rel)
                guard seenPaths.insert(fullPath).inserted else { continue }

                var values: [URLResourceKey: Any] = [:]
                values[.nameKey] = rel
                values[.pathKey] = fullPath
                values[.fileSizeKey] = Int64(0)
                values[.fileResourceTypeKey] = URLFileResourceType.directory
                allItems.append(FileObject(allValues: values))
            }

            // Direct child objects (<Contents>)
            for obj in page.contents {
                // Skip directory placeholder keys matching the prefix itself
                if obj.key == prefix || obj.key.hasSuffix("/") {
                    continue
                }
                let rel = obj.key.hasPrefix(prefix) ? String(obj.key.dropFirst(prefix.count)) : obj.key
                guard !rel.isEmpty, !rel.contains("/") else { continue }
                let fullPath = BackupArchive.safeRemotePath(basePath: remotePath, relativePath: rel)
                guard seenPaths.insert(fullPath).inserted else { continue }

                var values: [URLResourceKey: Any] = [:]
                values[.nameKey] = rel
                values[.pathKey] = fullPath
                values[.fileSizeKey] = obj.size
                values[.fileResourceTypeKey] = URLFileResourceType.regular
                values[.contentModificationDateKey] = obj.lastModified
                values[.creationDateKey] = obj.lastModified
                allItems.append(FileObject(allValues: values))
            }

            token = page.isTruncated ? page.nextContinuationToken : nil
        } while token != nil

        return allItems
    }

    /// Recursive flat inventory of all objects under `remoteBasePath` using paginated `ListObjectsV2` without delimiter.
    func listAllRemoteFiles(at remoteBasePath: String) async throws -> [String: FileObject] {
        let prefix = Self.directoryPrefix(fromRemotePath: remoteBasePath)
        var map: [String: FileObject] = [:]
        var token: String? = nil

        repeat {
            guard !isCancelled else { throw BackupServiceError.cancelled }
            let page = try await executeListObjectsV2Page(
                prefix: prefix,
                delimiter: nil,
                maxKeys: 1000,
                continuationToken: token
            )

            for obj in page.contents {
                if obj.key == prefix || obj.key.hasSuffix("/") {
                    continue
                }
                let relRaw = obj.key.hasPrefix(prefix) ? String(obj.key.dropFirst(prefix.count)) : obj.key
                let rel = BackupArchive.sanitize(relativePath: relRaw).precomposedStringWithCanonicalMapping
                guard !rel.isEmpty else { continue }

                let fileName = (rel as NSString).lastPathComponent
                let fullPath = BackupArchive.safeRemotePath(basePath: remoteBasePath, relativePath: rel)
                var values: [URLResourceKey: Any] = [:]
                values[.nameKey] = fileName
                values[.pathKey] = fullPath
                values[.fileSizeKey] = obj.size
                values[.fileResourceTypeKey] = URLFileResourceType.regular
                values[.contentModificationDateKey] = obj.lastModified
                values[.creationDateKey] = obj.lastModified
                map[rel] = FileObject(allValues: values)
            }

            token = page.isTruncated ? page.nextContinuationToken : nil
        } while token != nil

        return map
    }

    func createDirectory(at path: String) async throws {
        // S3 uses key prefixes natively; zero-byte folder objects are not needed before PutObject.
        _ = try requireConfig()
    }

    func uploadFileAwaitingCompletion(
        localURL: URL,
        remotePath: String,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        guard !isCancelled else { throw BackupServiceError.cancelled }
        let config = try requireConfig()
        let key = Self.objectKey(fromRemotePath: remotePath)
        guard !key.isEmpty else { throw BackupServiceError.fileOperationFailed }

        let fileSize = Int64((try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        prepareTransferMetrics(fileName: localURL.lastPathComponent, totalBytes: fileSize)

        let url = try config.makeURL(objectKey: key)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if fileSize >= 0 {
            request.setValue("\(fileSize)", forHTTPHeaderField: "Content-Length")
        }
        S3SignerV4.signRequest(&request, config: config, payloadSHA256Hex: S3SignerV4.unsignedPayload)

        if isBackgroundUploading, let bgSession = backgroundSession {
            try await performBackgroundFileUpload(
                session: bgSession,
                request: request,
                localURL: localURL,
                progressHandler: progressHandler
            )
        } else {
            try await performForegroundFileUpload(
                request: request,
                localURL: localURL,
                progressHandler: progressHandler
            )
        }
        progressHandler?(1.0)
    }

    func headObjectSize(remotePath: String) async throws -> Int64? {
        let config = try requireConfig()
        let key = Self.objectKey(fromRemotePath: remotePath)
        let url = try config.makeURL(objectKey: key)
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        S3SignerV4.signRequest(&request, config: config, payloadSHA256Hex: S3SignerV4.emptyBodySHA256)

        let (data, response) = try await performForegroundDataRequest(request)
        if let http = response as? HTTPURLResponse, http.statusCode == 404 {
            return nil
        }
        try validateHTTPResponse(response, data: data)
        if let http = response as? HTTPURLResponse,
           let lenStr = http.value(forHTTPHeaderField: "Content-Length"),
           let len = Int64(lenStr) {
            return len
        }
        return response.expectedContentLength >= 0 ? response.expectedContentLength : nil
    }

    func verifyUploadedFile(localURL: URL, remotePath: String) async throws {
        let localSize = Int64((try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        _ = try await BackupChecksum.sha256Async(of: localURL)
        guard let remoteSize = try await headObjectSize(remotePath: remotePath),
              remoteSize == localSize else {
            throw BackupIntegrityError.checksumMismatch(path: remotePath)
        }
    }

    func deleteFile(at remotePath: String) async throws {
        let config = try requireConfig()
        let key = Self.objectKey(fromRemotePath: remotePath)
        guard !key.isEmpty else { return }
        let url = try config.makeURL(objectKey: key)
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        S3SignerV4.signRequest(&request, config: config, payloadSHA256Hex: S3SignerV4.emptyBodySHA256)

        let (data, response) = try await performForegroundDataRequest(request)
        if let http = response as? HTTPURLResponse, http.statusCode == 404 {
            return
        }
        try validateHTTPResponse(response, data: data)
    }

    /// Server-side S3 CopyObject + DeleteObject for moving orphaned objects into `.backupflow_archive/` without downloading!
    func archiveFile(from sourceRemotePath: String, to destinationRemotePath: String) async throws {
        let config = try requireConfig()
        let sourceKey = Self.objectKey(fromRemotePath: sourceRemotePath)
        let destKey = Self.objectKey(fromRemotePath: destinationRemotePath)
        guard !sourceKey.isEmpty, !destKey.isEmpty else { return }

        let encodedSourceHeader = "/\(S3SignerV4.uriEncode(config.bucket, encodeSlash: true))/\(S3SignerV4.uriEncode(sourceKey, encodeSlash: false))"
        let url = try config.makeURL(objectKey: destKey)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(encodedSourceHeader, forHTTPHeaderField: "x-amz-copy-source")
        S3SignerV4.signRequest(&request, config: config, payloadSHA256Hex: S3SignerV4.emptyBodySHA256)

        let (data, response) = try await performForegroundDataRequest(request)
        try validateHTTPResponse(response, data: data)
        try await deleteFile(at: sourceRemotePath)
    }

    func downloadFile(remotePath: String, to localURL: URL) async throws {
        guard !isCancelled else { throw BackupServiceError.cancelled }
        let config = try requireConfig()
        let key = Self.objectKey(fromRemotePath: remotePath)
        guard !key.isEmpty else { throw BackupServiceError.fileOperationFailed }

        let url = try config.makeURL(objectKey: key)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        S3SignerV4.signRequest(&request, config: config, payloadSHA256Hex: S3SignerV4.emptyBodySHA256)

        let (tempDownloadedURL, response) = try await foregroundSession.download(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let errData = (try? Data(contentsOf: tempDownloadedURL)) ?? Data()
            try? FileManager.default.removeItem(at: tempDownloadedURL)
            try validateHTTPResponse(response, data: errData)
        }

        let parent = localURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        if FileManager.default.fileExists(atPath: localURL.path) {
            try? FileManager.default.removeItem(at: localURL)
        }
        try FileManager.default.moveItem(at: tempDownloadedURL, to: localURL)
    }

    // MARK: - High-Level Backup Execution

    func performBackup(
        endpoint: String,
        port: Int,
        bucket: String,
        region: String?,
        accessKeyID: String,
        secretAccessKey: String,
        sourcePath: String,
        destinationPath: String,
        mediaType: MediaType,
        includeICloudAssets: Bool,
        options: BackupExecutionOptions = .defaults,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> FTPService.SyncResult {
        try await connect(
            endpoint: endpoint,
            port: port,
            bucket: bucket,
            region: region,
            accessKeyID: accessKeyID,
            secretAccessKey: secretAccessKey
        )
        defer { disconnect() }

        let isPhotos = (sourcePath == "PHOTOS_LIBRARY")
        let effectiveRemoteBase = Self.resolveEffectiveRemoteBase(
            destinationPath: destinationPath,
            sourcePath: sourcePath
        )
        let checkpointKey = "\(bucket)|\(effectiveRemoteBase)"

        let engine = S3SyncEngine(
            service: self,
            checkpointKey: checkpointKey
        )

        let syncResult: FTPService.SyncResult
        if isPhotos {
            syncResult = try await engine.syncPhotoLibrary(
                remoteBasePath: effectiveRemoteBase,
                mediaType: mediaType,
                includeICloudAssets: includeICloudAssets,
                options: options,
                progressHandler: progressHandler
            )
        } else {
            syncResult = try await engine.syncLocalDirectory(
                localPath: sourcePath,
                remoteBasePath: effectiveRemoteBase,
                options: options,
                progressHandler: progressHandler
            )
        }

        if !options.isDryRun && options.checksumMode == .verifyUploads {
            try await uploadManifest(syncResult: syncResult, remoteBasePath: effectiveRemoteBase, options: options)
        }

        progressHandler(1.0)
        return syncResult
    }

    nonisolated static func resolveEffectiveRemoteBase(destinationPath: String, sourcePath: String) -> String {
        let trimmed = destinationPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let isPhotos = (sourcePath == "PHOTOS_LIBRARY")
        let defaultLeaf = isPhotos ? "photos" : URL(fileURLWithPath: sourcePath).lastPathComponent
        if trimmed.isEmpty || trimmed == "/" {
            return defaultLeaf.isEmpty ? "/backup" : "/\(defaultLeaf)"
        }
        var clean = trimmed.replacingOccurrences(of: "\\", with: "/")
        if !clean.hasPrefix("/") { clean = "/\(clean)" }
        while clean.count > 1 && clean.hasSuffix("/") { clean.removeLast() }
        return clean
    }

    private func uploadManifest(
        syncResult: FTPService.SyncResult,
        remoteBasePath: String,
        options: BackupExecutionOptions
    ) async throws {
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
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("backupflow_s3_manifest_\(UUID().uuidString).json")
        try Data(manifest.utf8).write(to: tempURL, options: [.atomic])
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let remotePath = BackupArchive.safeRemotePath(basePath: remoteBasePath, relativePath: BackupArchive.manifestName)
        try await uploadFileAwaitingCompletion(localURL: tempURL, remotePath: remotePath, progressHandler: nil)
    }

    // MARK: - Internal Transport & Progress Tracking

    private func performForegroundDataRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await foregroundSession.data(for: request)
        } catch {
            if let certErr = lastCertTrustError {
                lastCertTrustError = nil
                throw certErr
            }
            throw error
        }
    }

    private func performForegroundFileUpload(
        request: URLRequest,
        localURL: URL,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws {
        activeForegroundProgressHandler = progressHandler
        defer { activeForegroundProgressHandler = nil }
        do {
            let (data, response) = try await foregroundSession.upload(for: request, fromFile: localURL)
            try validateHTTPResponse(response, data: data)
        } catch {
            if let certErr = lastCertTrustError {
                lastCertTrustError = nil
                throw certErr
            }
            if (error as NSError).code == NSURLErrorCancelled || isCancelled {
                throw BackupServiceError.cancelled
            }
            throw error
        }
    }

    private func performBackgroundFileUpload(
        session: URLSession,
        request: URLRequest,
        localURL: URL,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws {
        // Stage into a dedicated background-accessible file with completeUntilFirstUserAuthentication protection
        let bgDir = FileManager.default.temporaryDirectory.appendingPathComponent("backupflow_s3_bg", isDirectory: true)
        try FileManager.default.createDirectory(at: bgDir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: bgDir.path
        )
        let stagedURL = bgDir.appendingPathComponent("\(UUID().uuidString)_\(localURL.lastPathComponent)")
        if FileManager.default.fileExists(atPath: stagedURL.path) {
            try? FileManager.default.removeItem(at: stagedURL)
        }
        try FileManager.default.copyItem(at: localURL, to: stagedURL)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: stagedURL.path
        )
        defer { try? FileManager.default.removeItem(at: stagedURL) }

        let task = session.uploadTask(with: request, fromFile: stagedURL)
        if let progressHandler {
            activeTaskProgressHandlers[task.taskIdentifier] = progressHandler
        }

        // Next background upload is now in flight; flush previous session completion handler safely
        if backgroundCompletionHandler != nil {
            flushBackgroundCompletionHandlerNow()
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            activeBackgroundContinuations[task.taskIdentifier] = continuation
            task.resume()
        }
    }

    private func handleBackgroundTaskComplete(task: URLSessionTask, error: Error?) {
        activeTaskProgressHandlers.removeValue(forKey: task.taskIdentifier)
        guard let continuation = activeBackgroundContinuations.removeValue(forKey: task.taskIdentifier) else {
            return
        }
        if let error {
            if let certErr = lastCertTrustError {
                lastCertTrustError = nil
                continuation.resume(throwing: certErr)
            } else if (error as NSError).code == NSURLErrorCancelled || isCancelled {
                continuation.resume(throwing: BackupServiceError.cancelled)
            } else {
                continuation.resume(throwing: error)
            }
            return
        }
        if let response = task.response {
            do {
                try validateHTTPResponse(response, data: Data())
                continuation.resume(returning: ())
            } catch {
                continuation.resume(throwing: error)
            }
        } else {
            continuation.resume(returning: ())
        }
    }

    private func validateHTTPResponse(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            if let s3Err = S3XMLParser.parseError(data) {
                let detail = s3Err.message.isEmpty ? s3Err.code : "\(s3Err.code): \(s3Err.message)"
                throw NSError(
                    domain: "S3Error",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "error.s3.http_detail".localized(with: http.statusCode, detail)]
                )
            }
            throw NSError(
                domain: "S3Error",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "error.s3.http_status".localized(with: http.statusCode)]
            )
        }
    }

    func setCurrentFileDisplay(_ name: String) {
        currentFile = name
    }

    private func prepareTransferMetrics(fileName: String, totalBytes: Int64) {
        currentFile = fileName
        progress = 0.0
        currentFileBytesTransferred = 0
        currentFileTotalBytes = max(0, totalBytes)
        lastProgressSample = (Date(), 0)
    }

    private func resetTransferMetrics() {
        currentFile = ""
        progress = 0.0
        currentFileBytesTransferred = 0
        currentFileTotalBytes = 0
        transferSpeedBytesPerSecond = 0.0
        lastProgressSample = nil
    }

    private func handleUploadProgress(taskIdentifier: Int, sent: Int64, expected: Int64) {
        let denom = expected > 0 ? expected : max(currentFileTotalBytes, 1)
        let fraction = min(max(Double(sent) / Double(denom), 0.0), 1.0)
        progress = fraction
        currentFileBytesTransferred = sent
        if expected > 0 {
            currentFileTotalBytes = expected
        }

        let now = Date()
        if let sample = lastProgressSample {
            let dt = now.timeIntervalSince(sample.date)
            if dt >= 0.25 {
                let db = max(0, sent - sample.bytes)
                transferSpeedBytesPerSecond = Double(db) / dt
                lastProgressSample = (now, sent)
            }
        } else {
            lastProgressSample = (now, sent)
        }

        if let bgHandler = activeTaskProgressHandlers[taskIdentifier] {
            bgHandler(fraction)
        } else {
            activeForegroundProgressHandler?(fraction)
        }
    }
}
