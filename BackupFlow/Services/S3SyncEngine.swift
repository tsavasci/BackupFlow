import FilesProvider
import Foundation
import OSLog
@preconcurrency import Photos

@MainActor
struct S3SyncEngine {
    let service: S3Service
    let checkpointKey: String

    // MARK: - 4-Phase Photo Library Sync

    func syncPhotoLibrary(
        remoteBasePath: String,
        mediaType: MediaType,
        includeICloudAssets: Bool,
        options: BackupExecutionOptions,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> FTPService.SyncResult {
        let photoManager = PhotoLibraryManager.shared
        var result = FTPService.SyncResult()

        service.setCurrentFileDisplay("backup.current_file.scanning_library".localized)
        let assetFetch = try await photoManager.fetchAssetsForBackup(
            mediaType: mediaType,
            albumIdentifiers: options.selectedPhotoAlbumIDs
        )
        let assets = assetFetch.assets
        let totalCount = assets.count

        guard !assets.isEmpty else {
            progressHandler(1.0)
            return result
        }

        let existingFileMap = try await service.listAllRemoteFiles(at: remoteBasePath)
        var checkpoint = await service.resumeCheckpointStore.load(id: checkpointKey)
        var failedUploads = 0

        for (index, asset) in assets.enumerated() {
            guard !service.isCancelled else { throw BackupServiceError.cancelled }

            let fileName = photoManager.generateFileName(
                for: asset,
                preserveOriginalExtension: options.preserveOriginalPhotoFormat
            )
            let relativePath = photoManager.generateRelativePath(
                for: asset,
                folderStructure: options.photoFolderStructure,
                preserveOriginalExtension: options.preserveOriginalPhotoFormat
            )

            // Fast-Skip 1: Checkpoint + remote existence
            if (checkpoint.contains(relativePath) || checkpoint.contains(fileName)),
               let remoteObj = existingFileMap[relativePath] ?? existingFileMap[fileName],
               remoteObj.size > 0 {
                result.skippedFiles += 1
                result.totalBytes += remoteObj.size
                service.setCurrentFileDisplay("backup.current_file.skipped_file".localized(with: fileName))
                progressHandler(Double(index + 1) / Double(max(totalCount, 1)) * 0.8)
                continue
            }

            // Fast-Skip 2: Non-zero remote object already present (avoids PhotoKit disk export)
            if let remoteObj = existingFileMap[relativePath] ?? existingFileMap[fileName],
               remoteObj.size > 0 {
                if let expectedSize = photoManager.localResourceSize(for: asset) {
                    if expectedSize == remoteObj.size {
                        result.skippedFiles += 1
                        result.totalBytes += expectedSize
                        if !options.isDryRun {
                            checkpoint.insert(relativePath)
                            await service.resumeCheckpointStore.mark(id: checkpointKey, item: relativePath)
                        }
                        service.setCurrentFileDisplay("backup.current_file.skipped_file".localized(with: fileName))
                        progressHandler(Double(index + 1) / Double(max(totalCount, 1)) * 0.8)
                        continue
                    }
                } else {
                    result.skippedFiles += 1
                    result.totalBytes += remoteObj.size
                    service.setCurrentFileDisplay("backup.current_file.skipped_file".localized(with: fileName))
                    progressHandler(Double(index + 1) / Double(max(totalCount, 1)) * 0.8)
                    continue
                }
            }

            let exportResult = await photoManager.exportAssetToTemporaryFile(
                asset: asset,
                fileName: fileName,
                allowNetworkAccess: includeICloudAssets
            )
            let localURL: URL
            let localSize: Int64
            switch exportResult {
            case .success(let exportedURL, let exportedSize):
                localURL = exportedURL
                localSize = exportedSize
            case .iCloudOnly:
                result.iCloudSkippedFiles += 1
                continue
            case .timedOut:
                result.timedOutAssetReads += 1
                failedUploads += 1
                continue
            case .unavailable:
                result.failedAssetReads += 1
                failedUploads += 1
                continue
            }
            defer { try? FileManager.default.removeItem(at: localURL) }

            let remoteFilePath = BackupArchive.safeRemotePath(basePath: remoteBasePath, relativePath: relativePath)
            let existingRemote = existingFileMap[relativePath] ?? existingFileMap[fileName]

            if let existingRemote, existingRemote.size == localSize {
                result.skippedFiles += 1
                result.totalBytes += localSize
                if !options.isDryRun {
                    checkpoint.insert(relativePath)
                    await service.resumeCheckpointStore.mark(id: checkpointKey, item: relativePath)
                }
            } else {
                let isUpdate = (existingRemote != nil)
                service.setCurrentFileDisplay(
                    isUpdate
                        ? "backup.current_file.updating_file".localized(with: fileName)
                        : "backup.current_file.uploading_file".localized(with: fileName)
                )

                if !options.isDryRun {
                    do {
                        let assetBase = Double(index) / Double(max(totalCount, 1)) * 0.8
                        let assetShare = 0.8 / Double(max(totalCount, 1))
                        try await service.uploadFileAwaitingCompletion(localURL: localURL, remotePath: remoteFilePath) { fileFraction in
                            progressHandler(min(max(assetBase + (fileFraction * assetShare), 0.0), 0.8))
                        }
                        if options.checksumMode == .verifyUploads {
                            try await service.verifyUploadedFile(localURL: localURL, remotePath: remoteFilePath)
                            result.verifiedFiles += 1
                        }
                        checkpoint.insert(relativePath)
                        await service.resumeCheckpointStore.mark(id: checkpointKey, item: relativePath)
                    } catch {
                        if let backupErr = error as? BackupServiceError, case .cancelled = backupErr {
                            throw error
                        }
                        failedUploads += 1
                        service.logger.error("S3 photo upload failed for \(relativePath): \(error.localizedDescription)")
                        continue
                    }
                }

                if isUpdate {
                    result.updatedFiles += 1
                } else {
                    result.newFiles += 1
                }
                result.totalBytes += localSize
                BackupRunTally.shared.recordUpload(bytes: localSize)
            }

            progressHandler(Double(index + 1) / Double(max(totalCount, 1)) * 0.8)
        }

        // Phase 3: Orphan Cleanup (guarded by AGENTS.md Rule 3.2.2 + allSelectedAlbumsAvailable)
        var processedPaths = Set<String>()
        for asset in assets {
            processedPaths.insert(photoManager.generateFileName(for: asset, preserveOriginalExtension: false))
            processedPaths.insert(photoManager.generateFileName(for: asset, preserveOriginalExtension: options.preserveOriginalPhotoFormat))
            processedPaths.insert(photoManager.generateRelativePath(
                for: asset,
                folderStructure: options.photoFolderStructure,
                preserveOriginalExtension: options.preserveOriginalPhotoFormat
            ))
        }

        let canDeleteOrphans = failedUploads == 0 && options.permitsPhotoOrphanDeletion(
            hasFullLibraryAccess: photoManager.hasFullLibraryAccess,
            visibleAssetCount: assets.count,
            allSelectedAlbumsAvailable: assetFetch.allRequestedAlbumsFound
        )

        let orphans = existingFileMap.keys
            .filter { relPath in
                let baseName = (relPath as NSString).lastPathComponent
                return !BackupArchive.isReserved(relativePath: relPath)
                    && !processedPaths.contains(relPath)
                    && !processedPaths.contains(baseName)
            }
            .map { relPath in
                PhotoOrphanCleanup.Orphan(
                    relativePath: relPath,
                    fullRemotePath: BackupArchive.safeRemotePath(basePath: remoteBasePath, relativePath: relPath)
                )
            }

        result.deletedFiles += try await PhotoOrphanCleanup.apply(
            to: orphans,
            basePath: remoteBasePath,
            options: options,
            canDelete: canDeleteOrphans,
            logger: service.logger,
            isCancelled: { service.isCancelled },
            deleteFile: { try await service.deleteFile(at: $0) },
            archiveFile: { try await service.archiveFile(from: $0, to: $1) }
        )

        if failedUploads > 0 {
            throw BackupServiceError.fileOperationFailed
        }

        if !options.isDryRun {
            await service.resumeCheckpointStore.clear(id: checkpointKey)
        }
        return result
    }

    // MARK: - 4-Phase Local Directory Sync

    func syncLocalDirectory(
        localPath: String,
        remoteBasePath: String,
        options: BackupExecutionOptions,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> FTPService.SyncResult {
        var result = FTPService.SyncResult()
        let localFileMap = try collectLocalFiles(from: localPath)
        let totalFiles = localFileMap.count
        let remoteFileMap = try await service.listAllRemoteFiles(at: remoteBasePath)

        var failedUploads = 0
        let sortedEntries = localFileMap.sorted { $0.key < $1.key }

        for (index, (relativePath, localURL)) in sortedEntries.enumerated() {
            guard !service.isCancelled else { throw BackupServiceError.cancelled }
            guard LocalFileAvailability.isReadableNow(localURL) else {
                result.iCloudSkippedFiles += 1
                continue
            }

            let localSize = Int64((try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let fileName = (relativePath as NSString).lastPathComponent
            let remoteFilePath = BackupArchive.safeRemotePath(basePath: remoteBasePath, relativePath: relativePath)

            if let remoteObj = remoteFileMap[relativePath], remoteObj.size == localSize {
                result.skippedFiles += 1
                result.totalBytes += localSize
                service.setCurrentFileDisplay("backup.current_file.skipped_file".localized(with: fileName))
                progressHandler(Double(index + 1) / Double(max(totalFiles, 1)) * 0.8)
                continue
            }

            let isUpdate = (remoteFileMap[relativePath] != nil)
            service.setCurrentFileDisplay(
                isUpdate
                    ? "backup.current_file.updating_file".localized(with: fileName)
                    : "backup.current_file.uploading_file".localized(with: fileName)
            )

            if !options.isDryRun {
                do {
                    let fileBase = Double(index) / Double(max(totalFiles, 1)) * 0.8
                    let fileShare = 0.8 / Double(max(totalFiles, 1))
                    try await service.uploadFileAwaitingCompletion(localURL: localURL, remotePath: remoteFilePath) { fraction in
                        progressHandler(min(max(fileBase + (fraction * fileShare), 0.0), 0.8))
                    }
                    if options.checksumMode == .verifyUploads {
                        try await service.verifyUploadedFile(localURL: localURL, remotePath: remoteFilePath)
                        result.verifiedFiles += 1
                    }
                } catch {
                    if let backupErr = error as? BackupServiceError, case .cancelled = backupErr {
                        throw error
                    }
                    failedUploads += 1
                    service.logger.error("S3 folder file upload failed for \(relativePath): \(error.localizedDescription)")
                    continue
                }
            }

            if isUpdate {
                result.updatedFiles += 1
            } else {
                result.newFiles += 1
            }
            result.totalBytes += localSize
            BackupRunTally.shared.recordUpload(bytes: localSize)
            progressHandler(Double(index + 1) / Double(max(totalFiles, 1)) * 0.8)
        }

        // Phase 3: Orphan deletion / server-side archive
        if failedUploads == 0 {
            let localKeys = Set(localFileMap.keys)
            let archiveRunID = BackupArchive.makeRunIdentifier()
            for remoteRelPath in remoteFileMap.keys where !BackupArchive.isReserved(relativePath: remoteRelPath) {
                guard !service.isCancelled else { throw BackupServiceError.cancelled }
                guard !localKeys.contains(remoteRelPath) else { continue }
                let fullRemotePath = BackupArchive.safeRemotePath(basePath: remoteBasePath, relativePath: remoteRelPath)

                switch options.deletionPolicy {
                case .appendOnly:
                    break
                case .mirror:
                    if options.isDryRun {
                        result.deletedFiles += 1
                    } else {
                        try? await service.deleteFile(at: fullRemotePath)
                        result.deletedFiles += 1
                    }
                case .archive:
                    if !options.isDryRun {
                        let archiveDest = BackupArchive.destinationPath(
                            basePath: remoteBasePath,
                            runIdentifier: archiveRunID,
                            relativePath: remoteRelPath
                        )
                        try await service.archiveFile(from: fullRemotePath, to: archiveDest)
                    }
                }
            }
        }

        if failedUploads > 0 {
            throw BackupServiceError.fileOperationFailed
        }

        return result
    }

    private func collectLocalFiles(from localPath: String) throws -> [String: URL] {
        var fileMap: [String: URL] = [:]
        try FileAccessManager.shared.accessFileProviderFiles(at: localPath) { coordinatedURL in
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: coordinatedURL.path, isDirectory: &isDirectory)
            guard exists && isDirectory.boolValue else {
                throw NSError(
                    domain: "S3Error",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "error.directory.not_accessible".localized]
                )
            }
            guard let enumerator = FileManager.default.enumerator(
                at: coordinatedURL,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else {
                throw NSError(
                    domain: "S3Error",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "error.directory.enumeration_failed".localized]
                )
            }
            let prefixCount = coordinatedURL.path.count + 1
            for case let fileURL as URL in enumerator {
                let values = try fileURL.resourceValues(forKeys: [.isDirectoryKey])
                if values.isDirectory != true, fileURL.path.count > prefixCount {
                    let relativePath = String(fileURL.path.dropFirst(prefixCount)).precomposedStringWithCanonicalMapping
                    fileMap[relativePath] = fileURL
                }
            }
        }
        return fileMap
    }
}
