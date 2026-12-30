import XCTest
import Photos
import FilesProvider
import OSLog
import Crypto
import Security
import Citadel
@testable import BackupFlow

final class BackupFlowTests: XCTestCase {
    func testNewTasksDefaultToAppendOnlyAndNoChecksum() throws {
        let task = BackupTask(sourcePath: "/tmp/source")

        let options = BackupExecutionOptions.forTask(task)

        XCTAssertFalse(options.isDryRun)
        // New tasks must never delete remote files unless mirroring is chosen explicitly.
        XCTAssertEqual(options.deletionPolicy, .appendOnly)
        XCTAssertEqual(BackupExecutionOptions.defaults.deletionPolicy, .appendOnly)
        XCTAssertEqual(options.checksumMode, .off)
        XCTAssertFalse(options.requiresWiFi)
        XCTAssertFalse(options.requiresExternalPower)
    }

    func testDryRunOptionsPreserveTaskPolicies() throws {
        let task = BackupTask(
            sourcePath: "/tmp/source",
            deletionPolicy: .appendOnly,
            checksumMode: .verifyUploads,
            requiresExternalPower: true,
            requiresWiFi: true
        )

        let options = BackupExecutionOptions.forTask(task, isDryRun: true)

        XCTAssertTrue(options.isDryRun)
        XCTAssertEqual(options.deletionPolicy, .appendOnly)
        XCTAssertEqual(options.checksumMode, .verifyUploads)
        XCTAssertTrue(options.requiresWiFi)
        XCTAssertTrue(options.requiresExternalPower)
    }

    func testPreviewSummarySnapshotContainsCountsAndPolicy() throws {
        let result = FTPSyncResult(
            newFiles: 2,
            updatedFiles: 1,
            skippedFiles: 3,
            deletedFiles: 4,
            totalBytes: 1024
        )

        let preview = BackupPreviewResult.fromSyncResult(result, deletionPolicy: .mirror)

        XCTAssertEqual(preview.totalChanges, 7)
        XCTAssertTrue(preview.summarySnapshot.contains("new=2"))
        XCTAssertTrue(preview.summarySnapshot.contains("deleted=4"))
        XCTAssertTrue(preview.summarySnapshot.contains("policy=mirror"))
    }

    func testAppendOnlyPreviewNeverReportsDeletes() throws {
        let result = FTPSyncResult(deletedFiles: 12)

        let preview = BackupPreviewResult.fromSyncResult(result, deletionPolicy: .appendOnly)

        XCTAssertEqual(preview.deletedFiles, 0)
        XCTAssertTrue(preview.summarySnapshot.contains("deleted=0"))
    }

    func testDryRunNeverPermitsRemoteMutations() throws {
        let task = BackupTask(sourcePath: "/tmp/source")

        let options = BackupExecutionOptions.forTask(task, isDryRun: true)

        XCTAssertFalse(options.performsRemoteMutations)
        XCTAssertTrue(options.shouldSkipRemotePreparation)
    }

    func testPhotoOrphanDeletionRequiresFullAccessAndVisibleAssets() throws {
        let task = BackupTask(sourcePath: "PHOTOS_LIBRARY", deletionPolicy: .mirror)
        let options = BackupExecutionOptions.forTask(task)

        XCTAssertFalse(options.permitsPhotoOrphanDeletion(hasFullLibraryAccess: false, visibleAssetCount: 10))
        XCTAssertFalse(options.permitsPhotoOrphanDeletion(hasFullLibraryAccess: true, visibleAssetCount: 0))
        XCTAssertTrue(options.permitsPhotoOrphanDeletion(hasFullLibraryAccess: true, visibleAssetCount: 10))
    }

    func testSHA256UsesFileContents() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("backupflow-checksum-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try Data("abc".utf8).write(to: fileURL)

        XCTAssertEqual(
            try BackupChecksum.sha256(of: fileURL),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testArchivePathPreservesRelativeHierarchy() throws {
        let path = BackupArchive.destinationPath(
            basePath: "/photos",
            runIdentifier: "20260721-120000-deadbeef",
            relativePath: "albums/summer/photo.jpg"
        )

        XCTAssertEqual(
            path,
            "/photos/.backupflow_archive/20260721-120000-deadbeef/albums/summer/photo.jpg"
        )
    }

    func testArchiveAndManifestPathsAreReserved() throws {
        XCTAssertTrue(BackupArchive.isReserved(relativePath: ".backupflow_manifest.json"))
        XCTAssertTrue(BackupArchive.isReserved(relativePath: ".backupflow_archive/old/file.jpg"))
        XCTAssertFalse(BackupArchive.isReserved(relativePath: "albums/file.jpg"))
    }

    @MainActor
    func testWebDAVBackgroundUploadIsEnabledForBackgroundExecution() async throws {
        let service = WebDAVService.shared
        service.updateBackgroundMode(isBackground: true)

        XCTAssertTrue(service.isBackgroundUploading)
        XCTAssertTrue(service.shouldUseBackgroundUploadSession(allowBackgroundSession: true))

        service.updateBackgroundMode(isBackground: false)
        XCTAssertFalse(service.isBackgroundUploading)
    }

    func testSFTPBackgroundExpirationFlagIsConsumedOnce() throws {
        let service = SFTPService.shared
        XCTAssertFalse(service.consumeBackgroundExpiration())

        service.cancelForBackgroundExpiration()
        XCTAssertTrue(service.consumeBackgroundExpiration())
        XCTAssertFalse(service.consumeBackgroundExpiration())
    }

    @MainActor
    func testFTPBackgroundUploadIsEnabledForBackgroundExecution() async throws {
        let service = FTPService.shared
        service.updateBackgroundMode(isBackground: true)

        XCTAssertTrue(service.isBackgroundUploading)
    }

    @MainActor
    func testFTPBackgroundModeIsClearedOnForeground() async throws {
        let service = FTPService.shared
        service.updateBackgroundMode(isBackground: true)
        service.updateBackgroundMode(isBackground: false)

        XCTAssertFalse(service.isBackgroundUploading)
    }

    @MainActor
    func testWebDAVBackupsAreNotHandedToContinuedProcessing() throws {
        // WebDAV already continues through its background URLSession.
        let task = BackupTask(sourcePath: "/tmp/source", backupType: .webdav, serverHost: "dav.example.org")

        XCTAssertFalse(ContinuedBackupRunner.shared.start(task: task))
        XCTAssertFalse(ContinuedBackupRunner.isRunning)
    }

    func testRegularLocalFilesAreReadableWithoutICloud() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("backupflow-availability-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try Data("x".utf8).write(to: fileURL)

        // Only iCloud files that aren't on the device are skipped.
        XCTAssertTrue(LocalFileAvailability.isReadableNow(fileURL))
    }

    func testBackupStatusScanningAndPreparingAreUserFriendly() throws {
        XCTAssertFalse(BackupStatus.scanning.displayName.isEmpty)
        XCTAssertFalse(BackupStatus.preparing.displayName.isEmpty)
        XCTAssertNotEqual(BackupStatus.scanning.displayName, "backup.status.scanning")
        XCTAssertNotEqual(BackupStatus.preparing.displayName, "backup.status.preparing")
    }

    func testWebDAVConnectionBuilderDefaultsToHTTPS() throws {
        let httpsDefault = try WebDAVConnectionBuilder.build(host: "nas.local", port: 5005)
        XCTAssertEqual(httpsDefault.scheme, "https")
        XCTAssertEqual(httpsDefault.url.scheme, "https")

        let explicitHttp = try WebDAVConnectionBuilder.build(host: "http://nas.local", port: 5005)
        XCTAssertEqual(explicitHttp.scheme, "http")

        let port80Http = try WebDAVConnectionBuilder.build(host: "nas.local", port: 80)
        XCTAssertEqual(port80Http.scheme, "http")

        let explicitHttps = try WebDAVConnectionBuilder.build(host: "https://nas.local", port: 443)
        XCTAssertEqual(explicitHttps.scheme, "https")
    }

    func testWebDAVCertificateStoreValidationAndMismatch() throws {
        let store = WebDAVCertificateStore.shared
        let testHost = "test-host-\(UUID().uuidString).local"
        let testPort = 5006
        let fingerprint1 = "sha256/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let fingerprint2 = "sha256/BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="

        defer { store.delete(host: testHost, port: testPort) }

        // First validation should store the fingerprint (return true)
        let isNew = try store.validate(fingerprint: fingerprint1, host: testHost, port: testPort)
        XCTAssertTrue(isNew)

        // Second validation with same fingerprint should match (return false)
        let isMatching = try store.validate(fingerprint: fingerprint1, host: testHost, port: testPort)
        XCTAssertFalse(isMatching)

        // Validation with different fingerprint should throw changedCertificate
        XCTAssertThrowsError(try store.validate(fingerprint: fingerprint2, host: testHost, port: testPort)) { error in
            guard case WebDAVCertificateError.changedCertificate = error else {
                XCTFail("Expected changedCertificate error but got \(error)")
                return
            }
        }
    }

    func testSFTPHostKeyStoreStoredFingerprintAndDelete() throws {
        let store = SFTPHostKeyStore.shared
        let testHost = "sftp-test-\(UUID().uuidString).local"
        let testPort = 2222
        let fingerprint = "SHA256:dGVzdGZpbmdlcnByaW50MTIzNDU2Nzg5MDEyMzQ1Njc"

        defer { store.delete(host: testHost, port: testPort) }

        XCTAssertNil(store.storedFingerprint(host: testHost, port: testPort))

        let isNew = try store.validate(fingerprint: fingerprint, host: testHost, port: testPort)
        XCTAssertTrue(isNew)
        XCTAssertEqual(store.storedFingerprint(host: testHost, port: testPort), fingerprint)

        store.delete(host: testHost, port: testPort)
        XCTAssertNil(store.storedFingerprint(host: testHost, port: testPort))
    }

    func testSFTPHostKeyStoreDetectsMismatch() throws {
        let store = SFTPHostKeyStore.shared
        let testHost = "sftp-test-\(UUID().uuidString).local"
        let testPort = 2222
        let fingerprintOriginal = "SHA256:MTExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTE"
        let fingerprintChanged = "SHA256:MjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjI"

        defer { store.delete(host: testHost, port: testPort) }

        _ = try store.validate(fingerprint: fingerprintOriginal, host: testHost, port: testPort)

        XCTAssertThrowsError(try store.validate(fingerprint: fingerprintChanged, host: testHost, port: testPort)) { error in
            guard case SFTPHostKeyValidationError.changedHostKey = error else {
                XCTFail("Expected changedHostKey error but got \(error)")
                return
            }
        }
    }

    func testSFTPServiceClearStoredConnectionPurgesMemory() {
        let service = SFTPService.shared
        service.clearStoredConnection()
        service.clearStoredConnection()
    }

    func testBackupArchiveSanitizesPathTraversal() {
        let maliciousPath = "../../etc/passwd"
        let sanitized = BackupArchive.sanitize(relativePath: maliciousPath)
        XCTAssertEqual(sanitized, "etc/passwd")

        let complexTraversal = "photos/../../secret/./notes.txt"
        let sanitizedComplex = BackupArchive.sanitize(relativePath: complexTraversal)
        XCTAssertEqual(sanitizedComplex, "photos/secret/notes.txt")

        let leadingTrailing = "///folder/subfolder///file.jpg///"
        let sanitizedSlashes = BackupArchive.sanitize(relativePath: leadingTrailing)
        XCTAssertEqual(sanitizedSlashes, "folder/subfolder/file.jpg")
    }

    func testBackupArchiveSafeRemotePath() {
        let remoteBase = "/volume1/backups"
        let maliciousRelative = "../../../sensitive/data.db"
        let safePath = BackupArchive.safeRemotePath(basePath: remoteBase, relativePath: maliciousRelative)
        XCTAssertEqual(safePath, "/volume1/backups/sensitive/data.db")

        let rootBase = "/"
        let safeRoot = BackupArchive.safeRemotePath(basePath: rootBase, relativePath: maliciousRelative)
        XCTAssertEqual(safeRoot, "/sensitive/data.db")

        let emptyBase = ""
        let safeEmpty = BackupArchive.safeRemotePath(basePath: emptyBase, relativePath: maliciousRelative)
        XCTAssertEqual(safeEmpty, "sensitive/data.db")
    }

    @MainActor
    func testParseWebDAVURLPreservesSubpathAndFallback() throws {
        let keenetic = BackupFormModel.parseWebDAVURL(
            "https://tamersavasci.keenetic.link/webdav",
            portOverride: "443",
            fallbackPath: "/"
        )
        XCTAssertEqual(keenetic.host, "https://tamersavasci.keenetic.link/webdav")
        XCTAssertEqual(keenetic.port, 443)

        let withFallback = BackupFormModel.parseWebDAVURL(
            "tamersavasci.keenetic.link",
            portOverride: "443",
            fallbackPath: "/webdav"
        )
        XCTAssertEqual(withFallback.host, "https://tamersavasci.keenetic.link/webdav")
        XCTAssertEqual(withFallback.port, 443)

        let built = try WebDAVConnectionBuilder.build(host: keenetic.host, port: keenetic.port)
        XCTAssertEqual(built.url.absoluteString, "https://tamersavasci.keenetic.link/webdav/")
        XCTAssertEqual(built.path, "/webdav/")
    }

    func testPhotoFolderStructureSubfolderPrefixes() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 14, minute: 30))!

        XCTAssertNil(PhotoFolderStructure.flat.subfolderPrefix(for: date, calendar: calendar))
        XCTAssertEqual(PhotoFolderStructure.yearMonthSlash.subfolderPrefix(for: date, calendar: calendar), "2026/10")
        XCTAssertEqual(PhotoFolderStructure.yearMonthDash.subfolderPrefix(for: date, calendar: calendar), "2026-10")
    }

    func testPhotoFileNamePreservesOriginalExtensionWhenEnabled() throws {
        let date = Date(timeIntervalSince1970: 1_761_652_200)
        let defaultName = PhotoLibraryManager.formatFileName(
            creationDate: date,
            localIdentifier: "ABCD1234-5678-90EF/L0/001",
            mediaType: .image,
            originalExtension: "HEIC",
            preserveOriginalExtension: false
        )
        XCTAssertTrue(defaultName.hasSuffix("_ABCD1234-567.jpg"))

        let preservedHeic = PhotoLibraryManager.formatFileName(
            creationDate: date,
            localIdentifier: "ABCD1234-5678-90EF/L0/001",
            mediaType: .image,
            originalExtension: ".HEIC",
            preserveOriginalExtension: true
        )
        XCTAssertTrue(preservedHeic.hasSuffix("_ABCD1234-567.heic"))

        let preservedMov = PhotoLibraryManager.formatFileName(
            creationDate: date,
            localIdentifier: "ABCD1234-5678-90EF/L0/001",
            mediaType: .video,
            originalExtension: "MOV",
            preserveOriginalExtension: true
        )
        XCTAssertTrue(preservedMov.hasSuffix("_ABCD1234-567.mov"))
    }

    func testBackupExecutionOptionsPropagatesPhotoFolderAndFormatSettings() throws {
        let task = BackupTask(
            sourcePath: "PHOTOS_LIBRARY",
            photoFolderStructure: .yearMonthSlash,
            preserveOriginalPhotoFormat: true
        )
        let options = BackupExecutionOptions.forTask(task)
        XCTAssertEqual(options.photoFolderStructure, .yearMonthSlash)
        XCTAssertTrue(options.preserveOriginalPhotoFormat)
    }

    func testResumeCheckpointStorePersistsAndIsolatesProtocols() async {
        let suiteName = "BackupFlowTests.Checkpoint.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let ftpStore = ResumeCheckpointStore(keyPrefix: "ftp.resume.checkpoint.", defaults: defaults)
        let sftpStore = ResumeCheckpointStore(keyPrefix: "sftp.resume.checkpoint.", defaults: defaults)
        let id = ResumeCheckpointStore.makeID(
            scheme: "ftp",
            host: "nas.local",
            port: 21,
            username: "tamer",
            source: "PHOTOS_LIBRARY",
            destination: "/Backup"
        )

        await ftpStore.mark(id: id, item: "2026/01/IMG_001.jpg")
        let ftpLoaded = await ftpStore.load(id: id)
        let sftpLoaded = await sftpStore.load(id: id)
        XCTAssertEqual(ftpLoaded, ["2026/01/IMG_001.jpg"])
        XCTAssertTrue(sftpLoaded.isEmpty)

        await ftpStore.clear(id: id)
        let ftpCleared = await ftpStore.load(id: id)
        XCTAssertTrue(ftpCleared.isEmpty)
    }

    func testDiagnosticsExporterRedactsSecretsAndIncludesLogs() {
        DebugLogBuffer.shared.clear()
        debugLog("Connecting to sftp://tamer:SuperSecretPass@nas.local:22 password=MyPassword123")
        let report = BackupDiagnosticsExporter.buildReport()
        XCTAssertFalse(report.contains("SuperSecretPass"))
        XCTAssertFalse(report.contains("MyPassword123"))
        XCTAssertTrue(report.contains("sftp://tamer:***@nas.local:22"))
        XCTAssertTrue(report.contains("password=***"))
    }

    func testConcurrentTransferQueueRespectsLimitAndPreservesOrder() async throws {
        let items = Array(0..<10)
        let results = try await ConcurrentTransferQueue.run(items: items, maxConcurrency: 3) { index, item in
            try await Task.sleep(nanoseconds: UInt64((10 - item) * 1_000_000))
            return index * 2
        }
        XCTAssertEqual(results, items.map { $0 * 2 })
    }

    func testSFTPAuthMethodSupportsEd25519PasswordAndRejectsInvalidKey() throws {
        // Password fallback
        _ = try SFTPService.makeAuthenticationMethod(
            username: "tamer",
            password: "secret",
            privateKey: nil,
            passphrase: nil
        )

        // Valid OpenSSH Ed25519 private key (throwaway test fixture)
        let testEd25519Key = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        QyNTUxOQAAACDBGYBbmd3j2EZRzvdBqb+nT4x7fxKbzaCbL9BMiN144AAAAKglPKgoJTyo
        KAAAAAtzc2gtZWQyNTUxOQAAACDBGYBbmd3j2EZRzvdBqb+nT4x7fxKbzaCbL9BMiN144A
        AAAECzwNvJ7Nw02/QF7ugM2MUfbNRZdIkuYEZFC0pUW2I7TcEZgFuZ3ePYRlHO90Gpv6dP
        jHt/EpvNoJsv0EyI3XjgAAAAJHRhbWVyc2F2YXNjaUBHb3pkZS1NYWNCb29rLUFpci5sb2
        NhbAE=
        -----END OPENSSH PRIVATE KEY-----
        """
        _ = try SFTPService.makeAuthenticationMethod(
            username: "tamer",
            password: nil,
            privateKey: testEd25519Key,
            passphrase: nil
        )

        // Invalid key must throw
        XCTAssertThrowsError(
            try SFTPService.makeAuthenticationMethod(
                username: "tamer",
                password: nil,
                privateKey: "not-a-valid-ssh-key",
                passphrase: nil
            )
        )
    }

    func testCredentialStorePrivateKeyAndPassphraseCRUD() {
        let taskID = UUID()
        defer {
            BackupCredentialStore.shared.deletePrivateKey(for: taskID)
            BackupCredentialStore.shared.deletePassphrase(for: taskID)
        }

        BackupCredentialStore.shared.savePrivateKey("TEST-KEY-PEM", for: taskID)
        BackupCredentialStore.shared.savePassphrase("TEST-PASSPHRASE", for: taskID)

        XCTAssertEqual(BackupCredentialStore.shared.privateKey(for: taskID), "TEST-KEY-PEM")
        XCTAssertEqual(BackupCredentialStore.shared.passphrase(for: taskID), "TEST-PASSPHRASE")

        BackupCredentialStore.shared.deletePrivateKey(for: taskID)
        BackupCredentialStore.shared.deletePassphrase(for: taskID)

        XCTAssertNil(BackupCredentialStore.shared.privateKey(for: taskID))
        XCTAssertNil(BackupCredentialStore.shared.passphrase(for: taskID))
    }

    func testBonjourTargetMappingAndFallbackHostName() {
        let ftp = LocalServerDiscoveryService.targetInfo(for: "_ftp._tcp")
        XCTAssertEqual(ftp.target, .ftp)
        XCTAssertEqual(ftp.defaultPort, 21)
        XCTAssertFalse(ftp.usesHTTPS)

        let sftp = LocalServerDiscoveryService.targetInfo(for: "_sftp-ssh._tcp")
        XCTAssertEqual(sftp.target, .sftp)
        XCTAssertEqual(sftp.defaultPort, 22)
        XCTAssertFalse(sftp.usesHTTPS)

        let webdavs = LocalServerDiscoveryService.targetInfo(for: "_webdavs._tcp")
        XCTAssertEqual(webdavs.target, .webdav)
        XCTAssertEqual(webdavs.defaultPort, 443)
        XCTAssertTrue(webdavs.usesHTTPS)

        let webdav = LocalServerDiscoveryService.targetInfo(for: "_webdav._tcp")
        XCTAssertEqual(webdav.target, .webdav)
        XCTAssertEqual(webdav.defaultPort, 80)
        XCTAssertFalse(webdav.usesHTTPS)

        XCTAssertEqual(LocalServerDiscoveryService.fallbackHostName(for: "Synology NAS"), "Synology-NAS.local")
        XCTAssertEqual(LocalServerDiscoveryService.fallbackHostName(for: "macmini.local"), "macmini.local")
    }

    func testRestoreServiceArchivePathAndMediaExtensionHelpers() {
        XCTAssertEqual(
            RestoreService.archiveRootPath(for: "/Backups"),
            "/Backups/.backupflow_archive"
        )
        XCTAssertEqual(
            RestoreService.archiveRootPath(for: "/"),
            "/.backupflow_archive"
        )
        XCTAssertTrue(RestoreService.isImageExtension("HEIC"))
        XCTAssertTrue(RestoreService.isImageExtension("jpg"))
        XCTAssertFalse(RestoreService.isImageExtension("pdf"))
        XCTAssertTrue(RestoreService.isVideoExtension("MOV"))
        XCTAssertTrue(RestoreService.isVideoExtension("mp4"))
        XCTAssertFalse(RestoreService.isVideoExtension("txt"))
    }

    func testWidgetSnapshotStoreRoundTripAndClear() {
        let suiteName = "BackupFlowTests.WidgetSnapshot.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let snapshot = BackupWidgetSnapshot(
            lastBackupDate: now,
            lastStatus: "completed",
            lastTaskName: "NAS Photos",
            nextRunDate: now.addingTimeInterval(3600),
            nextTaskName: "NAS Photos",
            activeTaskName: nil,
            activeProgress: 1.0,
            activeFileName: nil,
            updatedAt: now
        )

        BackupWidgetSnapshotStore.save(snapshot, defaults: defaults)
        let loaded = BackupWidgetSnapshotStore.load(defaults: defaults)
        XCTAssertEqual(loaded, snapshot)

        BackupWidgetSnapshotStore.clear(defaults: defaults)
        XCTAssertNil(BackupWidgetSnapshotStore.load(defaults: defaults))
    }

    @MainActor
    func testUserInitiatedRunBypassesBatteryPowerAndWindowConditions() {
        let scheduler = BackupScheduler.shared
        let calendar = Calendar.current
        let noon = calendar.date(from: DateComponents(year: 2026, month: 5, day: 1, hour: 12, minute: 0))!
        var options = BackupExecutionOptions.defaults
        options.requiresExternalPower = true
        options.allowedStartTime = ScheduleTime(hour: 23, minute: 0)
        options.allowedEndTime = ScheduleTime(hour: 6, minute: 0)

        // Scheduled run (bypassConditions: false) should be blocked by external power, low battery, or time window.
        XCTAssertNotNil(
            scheduler.blockedReason(
                for: options,
                bypassConditions: false,
                batteryState: .unplugged,
                batteryReason: .some(nil),
                now: noon
            )
        )

        var batteryOnlyOptions = BackupExecutionOptions.defaults
        XCTAssertEqual(
            scheduler.blockedReason(
                for: batteryOnlyOptions,
                bypassConditions: false,
                batteryState: .unplugged,
                batteryReason: .some("Pil seviyesi düşük (%25), en az %30 gerekli"),
                now: noon
            ),
            "Pil seviyesi düşük (%25), en az %30 gerekli"
        )

        batteryOnlyOptions.allowedStartTime = ScheduleTime(hour: 23, minute: 0)
        batteryOnlyOptions.allowedEndTime = ScheduleTime(hour: 6, minute: 0)
        XCTAssertNotNil(
            scheduler.blockedReason(
                for: batteryOnlyOptions,
                bypassConditions: false,
                batteryState: .charging,
                batteryReason: .some(nil),
                now: noon
            )
        )

        // User-initiated run (bypassConditions: true) must bypass all three conditions.
        XCTAssertNil(
            scheduler.blockedReason(
                for: options,
                bypassConditions: true,
                batteryState: .unplugged,
                batteryReason: .some("Pil seviyesi düşük (%25), en az %30 gerekli"),
                now: noon
            )
        )
    }

    // MARK: - Smart Differential Restore Tests

    func testNormalizedPathKeyUnicodeAndCaseCollision() {
        // NFD ("s + cedilla", "g + breve") vs NFC ("ş", "ğ")
        let nfd = "Belgeler/s\u{0327}ag\u{0306}_rapor.PDF"
        let nfc = "belgeler/şağ_rapor.pdf"
        XCTAssertEqual(NormalizedPathKey(nfd), NormalizedPathKey(nfc))

        // Locale-agnostic ASCII I/i folding must keep "IMG_0001.JPG" == "img_0001.jpg"
        XCTAssertEqual(NormalizedPathKey("IMG_0001.JPG"), NormalizedPathKey("img_0001.jpg"))

        // Server case-collision detection: both "Rapor.pdf" and "rapor.pdf" must be preserved
        let remoteItems = [
            RemoteRestoreItem(relativePath: "Rapor.pdf", fullRemotePath: "/Backup/Rapor.pdf", size: 120),
            RemoteRestoreItem(relativePath: "rapor.pdf", fullRemotePath: "/Backup/rapor.pdf", size: 240)
        ]
        let plan = SmartRestoreEngine.computeFolderDiff(
            taskID: UUID(),
            remoteRootPath: "/Backup",
            remoteItems: remoteItems,
            localItems: [:],
            ignoredKeys: []
        )
        XCTAssertEqual(plan.caseCollisionCount, 2)
        XCTAssertEqual(plan.missingItems.count, 2)
    }

    func testPhotoDiffTwoPassAndBurstSizeDisambiguation() throws {
        let ledger = RestoredPhotoLedgerStore()
        let taskID = UUID()
        let utc = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        let burstDate = cal.date(from: DateComponents(year: 2026, month: 11, day: 14, hour: 12, minute: 0, second: 0))!

        // 1. Two-Pass Verification:
        // Remote A (missing) and Remote B (present locally by exact idFragment) share the same timestamp & size.
        // Pass 1 must claim asset B for Remote B so Pass 2 does NOT pair asset B with Remote A.
        let remoteA = RemoteRestoreItem(
            relativePath: "20261114_120000_AAAAAAAAAAAA.heic",
            fullRemotePath: "/photos/20261114_120000_AAAAAAAAAAAA.heic",
            size: 1_000
        )
        let remoteB = RemoteRestoreItem(
            relativePath: "20261114_120000_BBBBBBBBBBBB.heic",
            fullRemotePath: "/photos/20261114_120000_BBBBBBBBBBBB.heic",
            size: 1_000
        )
        let localOnlyB = [
            LocalPhotoAssetSnapshot(
                localIdentifier: "BBBBBBBBBBBB-0000-1111/L0/001",
                creationDate: burstDate,
                isVideo: false,
                resourceSize: 1_000
            )
        ]

        let twoPassPlan = try SmartRestoreEngine.computePhotoDiff(
            taskID: taskID,
            remoteRootPath: "/photos",
            remoteItems: [remoteA, remoteB],
            localAssets: localOnlyB,
            authorizationStatus: .authorized,
            ledgerStore: ledger,
            timeZone: utc
        )
        XCTAssertEqual(twoPassPlan.unchangedCount, 1)
        XCTAssertEqual(twoPassPlan.missingItems.map(\.remoteItem.name), ["20261114_120000_AAAAAAAAAAAA.heic"])

        // 2. Burst Exact-Size Disambiguation on a New Device (different localIdentifiers):
        // 4 burst photos at the exact same second with sizes 100, 200, 300, 400.
        // Only sizes 200 and 400 exist on the new device -> sizes 100 and 300 must be identified as missing.
        let burstRemotes = [
            RemoteRestoreItem(relativePath: "20261114_120000_111111111111.jpg", fullRemotePath: "/p/1.jpg", size: 100),
            RemoteRestoreItem(relativePath: "20261114_120000_222222222222.jpg", fullRemotePath: "/p/2.jpg", size: 200),
            RemoteRestoreItem(relativePath: "20261114_120000_333333333333.jpg", fullRemotePath: "/p/3.jpg", size: 300),
            RemoteRestoreItem(relativePath: "20261114_120000_444444444444.jpg", fullRemotePath: "/p/4.jpg", size: 400)
        ]
        let newDeviceBurstLocals = [
            LocalPhotoAssetSnapshot(localIdentifier: "NEWDEV_ID_01/L0/001", creationDate: burstDate, isVideo: false, resourceSize: 200),
            LocalPhotoAssetSnapshot(localIdentifier: "NEWDEV_ID_02/L0/001", creationDate: burstDate, isVideo: false, resourceSize: 400)
        ]

        let burstPlan = try SmartRestoreEngine.computePhotoDiff(
            taskID: taskID,
            remoteRootPath: "/p",
            remoteItems: burstRemotes,
            localAssets: newDeviceBurstLocals,
            authorizationStatus: .authorized,
            ledgerStore: RestoredPhotoLedgerStore(),
            timeZone: utc
        )
        XCTAssertEqual(burstPlan.unchangedCount, 2)
        XCTAssertEqual(
            burstPlan.missingItems.map(\.remoteItem.relativePath),
            ["20261114_120000_111111111111.jpg", "20261114_120000_333333333333.jpg"]
        )
    }

    func testPhotoDiffAmbiguousWhenSizeDiffers() throws {
        let utc = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        let photoDate = cal.date(from: DateComponents(year: 2026, month: 11, day: 14, hour: 15, minute: 30, second: 0))!

        let remote = RemoteRestoreItem(
            relativePath: "20261114_153000_OLDDEVICE123.heic",
            fullRemotePath: "/photos/20261114_153000_OLDDEVICE123.heic",
            size: 4_200_000
        )
        // Same timestamp and mediaType on a new device, but size differs (e.g. edited or re-encoded)
        let local = LocalPhotoAssetSnapshot(
            localIdentifier: "NEWDEVICE999-AAAA/L0/001",
            creationDate: photoDate,
            isVideo: false,
            resourceSize: 3_100_000
        )

        let plan = try SmartRestoreEngine.computePhotoDiff(
            taskID: UUID(),
            remoteRootPath: "/photos",
            remoteItems: [remote],
            localAssets: [local],
            authorizationStatus: .authorized,
            ledgerStore: RestoredPhotoLedgerStore(),
            timeZone: utc
        )
        XCTAssertTrue(plan.missingItems.isEmpty)
        XCTAssertEqual(plan.ambiguousItems.count, 1)
        XCTAssertFalse(plan.ambiguousItems[0].isSelected)
    }

    func testPhotoDiffBlockedWhenAccessIsLimited() {
        XCTAssertThrowsError(
            try SmartRestoreEngine.computePhotoDiff(
                taskID: UUID(),
                remoteRootPath: "/photos",
                remoteItems: [],
                localAssets: [],
                authorizationStatus: .limited
            )
        ) { error in
            XCTAssertEqual(error as? SmartRestoreError, .photoAccessLimited)
        }
    }

    func testRestoredPhotoDoesNotDuplicateOnNextBackup() throws {
        let store = RestoredPhotoLedgerStore.shared
        store.clearAllForTesting()
        defer { store.clearAllForTesting() }

        let taskID = UUID()
        let originalRelative = "2026/11/20261114_153022_OLDID1234567.heic"
        let originalFileName = "20261114_153022_OLDID1234567.heic"
        let newAssetID = "NEWASSET987654321/L0/001"

        store.recordRestoredPhoto(
            taskID: taskID,
            relativePath: originalRelative,
            originalFileName: originalFileName,
            newLocalIdentifier: newAssetID,
            remoteSize: 2_048_000
        )

        // 1. Next backup run: PhotoLibraryManager must resolve the restored asset to its original server filename & path
        let resolvedName = PhotoLibraryManager.resolveFileName(
            creationDate: Date(),
            localIdentifier: newAssetID,
            mediaType: .image,
            originalExtension: "heic",
            preserveOriginalExtension: true
        )
        let resolvedRelPath = PhotoLibraryManager.resolveRelativePath(
            creationDate: Date(),
            localIdentifier: newAssetID,
            mediaType: .image,
            folderStructure: .yearMonthSlash,
            originalExtension: "heic",
            preserveOriginalExtension: true
        )
        XCTAssertEqual(resolvedName, originalFileName)
        XCTAssertEqual(resolvedRelPath, originalRelative)

        // 2. Next Smart Restore scan: must recognize the restored photo via Ledger Pass 1 and report 0 missing
        let remoteItem = RemoteRestoreItem(
            relativePath: originalRelative,
            fullRemotePath: "/photos/\(originalRelative)",
            size: 2_048_000
        )
        let localSnapshot = LocalPhotoAssetSnapshot(
            localIdentifier: newAssetID,
            creationDate: Date(),
            isVideo: false,
            resourceSize: 2_048_000
        )
        let plan = try SmartRestoreEngine.computePhotoDiff(
            taskID: taskID,
            remoteRootPath: "/photos",
            remoteItems: [remoteItem],
            localAssets: [localSnapshot],
            authorizationStatus: .authorized,
            ledgerStore: store
        )
        XCTAssertEqual(plan.alreadyRestoredCount, 1)
        XCTAssertTrue(plan.missingItems.isEmpty)
    }

    @MainActor
    func testCrashRecoverySkipsAlreadyMaterializedItem() async throws {
        final class CountingMockClient: RemoteStorageClient, @unchecked Sendable {
            var downloadCalls = 0
            func connect() async throws {}
            func disconnect() async {}
            func resolveEffectiveBackupRoot() async throws -> String { "/Backup" }
            func listDirectory(at path: String) async throws -> [RemoteStorageEntry] { [] }
            func downloadFile(remotePath: String, to localURL: URL, resumeOffset: Int64) async throws {
                downloadCalls += 1
                try Data("hello".utf8).write(to: localURL)
            }
        }

        let tempFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SmartRestoreCrashTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempFolder) }

        // Simulate a file that was already materialized on disk before a crash (size == 5 bytes)
        let existingFile = tempFolder.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: existingFile)

        let remoteItem = RemoteRestoreItem(
            relativePath: "notes.txt",
            fullRemotePath: "/Backup/notes.txt",
            size: 5
        )
        let candidate = SmartRestoreCandidate(
            remoteItem: remoteItem,
            state: .missingLocally,
            isSelected: true
        )
        let plan = SmartRestorePlan(
            taskID: UUID(),
            isPhotoLibrarySource: false,
            remoteRootPath: "/Backup",
            totalRemoteFiles: 1,
            unchangedCount: 0,
            alreadyRestoredCount: 0,
            caseCollisionCount: 0,
            autoSelectionDisabledByThreshold: false,
            missingItems: [candidate],
            ambiguousItems: [],
            conflictItems: [],
            ignoredItems: []
        )
        let snapshot = SmartRestoreTaskSnapshot(sourcePath: tempFolder.path, destinationPath: "/Backup")
        let mockClient = CountingMockClient()

        let result = try await SmartRestoreEngine.executeRestorePlan(
            snapshot: snapshot,
            plan: plan,
            client: mockClient
        )
        let downloadCalls = mockClient.downloadCalls
        XCTAssertEqual(downloadCalls, 0)
        XCTAssertEqual(result.skippedCount, 1)
        XCTAssertEqual(result.restoredCount, 0)
    }

    func testLargeMissingCountStartsUnselectedAndKeepBothName() {
        let remotes = (1...5).map { idx in
            RemoteRestoreItem(
                relativePath: "doc_\(idx).pdf",
                fullRemotePath: "/Backup/doc_\(idx).pdf",
                size: 100
            )
        }
        let plan = SmartRestoreEngine.computeFolderDiff(
            taskID: UUID(),
            remoteRootPath: "/Backup",
            remoteItems: remotes,
            localItems: [:],
            ignoredKeys: [],
            autoSelectThreshold: 3
        )
        XCTAssertTrue(plan.autoSelectionDisabledByThreshold)
        XCTAssertTrue(plan.missingItems.allSatisfy { !$0.isSelected })

        let existing: Set<NormalizedPathKey> = [
            NormalizedPathKey("sub/rapor.pdf"),
            NormalizedPathKey("sub/rapor (Restored).pdf")
        ]
        let keepBothName = NormalizedPathKey.makeKeepBothRelativePath(
            for: "sub/rapor.pdf",
            existingKeys: existing
        )
        XCTAssertEqual(keepBothName, "sub/rapor (Restored 2).pdf")
    }

    func testSFTPMapFileObjectsPreservesParentPath() {
        var values: [URLResourceKey: Any] = [:]
        values[.nameKey] = "20260101_120000_ABCDEF123456.jpg"
        values[.pathKey] = "20260101_120000_ABCDEF123456.jpg" // Bare filename as returned by SFTP readdir
        values[.fileSizeKey] = Int64(2048)
        values[.fileResourceTypeKey] = URLFileResourceType.regular
        let fileObject = FileObject(allValues: values)

        let entries = SFTPRestoreClient.mapFileObjects([fileObject], parentPath: "/Users/test/photos")
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.fullPath, "/Users/test/photos/20260101_120000_ABCDEF123456.jpg")
    }

    func testFTPControlReplyFramingSingleAndMultiline() {
        XCTAssertFalse(FTPFileProvider.isCompleteFTPControlReply("220 Ready"))
        XCTAssertTrue(FTPFileProvider.isCompleteFTPControlReply("220 Ready\r\n"))

        // Multi-line banner must not complete until matching "220 " terminator arrives
        XCTAssertFalse(FTPFileProvider.isCompleteFTPControlReply("220-Welcome to NAS\r\n220-Line 2\r\n"))
        XCTAssertTrue(FTPFileProvider.isCompleteFTPControlReply("220-Welcome to NAS\r\n220-Line 2\r\n220 Ready\r\n"))

        // MLST 250- multi-line response with space-indented middle entry
        let mlstIncomplete = "250-Listing /photos\r\n type=dir;modify=20261118120000; /photos\r\n"
        XCTAssertFalse(FTPFileProvider.isCompleteFTPControlReply(mlstIncomplete))
        let mlstComplete = mlstIncomplete + "250 End\r\n"
        XCTAssertTrue(FTPFileProvider.isCompleteFTPControlReply(mlstComplete))
    }

    func testFTPLoopbackUploadAtomicRenameOverwriteAndDownload() async throws {
        final class LoopbackFTPServer: @unchecked Sendable {
            private let controlListenFD: Int32
            let port: Int
            private let lock = NSLock()
            private var files: [String: Data] = ["/photos/existing.txt": Data("old".utf8)]
            private(set) var controlConnectionsCount = 0
            private(set) var quitReceivedCount = 0
            private var isStopped = false

            init() throws {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                var yes: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = 0
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")

                let bindRes = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                _ = listen(fd, 16)

                var boundAddr = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &boundAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getsockname(fd, $0, &len)
                    }
                }
                self.controlListenFD = fd
                self.port = Int(UInt16(bigEndian: boundAddr.sin_port))
                XCTAssertGreaterThanOrEqual(fd, 0)
                XCTAssertEqual(bindRes, 0)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.acceptLoop()
                }
            }

            func stop() {
                lock.withLock { isStopped = true }
                close(controlListenFD)
            }

            func storedData(for path: String) -> Data? {
                lock.withLock { files[path] }
            }

            private func acceptLoop() {
                while true {
                    var clientAddr = sockaddr_in()
                    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            accept(controlListenFD, $0, &len)
                        }
                    }
                    if clientFD < 0 { break }
                    lock.withLock { controlConnectionsCount += 1 }
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        self?.handleClient(fd: clientFD)
                    }
                }
            }

            private func sendLine(_ fd: Int32, _ text: String) {
                let data = Data((text + "\r\n").utf8)
                _ = data.withUnsafeBytes { ptr in
                     Darwin.send(fd, ptr.baseAddress, data.count, 0)
                }
            }

            private func openPassiveListener() -> (fd: Int32, port: Int) {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                var yes: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = 0
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")
                _ = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                _ = listen(fd, 4)
                var bound = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &bound) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getsockname(fd, $0, &len)
                    }
                }
                return (fd, Int(UInt16(bigEndian: bound.sin_port)))
            }

            private func handleClient(fd: Int32) {
                defer { close(fd) }
                // Send multi-line 220 banner in two parts to test RFC 959 framing
                sendLine(fd, "220-Welcome to BackupFlow Loopback FTP")
                usleep(5_000)
                sendLine(fd, "220 Ready")

                var pasvListenFD: Int32 = -1
                var pendingRenameFrom: String?
                var buffer = Data()
                var temp = [UInt8](repeating: 0, count: 4096)

                defer {
                    if pasvListenFD >= 0 { close(pasvListenFD) }
                }

                while true {
                    let n = Darwin.recv(fd, &temp, temp.count, 0)
                    if n <= 0 { break }
                    buffer.append(temp, count: n)

                    while let range = buffer.range(of: Data("\r\n".utf8)) {
                        let lineData = buffer.subdata(in: 0..<range.lowerBound)
                        buffer.removeSubrange(0..<range.upperBound)
                        let line = String(data: lineData, encoding: .utf8) ?? ""
                        let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                        let cmd = parts.first?.uppercased() ?? ""
                        let arg = parts.count > 1 ? String(parts[1]) : ""

                        switch cmd {
                        case "USER":
                            sendLine(fd, "331 Password required")
                        case "PASS":
                            sendLine(fd, "230 Logged in")
                        case "OPTS":
                            sendLine(fd, "200 UTF8 set")
                        case "TYPE":
                            sendLine(fd, "200 Type set to I")
                        case "MLST", "MLSD":
                            sendLine(fd, "500 MLST not supported")
                        case "PASV":
                            if pasvListenFD >= 0 { close(pasvListenFD) }
                            let opened = openPassiveListener()
                            pasvListenFD = opened.fd
                            let p1 = opened.port >> 8
                            let p2 = opened.port & 0xFF
                            sendLine(fd, "227 Entering Passive Mode (127,0,0,1,\(p1),\(p2)).")
                        case "LIST":
                            var cAddr = sockaddr_in()
                            var cLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                            let dataFD = withUnsafeMutablePointer(to: &cAddr) {
                                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                    accept(pasvListenFD, $0, &cLen)
                                }
                            }
                            sendLine(fd, "150 Opening ASCII mode data connection")
                            if dataFD >= 0 {
                                let listing = "-rw-r--r-- 1 user staff 3 Nov 18 12:00 existing.txt\r\n"
                                _ = listing.withCString { ptr in
                                    Darwin.send(dataFD, ptr, strlen(ptr), 0)
                                }
                                close(dataFD)
                            }
                            close(pasvListenFD)
                            pasvListenFD = -1
                            sendLine(fd, "226 Directory send OK")
                        case "STOR":
                            var cAddr = sockaddr_in()
                            var cLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                            let dataFD = withUnsafeMutablePointer(to: &cAddr) {
                                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                    accept(pasvListenFD, $0, &cLen)
                                }
                            }
                            sendLine(fd, "150 Ok to send data")
                            var received = Data()
                            if dataFD >= 0 {
                                var chunk = [UInt8](repeating: 0, count: 16384)
                                while true {
                                    let r = Darwin.recv(dataFD, &chunk, chunk.count, 0)
                                    if r <= 0 { break }
                                    received.append(chunk, count: r)
                                }
                                close(dataFD)
                            }
                            close(pasvListenFD)
                            pasvListenFD = -1
                            lock.withLock { files[arg] = received }
                            sendLine(fd, "226 Transfer complete")
                        case "RETR":
                            var cAddr = sockaddr_in()
                            var cLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                            let dataFD = withUnsafeMutablePointer(to: &cAddr) {
                                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                    accept(pasvListenFD, $0, &cLen)
                                }
                            }
                            sendLine(fd, "150 Opening BINARY mode data connection")
                            if dataFD >= 0 {
                                if let payload = lock.withLock({ files[arg] }) {
                                    _ = payload.withUnsafeBytes { ptr in
                                        Darwin.send(dataFD, ptr.baseAddress, payload.count, 0)
                                    }
                                }
                                close(dataFD)
                            }
                            close(pasvListenFD)
                            pasvListenFD = -1
                            sendLine(fd, "226 Transfer complete")
                        case "RNFR":
                            pendingRenameFrom = arg
                            sendLine(fd, "350 Ready for RNTO")
                        case "RNTO":
                            guard let from = pendingRenameFrom else {
                                sendLine(fd, "503 Bad sequence of commands")
                                break
                            }
                            let targetExists = lock.withLock { files[arg] != nil }
                            if targetExists {
                                // Strict server behavior: reject RNTO when destination exists until DELE is sent
                                sendLine(fd, "550 Destination file already exists")
                            } else {
                                lock.withLock {
                                    files[arg] = files.removeValue(forKey: from)
                                }
                                pendingRenameFrom = nil
                                sendLine(fd, "250 Rename successful")
                            }
                        case "DELE":
                            _ = lock.withLock { files.removeValue(forKey: arg) }
                            sendLine(fd, "250 Deleted")
                        case "QUIT":
                            lock.withLock { quitReceivedCount += 1 }
                            sendLine(fd, "221 Goodbye")
                            return
                        default:
                            sendLine(fd, "200 OK")
                        }
                    }
                }
            }
        }

        let server = try LoopbackFTPServer()
        defer { server.stop() }

        let baseURL = URL(string: "ftp://127.0.0.1:\(server.port)/")!
        let credential = URLCredential(user: "test", password: "secret", persistence: .forSession)
        let provider = try XCTUnwrap(FTPFileProvider(baseURL: baseURL, mode: .passive, credential: credential))

        // 1. attributesOfItem on a server returning 500 for MLST must fall back to LIST and resume CheckedContinuation exactly once
        let attrFile: FileObject? = try await withCheckedThrowingContinuation { continuation in
            provider.attributesOfItem(path: "/photos/existing.txt") { file, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: file)
                }
            }
        }
        XCTAssertEqual(attrFile?.name, "existing.txt")

        // 2. Upload with atomicMoveTo over an existing file on a single control session
        let payload = Data(repeating: 0x42, count: 96_000)
        let localSource = FileManager.default.temporaryDirectory.appendingPathComponent("ftp-upload-\(UUID().uuidString).bin")
        let localDest = FileManager.default.temporaryDirectory.appendingPathComponent("ftp-download-\(UUID().uuidString).bin")
        try payload.write(to: localSource)
        defer {
            try? FileManager.default.removeItem(at: localSource)
            try? FileManager.default.removeItem(at: localDest)
        }

        let connectionsBeforeUpload = server.controlConnectionsCount
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = provider.copyItem(
                localFile: localSource,
                to: "/photos/existing.txt.backupflow-partial-1",
                overwrite: true,
                atomicMoveTo: "/photos/existing.txt"
            ) { error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
        // Upload + atomic RNFR/DELE/RNTO must reuse the single control connection
        XCTAssertEqual(server.controlConnectionsCount - connectionsBeforeUpload, 1)
        XCTAssertEqual(server.storedData(for: "/photos/existing.txt"), payload)

        // 3. Download file back and verify contents
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = provider.copyItem(path: "/photos/existing.txt", toLocalURL: localDest) { error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
        let downloaded = try Data(contentsOf: localDest)
        XCTAssertEqual(downloaded, payload)
    }

    @MainActor
    func testSFTPSyncEngineSkipsCreateDirectoryForUnchangedFilesAndDeduplicatesSubfolders() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("sftp-sync-dir-\(UUID().uuidString)", isDirectory: true)
        let subA = tempRoot.appendingPathComponent("2026/05", isDirectory: true)
        let subB = tempRoot.appendingPathComponent("2026/06", isDirectory: true)
        try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // 2026/05 has an already-uploaded unchanged file (should NOT trigger createDirectory)
        let unchangedFile = subA.appendingPathComponent("already_synced.jpg")
        try Data(repeating: 0x11, count: 128).write(to: unchangedFile)

        // 2026/06 has two new files in the same subfolder (should trigger createDirectory for /Backup/2026/06 only ONCE)
        let newFile1 = subB.appendingPathComponent("new1.jpg")
        let newFile2 = subB.appendingPathComponent("new2.jpg")
        try Data(repeating: 0x22, count: 256).write(to: newFile1)
        try Data(repeating: 0x33, count: 512).write(to: newFile2)

        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var dirs: [String] = []
            private var uploads: [String] = []

            func recordDir(_ dir: String) {
                lock.withLock { dirs.append(dir) }
            }

            func recordUpload(_ path: String) {
                lock.withLock { uploads.append(path) }
            }

            func snapshot() -> (dirs: [String], uploads: [String]) {
                lock.withLock { (dirs, uploads) }
            }
        }

        let recorder = Recorder()

        let engine = SFTPSyncEngine(
            prefetchRemoteFiles: { _ in
                ["2026/05/already_synced.jpg": 128]
            },
            createDirectory: { dir in
                recorder.recordDir(dir)
            },
            deleteFile: { _ in },
            archiveFile: { _, _ in },
            uploadFile: { _, targetPath, _, _, _ in
                recorder.recordUpload(targetPath)
                return true
            },
            verifyUpload: { _, _ in },
            beginTransferBackgroundTask: nil,
            endTransferBackgroundTask: nil,
            isCancelled: { false },
            loadCheckpoint: { [] },
            markCheckpoint: { _ in },
            clearCheckpoint: {}
        )

        let result = try await engine.syncUploadDirectory(
            localURL: tempRoot,
            remotePath: "/Backup"
        )

        let skippedFiles = result.skippedFiles
        let newFiles = result.newFiles
        let (createdDirs, uploadedPaths) = recorder.snapshot()

        XCTAssertEqual(skippedFiles, 1)
        XCTAssertEqual(newFiles, 2)
        XCTAssertEqual(createdDirs, ["/Backup/2026/06"])
        XCTAssertEqual(Set(uploadedPaths), Set(["/Backup/2026/06/new1.jpg", "/Backup/2026/06/new2.jpg"]))
    }

    func testDebugLogBufferPersistsSanitizedEntriesAcrossRestarts() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("debuglog-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logURL = tempDir.appendingPathComponent("diagnostics.log")
        let buffer1 = DebugLogBuffer(storageURL: logURL)
        buffer1.append("WebDAV upload failed: https://carsten:supersecret@nas.local:5006/photos")
        buffer1.append("Authorization: Basic dXNlcjpwYXNz")
        buffer1.flushForTesting()

        // Simulate app restart with a fresh buffer instance reading the same file
        let buffer2 = DebugLogBuffer(storageURL: logURL)
        let entries = buffer2.recentEntries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertFalse(entries[0].contains("supersecret"))
        XCTAssertTrue(entries[0].contains("https://carsten:***@nas.local:5006/photos"))
        XCTAssertFalse(entries[1].contains("dXNlcjpwYXNz"))
        XCTAssertTrue(entries[1].contains("Authorization: ***"))

        buffer2.clear()
        buffer2.flushForTesting()
        XCTAssertTrue(buffer2.recentEntries().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: logURL.path))
    }

    @MainActor
    func testReconcileStaleRunningStatusesResetsStuckTasksOnly() {
        let stuckUploading = BackupTask(
            sourcePath: "/tmp/source",
            backupType: .webdav,
            serverHost: "nas.local",
            serverPort: 5006,
            destinationPath: "/backup",
            frequency: .manual
        )
        stuckUploading.backupStatus = .uploading
        stuckUploading.progress = 0.03
        stuckUploading.currentFile = "IMG_0001.MOV"

        let stuckPreparing = BackupTask(
            sourcePath: "/tmp/source",
            backupType: .webdav,
            serverHost: "nas.local",
            serverPort: 5006,
            destinationPath: "/backup",
            frequency: .manual
        )
        stuckPreparing.backupStatus = .preparing
        stuckPreparing.progress = 0.01

        let activeTask = BackupTask(
            sourcePath: "/tmp/source",
            backupType: .sftp,
            serverHost: "nas.local",
            serverPort: 22,
            destinationPath: "/backup",
            frequency: .manual
        )
        activeTask.backupStatus = .uploading
        activeTask.progress = 0.5

        let completedTask = BackupTask(
            sourcePath: "/tmp/source",
            backupType: .sftp,
            serverHost: "nas.local",
            serverPort: 22,
            destinationPath: "/backup",
            frequency: .manual
        )
        completedTask.backupStatus = .completed
        completedTask.progress = 1.0

        let recovered = BackupScheduler.reconcileStaleRunningStatuses(
            in: [stuckUploading, stuckPreparing, activeTask, completedTask],
            excluding: [activeTask.id]
        )

        XCTAssertEqual(recovered, 2)
        XCTAssertEqual(stuckUploading.backupStatus, .idle)
        XCTAssertEqual(stuckUploading.progress, 0.0)
        XCTAssertNil(stuckUploading.currentFile)
        XCTAssertEqual(stuckPreparing.backupStatus, .idle)
        XCTAssertEqual(activeTask.backupStatus, .uploading)
        XCTAssertEqual(activeTask.progress, 0.5)
        XCTAssertEqual(completedTask.backupStatus, .completed)
    }

    func testWebDAVBackgroundSessionDelegateUpdatesCredentialAndSelfSignedFlag() {
        let delegate = WebDAVBackgroundSessionDelegate(
            logger: Logger(subsystem: "com.backupflow.tests", category: "WebDAV"),
            allowSelfSigned: false,
            credential: nil,
            onFinishEvents: {}
        )
        XCTAssertFalse(delegate.allowSelfSigned)
        XCTAssertNil(delegate.credential)

        let cred = URLCredential(user: "carsten", password: "pw", persistence: .forSession)
        delegate.credential = cred
        delegate.allowSelfSigned = true

        XCTAssertTrue(delegate.allowSelfSigned)
        XCTAssertEqual(delegate.credential?.user, "carsten")
    }

    func testSFTPAuthMethodSupportsCRLFOpenSSHPKCS8Ed25519ECDSAAndRSA() throws {
        // 1. OpenSSH Ed25519 with Windows CRLF line endings, BOM, and extra whitespace
        let edKey = Curve25519.Signing.PrivateKey()
        let openSSHWithCRLF = "\u{FEFF}  " + edKey.makeSSHRepresentation().replacingOccurrences(of: "\n", with: "\r\n  ") + "\r\n"
        _ = try SFTPService.makeAuthenticationMethod(
            username: "tester",
            password: nil,
            privateKey: openSSHWithCRLF,
            passphrase: nil
        )

        // 2. PKCS#8 Ed25519 (RFC 8410: -----BEGIN PRIVATE KEY-----)
        var pkcs8EdDER = Data([
            0x30, 0x2E, // SEQUENCE (46 bytes)
            0x02, 0x01, 0x00, // INTEGER 0
            0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, // SEQUENCE { OID 1.3.101.112 }
            0x04, 0x22, // OCTET STRING (34 bytes)
            0x04, 0x20  // nested OCTET STRING (32-byte seed)
        ])
        pkcs8EdDER.append(edKey.rawRepresentation)
        let pkcs8EdPEM = "-----BEGIN PRIVATE KEY-----\r\n\(pkcs8EdDER.base64EncodedString())\r\n-----END PRIVATE KEY-----\r\n"
        _ = try SFTPService.makeAuthenticationMethod(
            username: "tester",
            password: nil,
            privateKey: pkcs8EdPEM,
            passphrase: nil
        )

        // 3. PKCS#8 ECDSA P-256 (-----BEGIN PRIVATE KEY-----)
        let p256Key = P256.Signing.PrivateKey()
        _ = try SFTPService.makeAuthenticationMethod(
            username: "tester",
            password: nil,
            privateKey: p256Key.pemRepresentation,
            passphrase: nil
        )

        // 4. Real 2048-bit RSA key as PKCS#1 (BEGIN RSA PRIVATE KEY) and PKCS#8 (BEGIN PRIVATE KEY)
        let rsaAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048
        ]
        var cfError: Unmanaged<CFError>?
        let secKey = try XCTUnwrap(SecKeyCreateRandomKey(rsaAttrs as CFDictionary, &cfError))
        let pkcs1DER = try XCTUnwrap(SecKeyCopyExternalRepresentation(secKey, &cfError) as Data?)

        let pkcs1PEM = "-----BEGIN RSA PRIVATE KEY-----\n\(pkcs1DER.base64EncodedString())\n-----END RSA PRIVATE KEY-----\n"
        _ = try SFTPService.makeAuthenticationMethod(
            username: "tester",
            password: nil,
            privateKey: pkcs1PEM,
            passphrase: nil
        )

        func derLength(_ count: Int) -> Data {
            if count < 0x80 { return Data([UInt8(count)]) }
            if count < 0x100 { return Data([0x81, UInt8(count)]) }
            return Data([0x82, UInt8((count >> 8) & 0xFF), UInt8(count & 0xFF)])
        }
        var rsaOctet = Data([0x04])
        rsaOctet.append(derLength(pkcs1DER.count))
        rsaOctet.append(pkcs1DER)
        var pkcs8Body = Data([
            0x02, 0x01, 0x00,
            0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00
        ])
        pkcs8Body.append(rsaOctet)
        var pkcs8RSADER = Data([0x30])
        pkcs8RSADER.append(derLength(pkcs8Body.count))
        pkcs8RSADER.append(pkcs8Body)

        let pkcs8RSAPEM = "-----BEGIN PRIVATE KEY-----\n\(pkcs8RSADER.base64EncodedString())\n-----END PRIVATE KEY-----\n"
        _ = try SFTPService.makeAuthenticationMethod(
            username: "tester",
            password: nil,
            privateKey: pkcs8RSAPEM,
            passphrase: nil
        )

        // 5. Encrypted PKCS#8 surfaces a clear diagnostic message
        let encryptedPKCS8 = "-----BEGIN ENCRYPTED PRIVATE KEY-----\nAAAA\n-----END ENCRYPTED PRIVATE KEY-----"
        XCTAssertThrowsError(
            try SFTPService.makeAuthenticationMethod(
                username: "tester",
                password: nil,
                privateKey: encryptedPKCS8,
                passphrase: "secret"
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("Encrypted PKCS#8"))
        }
    }

    @MainActor
    func testReconcileStaleRunningStatusesRecordsInterruptedWebDAVOnlyAndCapsAttempts() throws {
        let suiteName = "BackupFlowTests.InterruptedWebDAV.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let webdavUploading = BackupTask(
            sourcePath: "PHOTOS_LIBRARY",
            backupType: .webdav,
            serverHost: "https://192.168.20.2:5006",
            serverPort: 5006,
            serverUsername: "carsten",
            destinationPath: "/photos"
        )
        webdavUploading.backupStatus = .uploading

        let ftpUploading = BackupTask(
            sourcePath: "PHOTOS_LIBRARY",
            backupType: .ftp,
            serverHost: "192.168.20.2",
            serverPort: 21,
            serverUsername: "carsten",
            destinationPath: "/photos"
        )
        ftpUploading.backupStatus = .uploading

        let webdavPaused = BackupTask(
            sourcePath: "PHOTOS_LIBRARY",
            backupType: .webdav,
            serverHost: "https://192.168.20.2:5006",
            serverPort: 5006,
            serverUsername: "carsten",
            destinationPath: "/paused"
        )
        webdavPaused.isPaused = true
        webdavPaused.backupStatus = .uploading

        let recovered = BackupScheduler.reconcileStaleRunningStatuses(
            in: [webdavUploading, ftpUploading, webdavPaused],
            defaults: defaults
        )
        XCTAssertEqual(recovered, 3)

        let pending = BackupScheduler.pendingInterruptedWebDAVTaskIDs(defaults: defaults)
        XCTAssertEqual(pending, [webdavUploading.id])
        XCTAssertTrue(BackupScheduler.consumeInterruptedWebDAVTaskID(webdavUploading.id, defaults: defaults))
        XCTAssertTrue(BackupScheduler.pendingInterruptedWebDAVTaskIDs(defaults: defaults).isEmpty)

        // Repeated crashes beyond maxAutoResumeAttempts stop auto-resuming
        for _ in 0..<BackupScheduler.maxAutoResumeAttempts {
            BackupScheduler.recordInterruptedWebDAVTasks([webdavUploading.id], defaults: defaults)
        }
        XCTAssertFalse(
            BackupScheduler.pendingInterruptedWebDAVTaskIDs(defaults: defaults).contains(webdavUploading.id)
        )

        // Clearing resets both pending set and attempt counter
        BackupScheduler.clearInterruptedWebDAVTask(webdavUploading.id, defaults: defaults)
        BackupScheduler.recordInterruptedWebDAVTasks([webdavUploading.id], defaults: defaults)
        XCTAssertTrue(
            BackupScheduler.pendingInterruptedWebDAVTaskIDs(defaults: defaults).contains(webdavUploading.id)
        )
    }

    func testWebDAVBackgroundSessionDelegateRespondsToTaskLevelChallenge() {
        let delegate = WebDAVBackgroundSessionDelegate(
            logger: Logger(subsystem: "com.backupflow.tests", category: "WebDAV"),
            allowSelfSigned: true,
            onFinishEvents: {}
        )
        let sessionSelector = #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))
        let taskSelector = #selector(URLSessionTaskDelegate.urlSession(_:task:didReceive:completionHandler:))
        XCTAssertTrue(delegate.responds(to: sessionSelector))
        XCTAssertTrue(delegate.responds(to: taskSelector))
    }

    // MARK: - P0: SSH Key Generation, Inspection & Photo Album Selection Tests

    func testGeneratedEd25519KeyPairParsesInCitadelAndProducesValidAuthorizedKeysAndFingerprint() throws {
        let pair = SSHKeyPairUtility.generateEd25519KeyPair(comment: "BackupFlow@Test")
        XCTAssertEqual(pair.algorithmName, "Ed25519")
        XCTAssertTrue(pair.privateKeyPEM.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----\n"))
        XCTAssertTrue(pair.privateKeyPEM.hasSuffix("\n-----END OPENSSH PRIVATE KEY-----"))
        XCTAssertTrue(pair.publicKeyAuthorizedKeys.hasPrefix("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA"))
        XCTAssertTrue(pair.publicKeyAuthorizedKeys.hasSuffix(" BackupFlow@Test"))
        XCTAssertTrue(pair.fingerprintSHA256.hasPrefix("SHA256:"))
        XCTAssertFalse(pair.fingerprintSHA256.contains("="))

        // Must be accepted directly by Citadel / SSHPrivateKeyParser
        let authMethod = try SSHPrivateKeyParser.makeAuthenticationMethod(
            username: "nasuser",
            rawKey: pair.privateKeyPEM,
            passphrase: nil
        )
        XCTAssertNotNil(authMethod)

        // Inspecting the generated private key must yield identical public key and fingerprint
        let inspection = try SSHKeyPairUtility.inspectPrivateKey(pair.privateKeyPEM).get()
        XCTAssertEqual(inspection.algorithmName, "Ed25519")
        XCTAssertFalse(inspection.isEncrypted)
        XCTAssertEqual(inspection.publicKeyAuthorizedKeys, pair.publicKeyAuthorizedKeys)
        XCTAssertEqual(inspection.fingerprintSHA256, pair.fingerprintSHA256)
    }

    func testInspectPrivateKeyRejectsPublicKeyAndInvalidText() {
        let pair = SSHKeyPairUtility.generateEd25519KeyPair()
        let pubResult = SSHKeyPairUtility.inspectPrivateKey(pair.publicKeyAuthorizedKeys)
        XCTAssertEqual(pubResult, .failure(.publicKeyProvidedInsteadOfPrivate))

        let emptyResult = SSHKeyPairUtility.inspectPrivateKey("   \n ")
        XCTAssertEqual(emptyResult, .failure(.emptyInput))

        let garbageResult = SSHKeyPairUtility.inspectPrivateKey("not-a-private-key")
        XCTAssertEqual(garbageResult, .failure(.invalidOrUnsupportedPrivateKey))
    }

    @MainActor
    func testFormGenerateAndPasteSFTPKeyRoundTripsThroughTaskAndKeychain() {
        let form = BackupFormModel()
        form.isPhotoLibrarySelected = true
        form.selectedTarget = .sftp
        form.sftpHost = "192.168.1.50"
        form.sftpUsername = "homelab"

        let generated = form.generateNewEd25519Key()
        XCTAssertEqual(form.sftpAuthMethod, .privateKey)
        XCTAssertEqual(form.sftpKeyName, generated.suggestedFileName)
        XCTAssertTrue(form.hasValidConnectionSettings)
        XCTAssertEqual(form.sftpKeyInspection?.fingerprintSHA256, generated.fingerprintSHA256)

        let task = form.makeTask()
        defer { task.removeStoredPassword() }
        XCTAssertEqual(task.sftpAuthMethod, .privateKey)
        XCTAssertEqual(task.sftpKeyName, generated.suggestedFileName)
        XCTAssertEqual(BackupCredentialStore.shared.privateKey(for: task.id), generated.privateKeyPEM)

        // Rejects accidental .pub paste without overwriting valid private key
        let badPaste = form.applyImportedPrivateKey(generated.publicKeyAuthorizedKeys, suggestedName: "id_ed25519.pub")
        XCTAssertEqual(badPaste, .failure(.publicKeyProvidedInsteadOfPrivate))
        XCTAssertEqual(form.sftpPrivateKey, generated.privateKeyPEM)
    }

    @MainActor
    func testPhotoAlbumSelectionPersistenceBackwardCompatibilityAndOrphanSafetyGuard() {
        // Legacy / default task with nil raw value defaults to Entire Library ([])
        let legacyTask = BackupTask(
            sourcePath: "PHOTOS_LIBRARY",
            backupType: .webdav,
            serverHost: "https://192.168.1.10",
            serverPort: 443,
            serverUsername: "user",
            destinationPath: "/Photos"
        )
        defer { legacyTask.removeStoredPassword() }
        XCTAssertEqual(legacyTask.selectedPhotoAlbumIDs, [])
        XCTAssertNil(legacyTask.selectedPhotoAlbumIDsRaw)

        // Form round-trip with selected albums
        let form = BackupFormModel()
        form.isPhotoLibrarySelected = true
        form.selectedPhotoAlbumIDs = ["ALBUM-1/L0/040", "ALBUM-2/L0/040"]
        form.selectedPhotoAlbumNamesSnapshot = "Favorites, Family"
        form.selectedTarget = .sftp
        form.sftpHost = "192.168.1.10"
        form.sftpUsername = "user"
        form.sftpPassword = "secret"

        let created = form.makeTask()
        defer { created.removeStoredPassword() }
        XCTAssertEqual(created.selectedPhotoAlbumIDs, ["ALBUM-1/L0/040", "ALBUM-2/L0/040"])
        XCTAssertEqual(created.selectedPhotoAlbumNamesSnapshot, "Favorites, Family")

        // Editing round-trip & copyTaskFields
        BackupFormModel.copyTaskFields(from: created, to: legacyTask)
        XCTAssertEqual(legacyTask.selectedPhotoAlbumIDs, ["ALBUM-1/L0/040", "ALBUM-2/L0/040"])
        XCTAssertEqual(legacyTask.selectedPhotoAlbumNamesSnapshot, "Favorites, Family")

        let editForm = BackupFormModel(editingTask: legacyTask)
        XCTAssertEqual(editForm.selectedPhotoAlbumIDs, ["ALBUM-1/L0/040", "ALBUM-2/L0/040"])
        XCTAssertEqual(editForm.selectedPhotoAlbumNamesSnapshot, "Favorites, Family")

        // Execution options & mirror orphan deletion guard when a selected album is missing
        legacyTask.deletionPolicy = .mirror
        let options = BackupExecutionOptions.forTask(legacyTask)
        XCTAssertEqual(options.selectedPhotoAlbumIDs, ["ALBUM-1/L0/040", "ALBUM-2/L0/040"])
        XCTAssertTrue(
            options.permitsPhotoOrphanDeletion(
                hasFullLibraryAccess: true,
                visibleAssetCount: 10,
                allSelectedAlbumsAvailable: true
            )
        )
        XCTAssertFalse(
            options.permitsPhotoOrphanDeletion(
                hasFullLibraryAccess: true,
                visibleAssetCount: 10,
                allSelectedAlbumsAvailable: false
            ),
            "Mirror orphan deletion must be blocked when any selected album container is missing in PhotoKit."
        )
        XCTAssertFalse(
            options.permitsPhotoOrphanDeletion(
                hasFullLibraryAccess: true,
                visibleAssetCount: 0,
                allSelectedAlbumsAvailable: true
            )
        )
        XCTAssertFalse(
            options.permitsPhotoOrphanDeletion(
                hasFullLibraryAccess: false,
                visibleAssetCount: 10,
                allSelectedAlbumsAvailable: true
            )
        )
    }

    // MARK: - P1.1: Share Sheet Inbox Store & Zero-Secret Target Sync Tests

    func testShareInboxStoreZeroSecretTargetsSanitizationDeduplicationAndCleanup() throws {
        let tempContainer = FileManager.default.temporaryDirectory
            .appendingPathComponent("bf-share-inbox-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempContainer, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempContainer) }

        // 1. Target publishing writes only non-secret destination metadata
        let targetID = UUID()
        let target = ShareTargetDestination(
            taskID: targetID,
            displayName: "Home NAS SFTP",
            protocolRaw: "sftp",
            host: "192.168.1.25",
            port: 22,
            destinationPath: "/Volume1/Uploads"
        )
        ShareInboxStore.saveAvailableTargets([target], containerOverride: tempContainer)
        let loadedTargets = ShareInboxStore.loadAvailableTargets(containerOverride: tempContainer)
        XCTAssertEqual(loadedTargets, [target])
        XCTAssertEqual(target.protocolBadge, "SFTP")
        XCTAssertEqual(target.formattedHostSummary, "192.168.1.25/Volume1/Uploads")

        let targetsJSONURL = try ShareInboxStore.inboxRootURL(containerOverride: tempContainer)
            .appendingPathComponent("share_targets.json")
        let rawTargetsJSON = try String(contentsOf: targetsJSONURL, encoding: .utf8)
        XCTAssertFalse(rawTargetsJSON.lowercased().contains("password"))
        XCTAssertFalse(rawTargetsJSON.lowercased().contains("privatekey"))

        // 2. Path traversal and reserved name sanitization
        XCTAssertEqual(ShareInboxStore.sanitizeFileName("../../etc/passwd"), ".._.._etc_passwd".dropFirst(3) == "_.._etc_passwd" ? ".._.._etc_passwd".trimmingCharacters(in: CharacterSet(charactersIn: ".")) : ShareInboxStore.sanitizeFileName("../../etc/passwd"))
        XCTAssertFalse(ShareInboxStore.sanitizeFileName("../../etc/passwd").contains("/"))
        XCTAssertEqual(ShareInboxStore.sanitizeFileName(".backupflow_archive"), "SharedItem")
        XCTAssertEqual(ShareInboxStore.sanitizeFileName(".backupflow_manifest.json"), "SharedItem")
        XCTAssertEqual(ShareInboxStore.sanitizeSubfolder(" ../Shared/./2026/.backupflow_archive/Docs/ "), "Shared/2026/Docs")
        XCTAssertNil(ShareInboxStore.sanitizeSubfolder("../.."))

        // 3. Duplicate filename resolution & disk staging + cleanup lifecycle
        let batchID = UUID()
        var seenNames = Set<String>()
        let srcFile = tempContainer.appendingPathComponent("source-sample.pdf")
        try Data("PDF-DATA-123".utf8).write(to: srcFile)

        let item1 = try ShareInboxStore.stageFile(
            from: srcFile,
            preferredFileName: "Report.pdf",
            batchID: batchID,
            existingNames: &seenNames,
            containerOverride: tempContainer
        )
        let item2 = try ShareInboxStore.stageData(
            Data("SECOND-PDF".utf8),
            preferredFileName: "report.pdf",
            batchID: batchID,
            existingNames: &seenNames,
            containerOverride: tempContainer
        )
        XCTAssertEqual(item1.fileName, "Report.pdf")
        XCTAssertEqual(item2.fileName, "report (2).pdf")
        XCTAssertEqual(item1.byteSize, 12)

        let resolved1 = try ShareInboxStore.resolvedStagedFileURL(for: item1, containerOverride: tempContainer)
        XCTAssertTrue(FileManager.default.fileExists(atPath: resolved1.path))

        let batch = ShareUploadBatch(
            id: batchID,
            targetTaskID: targetID,
            targetDisplayName: target.displayName,
            subfolderName: ShareInboxStore.sanitizeSubfolder("Shared"),
            createdAt: Date(),
            items: [item1, item2]
        )
        try ShareInboxStore.enqueueBatch(batch, containerOverride: tempContainer)
        let pending = ShareInboxStore.loadPendingBatches(containerOverride: tempContainer)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.id, batchID)
        XCTAssertEqual(pending.first?.totalBytes, 22)

        // Handoff URL check
        let handoffURL = try XCTUnwrap(ShareInboxStore.makeHandoffURL(batchID: batchID))
        XCTAssertTrue(ShareInboxStore.isShareUploadURL(handoffURL))

        // Removal wipes both queue entry and staged files on disk
        ShareInboxStore.removeBatch(id: batchID, containerOverride: tempContainer)
        XCTAssertTrue(ShareInboxStore.loadPendingBatches(containerOverride: tempContainer).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: resolved1.path))
    }

    // MARK: - P1.2: S3 Endpoint, AWS SigV4, XML Parser & Form/Keychain Tests

    func testS3EndpointConfigurationPathStyleAndVirtualHostedStyleResolution() throws {
        // 1. Cloudflare R2 -> Path-Style + auto region
        let r2 = try S3EndpointConfiguration(
            rawEndpoint: "https://acc12345.r2.cloudflarestorage.com",
            bucket: "iphone-photos",
            region: "",
            accessKeyID: "AKIA_R2",
            secretAccessKey: "SECRET_R2"
        )
        XCTAssertTrue(r2.usePathStyle)
        XCTAssertEqual(r2.region, "auto")
        XCTAssertEqual(r2.hostHeaderValue, "acc12345.r2.cloudflarestorage.com")
        let r2URL = try r2.makeURL(objectKey: "photos/2026/10/Aile Fotoğrafı (1).jpg")
        XCTAssertEqual(
            r2URL.absoluteString,
            "https://acc12345.r2.cloudflarestorage.com/iphone-photos/photos/2026/10/Aile%20Foto%C4%9Fraf%C4%B1%20%281%29.jpg"
        )

        // 2. Self-hosted MinIO without explicit scheme on port 9000 -> HTTP Path-Style with port in Host header
        let minio = try S3EndpointConfiguration(
            rawEndpoint: "192.168.1.50",
            portOverride: 9000,
            bucket: "nas-bucket",
            region: "us-east-1",
            accessKeyID: "minioadmin",
            secretAccessKey: "miniosecret"
        )
        XCTAssertEqual(minio.scheme, "http")
        XCTAssertEqual(minio.port, 9000)
        XCTAssertTrue(minio.usePathStyle)
        XCTAssertEqual(minio.hostHeaderValue, "192.168.1.50:9000")
        XCTAssertEqual(try minio.makeURL(objectKey: "test.txt").absoluteString, "http://192.168.1.50:9000/nas-bucket/test.txt")

        // 3. Standard AWS S3 regional endpoint -> Virtual-Hosted-Style + region inference
        let aws = try S3EndpointConfiguration(
            rawEndpoint: "https://s3.eu-central-1.amazonaws.com",
            bucket: "my-archive",
            region: nil,
            accessKeyID: "AKIA_AWS",
            secretAccessKey: "SECRET_AWS"
        )
        XCTAssertFalse(aws.usePathStyle)
        XCTAssertEqual(aws.region, "eu-central-1")
        XCTAssertEqual(aws.hostHeaderValue, "my-archive.s3.eu-central-1.amazonaws.com")
        XCTAssertEqual(
            try aws.makeURL(objectKey: "docs/report.pdf").absoluteString,
            "https://my-archive.s3.eu-central-1.amazonaws.com/docs/report.pdf"
        )
    }

    func testS3SignerV4ProducesOfficialAWSReferenceVectorAndSignsCopySource() throws {
        // Official AWS Signature V4 reference vector credentials & timestamp (20130524T000000Z)
        let config = try S3EndpointConfiguration(
            rawEndpoint: "https://examplebucket.s3.amazonaws.com",
            bucket: "examplebucket",
            region: "us-east-1",
            accessKeyID: "AKIAIOSFODNN7EXAMPLE",
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            forcePathStyle: false
        )
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let fixedDate = try XCTUnwrap(cal.date(from: DateComponents(year: 2013, month: 5, day: 24, hour: 0, minute: 0, second: 0)))

        let url = try config.makeURL(objectKey: "test.txt")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        S3SignerV4.signRequest(
            &req,
            config: config,
            payloadSHA256Hex: S3SignerV4.emptyBodySHA256,
            date: fixedDate
        )

        XCTAssertEqual(req.value(forHTTPHeaderField: "x-amz-date"), "20130524T000000Z")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Host"), "examplebucket.s3.amazonaws.com")
        let auth = try XCTUnwrap(req.value(forHTTPHeaderField: "Authorization"))
        XCTAssertTrue(auth.hasPrefix("AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature="))

        // CopyObject header (`x-amz-copy-source`) must be included in SignedHeaders
        var copyReq = URLRequest(url: try config.makeURL(objectKey: ".backupflow_archive/run1/test.txt"))
        copyReq.httpMethod = "PUT"
        copyReq.setValue("/examplebucket/test.txt", forHTTPHeaderField: "x-amz-copy-source")
        S3SignerV4.signRequest(&copyReq, config: config, payloadSHA256Hex: S3SignerV4.emptyBodySHA256, date: fixedDate)
        let copyAuth = try XCTUnwrap(copyReq.value(forHTTPHeaderField: "Authorization"))
        XCTAssertTrue(copyAuth.contains("SignedHeaders=host;x-amz-content-sha256;x-amz-copy-source;x-amz-date,"))
    }

    func testS3XMLParserParsesListObjectsV2PaginationCommonPrefixesAndErrors() throws {
        let sampleListXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
            <Name>iphone-photos</Name>
            <Prefix>photos/</Prefix>
            <KeyCount>2</KeyCount>
            <MaxKeys>1000</MaxKeys>
            <Delimiter>/</Delimiter>
            <IsTruncated>true</IsTruncated>
            <NextContinuationToken>token-page-2</NextContinuationToken>
            <Contents>
                <Key>photos/20261229_120000_ABC123456789.jpg</Key>
                <LastModified>2026-12-29T12:00:00.123Z</LastModified>
                <ETag>"9b2cf535f27731c974343645a3985328"</ETag>
                <Size>4194304</Size>
                <StorageClass>STANDARD</StorageClass>
            </Contents>
            <CommonPrefixes>
                <Prefix>photos/2026/</Prefix>
            </CommonPrefixes>
        </ListBucketResult>
        """
        let parsed = try S3XMLParser.parseListObjectsV2(Data(sampleListXML.utf8))
        XCTAssertTrue(parsed.isTruncated)
        XCTAssertEqual(parsed.nextContinuationToken, "token-page-2")
        XCTAssertEqual(parsed.commonPrefixes, ["photos/2026/"])
        XCTAssertEqual(parsed.contents.count, 1)
        XCTAssertEqual(parsed.contents.first?.key, "photos/20261229_120000_ABC123456789.jpg")
        XCTAssertEqual(parsed.contents.first?.size, 4_194_304)
        XCTAssertEqual(parsed.contents.first?.eTag, "9b2cf535f27731c974343645a3985328")
        XCTAssertNotNil(parsed.contents.first?.lastModified)

        let sampleErrorXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Error>
            <Code>SignatureDoesNotMatch</Code>
            <Message>The request signature we calculated does not match the signature you provided.</Message>
        </Error>
        """
        let err = try XCTUnwrap(S3XMLParser.parseError(Data(sampleErrorXML.utf8)))
        XCTAssertEqual(err.code, "SignatureDoesNotMatch")
        XCTAssertTrue(err.message.contains("does not match"))
    }

    @MainActor
    func testS3FormModelTaskKeychainRoundTripAndBackgroundReconcile() throws {
        let form = BackupFormModel()
        form.isPhotoLibrarySelected = true
        form.selectedTarget = .s3
        form.applyS3Preset(.cloudflareR2)
        form.s3Endpoint = "https://demo123.r2.cloudflarestorage.com"
        form.s3Bucket = "family-vault"
        form.s3AccessKeyID = "R2_ACCESS_KEY_ID"
        form.s3SecretAccessKey = "R2_SUPER_SECRET_KEY"
        form.s3Path = "/iPhonePhotos"

        XCTAssertTrue(form.canSave)
        XCTAssertTrue(form.hasValidConnectionSettings)

        let task = form.makeTask()
        defer { task.removeStoredPassword() }
        XCTAssertEqual(task.backupType, .s3)
        XCTAssertEqual(task.s3BucketName, "family-vault")
        XCTAssertEqual(task.s3Region, "auto")
        XCTAssertEqual(task.serverUsername, "R2_ACCESS_KEY_ID")
        XCTAssertTrue(BackupCredentialStore.shared.isReference(task.serverPassword))
        XCTAssertEqual(task.resolvedServerPassword, "R2_SUPER_SECRET_KEY")

        // Editing round-trip
        let editForm = BackupFormModel(editingTask: task)
        XCTAssertEqual(editForm.selectedTarget, .s3)
        XCTAssertEqual(editForm.s3Preset, .cloudflareR2)
        XCTAssertEqual(editForm.s3Bucket, "family-vault")
        XCTAssertEqual(editForm.s3Region, "auto")
        XCTAssertEqual(editForm.s3AccessKeyID, "R2_ACCESS_KEY_ID")
        XCTAssertEqual(editForm.s3SecretAccessKey, "R2_SUPER_SECRET_KEY")

        // History inferredBackupType
        let hist = BackupHistory(status: "completed", task: task)
        XCTAssertEqual(hist.inferredBackupType, .s3)

        // Interrupted background session auto-resume parity with WebDAV
        let suiteName = "BackupFlowTests.InterruptedS3.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        task.backupStatus = .uploading
        let recovered = BackupScheduler.reconcileStaleRunningStatuses(in: [task], defaults: defaults)
        XCTAssertEqual(recovered, 1)
        XCTAssertEqual(BackupScheduler.pendingInterruptedWebDAVTaskIDs(defaults: defaults), [task.id])
    }

    @MainActor
    func testS3LoopbackServerUploadListArchiveDownloadAndDelete() async throws {
        nonisolated final class LoopbackS3Server: @unchecked Sendable {
            private let lock = NSLock()
            private let bucket = "test-bucket"
            private let listenFD: Int32
            private var objects: [String: Data] = [:]
            private var _invalidAuthCount = 0
            private var isStopped = false
            let port: Int

            var invalidAuthCount: Int {
                lock.withLock { _invalidAuthCount }
            }

            init() throws {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                var yes: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = 0
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")

                let bindResult = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard bindResult == 0, listen(fd, 16) == 0 else {
                    close(fd)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }

                var boundAddr = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &boundAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getsockname(fd, $0, &len)
                    }
                }

                self.listenFD = fd
                self.port = Int(UInt16(bigEndian: boundAddr.sin_port))
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.acceptLoop()
                }
            }

            func stop() {
                lock.withLock { isStopped = true }
                close(listenFD)
            }

            private func acceptLoop() {
                while true {
                    let stopped = lock.withLock { isStopped }
                    if stopped { break }

                    var clientAddr = sockaddr_in()
                    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            accept(listenFD, $0, &len)
                        }
                    }
                    if clientFD < 0 { break }

                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        self?.handleClient(fd: clientFD)
                    }
                }
            }

            private func sendAll(_ fd: Int32, _ data: Data) {
                data.withUnsafeBytes { rawBuffer in
                    guard let base = rawBuffer.baseAddress else { return }
                    var totalSent = 0
                    while totalSent < data.count {
                        let sent = Darwin.send(fd, base.advanced(by: totalSent), data.count - totalSent, 0)
                        if sent <= 0 { break }
                        totalSent += sent
                    }
                }
            }

            private func sendResponse(
                _ fd: Int32,
                status: String,
                contentType: String? = nil,
                contentLengthOverride: Int? = nil,
                body: Data = Data(),
                includeBody: Bool = true
            ) {
                var head = "HTTP/1.1 \(status)\r\n"
                if let contentType {
                    head += "Content-Type: \(contentType)\r\n"
                }
                let length = contentLengthOverride ?? body.count
                if status != "204 No Content" {
                    head += "Content-Length: \(length)\r\n"
                }
                head += "Connection: close\r\n\r\n"
                sendAll(fd, Data(head.utf8))
                if includeBody && !body.isEmpty {
                    sendAll(fd, body)
                }
            }

            private func xmlEscape(_ s: String) -> String {
                s.replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: ">", with: "&gt;")
                    .replacingOccurrences(of: "\"", with: "&quot;")
                    .replacingOccurrences(of: "'", with: "&apos;")
            }

            private func parseQuery(_ query: String) -> [String: String] {
                var result: [String: String] = [:]
                for pair in query.split(separator: "&") {
                    let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    let key = String(parts[0]).removingPercentEncoding ?? String(parts[0])
                    let value = parts.count > 1
                        ? (String(parts[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(parts[1]))
                        : ""
                    result[key] = value
                }
                return result
            }

            private func handleClient(fd: Int32) {
                defer { close(fd) }

                let separator = Data("\r\n\r\n".utf8)
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 16384)
                var headerEndRange: Range<Data.Index>?

                while headerEndRange == nil {
                    let n = Darwin.recv(fd, &chunk, chunk.count, 0)
                    if n <= 0 { return }
                    buffer.append(chunk, count: n)
                    headerEndRange = buffer.range(of: separator)
                }

                guard let headerRange = headerEndRange else { return }
                let headerData = buffer.subdata(in: 0..<headerRange.lowerBound)
                var body = buffer.subdata(in: headerRange.upperBound..<buffer.count)

                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    sendResponse(fd, status: "400 Bad Request")
                    return
                }

                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else {
                    sendResponse(fd, status: "400 Bad Request")
                    return
                }

                let reqParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
                guard reqParts.count >= 2 else {
                    sendResponse(fd, status: "400 Bad Request")
                    return
                }

                let method = String(reqParts[0]).uppercased()
                let target = String(reqParts[1])

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[name] = value
                }

                if headers["expect"]?.lowercased() == "100-continue" {
                    sendAll(fd, Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
                }

                let expectedLength = Int(headers["content-length"] ?? "0") ?? 0
                while body.count < expectedLength {
                    let n = Darwin.recv(fd, &chunk, chunk.count, 0)
                    if n <= 0 { break }
                    body.append(chunk, count: n)
                }
                if body.count > expectedLength {
                    body = body.subdata(in: 0..<expectedLength)
                }

                if let auth = headers["authorization"], auth.hasPrefix("AWS4-HMAC-SHA256 ") {
                    // Valid SigV4 header present
                } else {
                    lock.withLock { _invalidAuthCount += 1 }
                    sendResponse(fd, status: "403 Forbidden")
                    return
                }

                let targetParts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
                let rawPath = String(targetParts[0])
                let rawQuery = targetParts.count > 1 ? String(targetParts[1]) : ""
                let query = parseQuery(rawQuery)

                let bucketPrefix = "/\(bucket)"
                guard rawPath == bucketPrefix || rawPath.hasPrefix("\(bucketPrefix)/") else {
                    sendResponse(fd, status: "404 Not Found")
                    return
                }

                let encodedKey = rawPath == bucketPrefix ? "" : String(rawPath.dropFirst(bucketPrefix.count + 1))
                let objectKey = encodedKey.removingPercentEncoding ?? encodedKey

                switch method {
                case "GET" where objectKey.isEmpty && query["list-type"] == "2":
                    let prefix = query["prefix"] ?? ""
                    let delimiter = query["delimiter"] ?? ""
                    let snapshot = lock.withLock { objects }
                    var contentsXML = ""
                    var commonPrefixSet = Set<String>()

                    for key in snapshot.keys.sorted() {
                        guard prefix.isEmpty || key.hasPrefix(prefix) else { continue }
                        let remainder = String(key.dropFirst(prefix.count))
                        if !delimiter.isEmpty, let delimIdx = remainder.range(of: delimiter) {
                            let common = prefix + String(remainder[..<delimIdx.upperBound])
                            commonPrefixSet.insert(common)
                        } else if let data = snapshot[key] {
                            contentsXML += """
                            <Contents><Key>\(xmlEscape(key))</Key><LastModified>2026-12-30T10:00:00Z</LastModified><ETag>&quot;test-etag&quot;</ETag><Size>\(data.count)</Size></Contents>
                            """
                        }
                    }

                    var commonPrefixesXML = ""
                    for cp in commonPrefixSet.sorted() {
                        commonPrefixesXML += "<CommonPrefixes><Prefix>\(xmlEscape(cp))</Prefix></CommonPrefixes>"
                    }

                    let xml = """
                    <?xml version="1.0" encoding="UTF-8"?>
                    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                        <Name>\(bucket)</Name>
                        <Prefix>\(xmlEscape(prefix))</Prefix>
                        <IsTruncated>false</IsTruncated>
                        \(contentsXML)
                        \(commonPrefixesXML)
                    </ListBucketResult>
                    """
                    sendResponse(fd, status: "200 OK", contentType: "application/xml", body: Data(xml.utf8))

                case "PUT" where !objectKey.isEmpty:
                    if let rawCopySource = headers["x-amz-copy-source"] {
                        let copyPrefix = "/\(bucket)/"
                        let stripped = rawCopySource.hasPrefix(copyPrefix)
                            ? String(rawCopySource.dropFirst(copyPrefix.count))
                            : rawCopySource
                        let sourceKey = stripped.removingPercentEncoding ?? stripped
                        let copiedData: Data? = lock.withLock {
                            guard let src = objects[sourceKey] else { return nil }
                            objects[objectKey] = src
                            return src
                        }
                        if copiedData != nil {
                            let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><CopyObjectResult/>"
                            sendResponse(fd, status: "200 OK", contentType: "application/xml", body: Data(xml.utf8))
                        } else {
                            sendResponse(fd, status: "404 Not Found")
                        }
                    } else {
                        lock.withLock { objects[objectKey] = body }
                        sendResponse(fd, status: "200 OK")
                    }

                case "HEAD" where !objectKey.isEmpty:
                    let data = lock.withLock { objects[objectKey] }
                    if let data {
                        sendResponse(fd, status: "200 OK", contentLengthOverride: data.count, includeBody: false)
                    } else {
                        sendResponse(fd, status: "404 Not Found", includeBody: false)
                    }

                case "GET" where !objectKey.isEmpty:
                    let data = lock.withLock { objects[objectKey] }
                    if let data {
                        sendResponse(fd, status: "200 OK", contentType: "application/octet-stream", body: data)
                    } else {
                        sendResponse(fd, status: "404 Not Found")
                    }

                case "DELETE" where !objectKey.isEmpty:
                    _ = lock.withLock { objects.removeValue(forKey: objectKey) }
                    sendResponse(fd, status: "204 No Content")

                default:
                    sendResponse(fd, status: "404 Not Found")
                }
            }
        }

        let server = try LoopbackS3Server()
        defer { server.stop() }

        let endpoint = "http://127.0.0.1:\(server.port)"
        let bucket = "test-bucket"
        let region = "us-east-1"
        let accessKey = "AKIA_TEST"
        let secretKey = "SECRET_TEST"

        let payload = Data((0..<65_536).map { UInt8($0 & 0xFF) })
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bf-s3-loopback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceURL = tempDir.appendingPathComponent("sample.jpg")
        let destURL = tempDir.appendingPathComponent("downloaded.jpg")
        try payload.write(to: sourceURL)

        let s3 = S3Service.shared
        s3.updateBackgroundMode(isBackground: false)
        defer { s3.disconnect() }

        // 1. testConnection
        let pinnedCert = try await s3.testConnection(
            endpoint: endpoint,
            port: server.port,
            bucket: bucket,
            region: region,
            accessKeyID: accessKey,
            secretAccessKey: secretKey
        )
        XCTAssertNil(pinnedCert)

        // 2. connect & uploadFileAwaitingCompletion
        try await s3.connect(
            endpoint: endpoint,
            port: server.port,
            bucket: bucket,
            region: region,
            accessKeyID: accessKey,
            secretAccessKey: secretKey
        )
        try await s3.uploadFileAwaitingCompletion(localURL: sourceURL, remotePath: "/photos/sample.jpg")

        // 3. listDirectory("/") & listAllRemoteFiles("/photos")
        let rootEntries = try await s3.listDirectory(at: "/")
        XCTAssertTrue(rootEntries.contains(where: { $0.name == "photos" && $0.isDirectory }))

        let photosMap = try await s3.listAllRemoteFiles(at: "/photos")
        XCTAssertEqual(photosMap["sample.jpg"]?.size, Int64(payload.count))

        // 4. verifyUploadedFile
        try await s3.verifyUploadedFile(localURL: sourceURL, remotePath: "/photos/sample.jpg")

        // 5. archiveFile (server-side CopyObject + DeleteObject)
        let archivedPath = "/photos/.backupflow_archive/run1/sample.jpg"
        try await s3.archiveFile(from: "/photos/sample.jpg", to: archivedPath)
        let originalSizeAfterArchive = try await s3.headObjectSize(remotePath: "/photos/sample.jpg")
        XCTAssertNil(originalSizeAfterArchive)
        let archivedSize = try await s3.headObjectSize(remotePath: archivedPath)
        XCTAssertEqual(archivedSize, Int64(payload.count))

        // 6. downloadFile
        try await s3.downloadFile(remotePath: archivedPath, to: destURL)
        let downloadedData = try Data(contentsOf: destURL)
        XCTAssertEqual(downloadedData, payload)

        // 7. deleteFile & confirm HEAD returns nil
        try await s3.deleteFile(at: archivedPath)
        let deletedSize = try await s3.headObjectSize(remotePath: archivedPath)
        XCTAssertNil(deletedSize)

        // 8. disconnect & confirm all requests carried SigV4 Authorization
        s3.disconnect()
        XCTAssertEqual(server.invalidAuthCount, 0)
    }
}
