import Foundation
import Observation
import Photos

/// Editable fields of the backup setup form, kept apart from the view's alert and sheet state.
@MainActor
@Observable
final class BackupFormModel {
    // Varsayılan ayarlar
    static let defaultFTPHost = ""
    static let defaultWebDAVPath = "/"
    static let legacyDefaultWebDAVPath = "/remote.php/dav/files/"

    // Kaynak
    var customName = ""
    var selectedURL: URL?
    var isPhotoLibrarySelected = false
    var selectedMediaType: MediaType = .photosOnly
    var includeICloudAssets = true
    var photoFolderStructure: PhotoFolderStructure = .flat
    var preserveOriginalPhotoFormat = false
    var selectedPhotoAlbumIDs: [String] = []
    var selectedPhotoAlbumNamesSnapshot = ""

    // Hedef seçimi
    var selectedTarget: BackupTarget = .ftp

    // FTP ayarları
    var ftpHost = defaultFTPHost
    var ftpPort = "21"
    var ftpUsername = ""
    var ftpPassword = ""
    var isAnonymous = false
    var destinationPath = "/"

    // SFTP ayarları
    var sftpHost = ""
    var sftpPort = "22"
    var sftpUsername = ""
    var sftpPassword = ""
    var sftpPath = ""
    var sftpAuthMethod: SFTPAuthMethod = .password
    var sftpPrivateKey = ""
    var sftpKeyPassphrase = ""
    var sftpKeyName = ""

    // WebDAV ayarları
    var webdavURL = ""
    var webdavPort = "443"
    var webdavUsername = ""
    var webdavPassword = ""
    var webdavPath = defaultWebDAVPath

    // S3 uyumlu depolama ayarları
    var s3Preset: S3ProviderPreset = .cloudflareR2
    var s3Endpoint = ""
    var s3Port = "443"
    var s3Bucket = ""
    var s3Region = "auto"
    var s3AccessKeyID = ""
    var s3SecretAccessKey = ""
    var s3Path = "/"

    // Zamanlama
    var frequencyType: FrequencyType = .manual
    var selectedTime = ScheduleTime(hour: 0, minute: 0)
    var selectedDay = 1 // 1: Sunday, 2: Monday, ..., 7: Saturday
    var selectedMonthDay = 1
    var intervalHours = 6

    // Davranış
    var allowCellularForLocalServer = false // Network policy
    // Never delete remote files unless the user opts into mirroring.
    var deletionPolicy: BackupDeletionPolicy = .appendOnly
    var checksumMode: BackupChecksumMode = .off
    var requiresWiFi = false
    var requiresExternalPower = false
    var useAllowedWindow = false
    var allowedStartTime = ScheduleTime(hour: 23, minute: 0)
    var allowedEndTime = ScheduleTime(hour: 6, minute: 0)

    /// Starts with defaults, or with the values of `task` when editing.
    init(editingTask task: BackupTask? = nil) {
        guard let task else { return }

        customName = task.displayName
        selectedURL = task.sourcePath == "PHOTOS_LIBRARY" ? nil : URL(fileURLWithPath: task.sourcePath ?? "")
        isPhotoLibrarySelected = task.sourcePath == "PHOTOS_LIBRARY"
        selectedMediaType = task.mediaType
        includeICloudAssets = task.includeICloudAssets
        photoFolderStructure = task.photoFolderStructure
        preserveOriginalPhotoFormat = task.preserveOriginalPhotoFormat
        selectedPhotoAlbumIDs = task.selectedPhotoAlbumIDs
        selectedPhotoAlbumNamesSnapshot = task.selectedPhotoAlbumNamesSnapshot ?? ""
        switch task.backupType {
        case .ftp: selectedTarget = .ftp
        case .sftp: selectedTarget = .sftp
        case .webdav: selectedTarget = .webdav
        case .s3: selectedTarget = .s3
        }

        // Only the task's own protocol is filled in; the other tabs keep their defaults.
        switch task.backupType {
        case .ftp:
            ftpHost = task.serverHost
            ftpPort = "\(task.serverPort)"
            ftpUsername = task.serverUsername
            isAnonymous = task.isAnonymous
            destinationPath = task.destinationPath
        case .sftp:
            sftpHost = task.serverHost
            sftpPort = "\(task.serverPort)"
            sftpUsername = task.serverUsername
            sftpPath = task.destinationPath
            sftpAuthMethod = task.sftpAuthMethod
            sftpKeyName = task.sftpKeyName ?? ""
            sftpPrivateKey = BackupCredentialStore.shared.privateKey(for: task.id) ?? ""
            sftpKeyPassphrase = BackupCredentialStore.shared.passphrase(for: task.id) ?? ""
        case .webdav:
            webdavURL = task.serverHost
            webdavPort = "\(task.serverPort)"
            webdavUsername = task.serverUsername
            webdavPath = task.destinationPath
        case .s3:
            s3Endpoint = task.serverHost
            s3Port = "\(task.serverPort)"
            s3Bucket = task.s3BucketName ?? ""
            s3Region = task.s3Region ?? "auto"
            s3AccessKeyID = task.serverUsername
            s3SecretAccessKey = BackupCredentialStore.shared.password(for: task.id) ?? ""
            s3Path = task.destinationPath.isEmpty ? "/" : task.destinationPath
            s3Preset = Self.inferS3Preset(from: task.serverHost)
        }

        allowCellularForLocalServer = task.allowCellularForLocalServer
        deletionPolicy = task.deletionPolicy
        checksumMode = task.checksumMode
        requiresWiFi = task.requiresWiFi
        requiresExternalPower = task.requiresExternalPower
        useAllowedWindow = task.allowedStartTime != nil && task.allowedEndTime != nil
        allowedStartTime = task.allowedStartTime ?? ScheduleTime(hour: 23, minute: 0)
        allowedEndTime = task.allowedEndTime ?? ScheduleTime(hour: 6, minute: 0)

        switch task.frequency {
        case .manual:
            frequencyType = .manual
        case .daily(let time):
            frequencyType = .daily
            selectedTime = time
        case .weekly(let day, let time):
            frequencyType = .weekly
            selectedDay = day
            selectedTime = time
        case .monthly(let day, let time):
            frequencyType = .monthly
            selectedMonthDay = day
            selectedTime = time
        case .intervalHours(let hours):
            frequencyType = .intervalHours
            intervalHours = hours
        }
    }

    /// Clears the form for a new entry. The chosen target and the cellular
    /// setting are kept, as the form's Clear button always has.
    func reset() {
        customName = ""
        selectedURL = nil
        isPhotoLibrarySelected = false
        selectedMediaType = .photosOnly
        includeICloudAssets = true
        photoFolderStructure = .flat
        preserveOriginalPhotoFormat = false
        selectedPhotoAlbumIDs = []
        selectedPhotoAlbumNamesSnapshot = ""
        ftpHost = Self.defaultFTPHost
        ftpPort = "21"
        ftpUsername = ""
        ftpPassword = ""
        isAnonymous = false
        destinationPath = "/"
        sftpHost = ""
        sftpPort = "22"
        sftpUsername = ""
        sftpPassword = ""
        sftpAuthMethod = .password
        sftpPrivateKey = ""
        sftpKeyPassphrase = ""
        sftpKeyName = ""
        sftpPath = ""
        webdavURL = ""
        webdavPort = "443"
        webdavUsername = ""
        webdavPassword = ""
        webdavPath = Self.defaultWebDAVPath
        s3Preset = .cloudflareR2
        s3Endpoint = ""
        s3Port = "443"
        s3Bucket = ""
        s3Region = "auto"
        s3AccessKeyID = ""
        s3SecretAccessKey = ""
        s3Path = "/"
        frequencyType = .manual
        selectedTime = ScheduleTime(hour: 0, minute: 0)
        selectedDay = 1
        selectedMonthDay = 1
        intervalHours = 6
        deletionPolicy = .appendOnly
        checksumMode = .off
        requiresWiFi = false
        requiresExternalPower = false
        useAllowedWindow = false
        allowedStartTime = ScheduleTime(hour: 23, minute: 0)
        allowedEndTime = ScheduleTime(hour: 6, minute: 0)
    }

    /// Clears the connection fields after a successful save; the rest of the form is kept.
    func clearConnectionFieldsAfterSave() {
        selectedURL = nil
        ftpHost = Self.defaultFTPHost
        ftpPort = "21"
        ftpUsername = ""
        ftpPassword = ""
        isAnonymous = false
        sftpHost = ""
        sftpPort = "22"
        sftpUsername = ""
        sftpPassword = ""
        sftpAuthMethod = .password
        sftpPrivateKey = ""
        sftpKeyPassphrase = ""
        sftpKeyName = ""
        sftpPath = ""
        s3Endpoint = ""
        s3Port = "443"
        s3Bucket = ""
        s3Region = "auto"
        s3AccessKeyID = ""
        s3SecretAccessKey = ""
        s3Path = "/"
    }

    func applyS3Preset(_ preset: S3ProviderPreset) {
        s3Preset = preset
        s3Region = preset.defaultRegion
        s3Port = preset.defaultPortString
    }

    static func inferS3Preset(from endpoint: String) -> S3ProviderPreset {
        let lower = endpoint.lowercased()
        if lower.contains("r2.cloudflarestorage.com") { return .cloudflareR2 }
        if lower.contains("backblazeb2.com") { return .backblazeB2 }
        if lower.contains("amazonaws.com") { return .awsS3 }
        if lower.contains("wasabisys.com") { return .wasabi }
        if lower.contains(":9000") || lower.contains("minio") { return .minio }
        return .custom
    }
}

// MARK: - Selected Server

extension BackupFormModel {
    /// Connection values of the currently selected target.
    struct ServerSettings {
        let backupType: BackupType
        let host: String
        let port: Int
        let username: String
        let password: String
        let destinationPath: String
    }

    var server: ServerSettings {
        switch selectedTarget {
        case .ftp:
            return ServerSettings(
                backupType: .ftp,
                host: ftpHost,
                port: Int(ftpPort) ?? 21,
                username: isAnonymous ? "" : ftpUsername,
                password: isAnonymous ? "" : ftpPassword,
                destinationPath: destinationPath
            )
        case .sftp:
            return ServerSettings(
                backupType: .sftp,
                host: sftpHost,
                port: Int(sftpPort) ?? 22,
                username: sftpUsername,
                password: sftpPassword,
                destinationPath: sftpPath
            )
        case .webdav:
            let parsed = Self.parseWebDAVURL(webdavURL, portOverride: webdavPort, fallbackPath: webdavPath)
            return ServerSettings(
                backupType: .webdav,
                host: parsed.host,
                port: parsed.port,
                username: webdavUsername,
                password: webdavPassword,
                destinationPath: webdavPath
            )
        case .s3:
            return ServerSettings(
                backupType: .s3,
                host: s3Endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                port: Int(s3Port) ?? 443,
                username: s3AccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines),
                password: s3SecretAccessKey,
                destinationPath: s3Path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "/" : s3Path
            )
        }
    }

    /// Whether the selected server is on the local network (private IP ranges or localhost).
    var isLocalServer: Bool {
        let host = server.host

        // Extract hostname from URL if it's a full URL
        let hostname: String
        if host.hasPrefix("http://") || host.hasPrefix("https://") {
            hostname = URL(string: host)?.host ?? host
        } else {
            hostname = host
        }

        // Local IP ranges: 192.168.x.x, 10.x.x.x, 172.16-31.x.x, localhost
        let localPatterns = [
            "^192\\.168\\.",
            "^10\\.",
            "^172\\.(1[6-9]|2[0-9]|3[0-1])\\.",
            "^127\\.",
            "localhost"
        ]

        return localPatterns.contains { pattern in
            hostname.range(of: pattern, options: .regularExpression) != nil
        }
    }

    /// Minimum input before saving is offered. Credentials are validated when saving
    /// because stored passwords stay in the Keychain and are blank when editing.
    var canSave: Bool {
        let hasSource = isPhotoLibrarySelected || selectedURL != nil
        if selectedTarget == .s3 {
            return hasSource
                && !server.host.trimmingCharacters(in: .whitespaces).isEmpty
                && !s3Bucket.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return hasSource && !server.host.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Whether enough is filled in to try connecting to the server.
    var hasValidConnectionSettings: Bool {
        switch selectedTarget {
        case .ftp:
            return !ftpHost.isEmpty && (isAnonymous || (!ftpUsername.isEmpty && !ftpPassword.isEmpty))
        case .sftp:
            let hasSecret = sftpAuthMethod == .privateKey ? !sftpPrivateKey.isEmpty : !sftpPassword.isEmpty
            return !sftpHost.isEmpty && !sftpUsername.isEmpty && hasSecret
        case .webdav:
            return !webdavURL.isEmpty && !webdavUsername.isEmpty
        case .s3:
            return !s3Endpoint.trimmingCharacters(in: .whitespaces).isEmpty
                && !s3Bucket.trimmingCharacters(in: .whitespaces).isEmpty
                && !s3AccessKeyID.trimmingCharacters(in: .whitespaces).isEmpty
                && !s3SecretAccessKey.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    /// Message shown when the connection settings are incomplete.
    var incompleteSettingsMessage: String {
        switch selectedTarget {
        case .webdav:
            return "backup.webdav_credentials_required".localized
        case .s3:
            return "backup.s3_credentials_required".localized
        case .ftp, .sftp:
            return "backup.fill_required_fields".localized
        }
    }

    func applyDiscoveredEndpoint(_ endpoint: DiscoveredEndpoint) {
        selectedTarget = endpoint.target
        switch endpoint.target {
        case .ftp:
            ftpHost = endpoint.host
            ftpPort = "\(endpoint.port)"
        case .sftp:
            sftpHost = endpoint.host
            sftpPort = "\(endpoint.port)"
        case .webdav:
            let scheme = endpoint.usesHTTPS ? "https" : "http"
            let normalizedPath = DiscoveredEndpoint.normalizeWebDAVPath(endpoint.webdavPath)
            let pathPart = normalizedPath == "/" ? "" : normalizedPath
            webdavURL = "\(scheme)://\(endpoint.host)\(pathPart)"
            webdavPort = "\(endpoint.port)"
        case .s3:
            let scheme = endpoint.usesHTTPS ? "https" : "http"
            s3Endpoint = "\(scheme)://\(endpoint.host):\(endpoint.port)"
            s3Port = "\(endpoint.port)"
        }
    }

    func applySavedProfile(_ profile: SavedServerProfile) {
        selectedTarget = profile.target
        switch profile.target {
        case .ftp:
            ftpHost = profile.host
            ftpPort = "\(profile.port)"
            ftpUsername = profile.username
            ftpPassword = BackupCredentialStore.shared.password(for: profile.taskID) ?? ""
            isAnonymous = profile.username.isEmpty
            destinationPath = profile.destinationPath
        case .sftp:
            sftpHost = profile.host
            sftpPort = "\(profile.port)"
            sftpUsername = profile.username
            sftpAuthMethod = profile.sftpAuthMethod
            sftpKeyName = profile.sftpKeyName
            sftpPassword = BackupCredentialStore.shared.password(for: profile.taskID) ?? ""
            sftpPrivateKey = BackupCredentialStore.shared.privateKey(for: profile.taskID) ?? ""
            sftpKeyPassphrase = BackupCredentialStore.shared.passphrase(for: profile.taskID) ?? ""
            sftpPath = profile.destinationPath
        case .webdav:
            webdavURL = profile.host
            webdavPort = "\(profile.port)"
            webdavUsername = profile.username
            webdavPassword = BackupCredentialStore.shared.password(for: profile.taskID) ?? ""
            webdavPath = profile.destinationPath
        case .s3:
            s3Endpoint = profile.host
            s3Port = "\(profile.port)"
            s3Bucket = profile.s3BucketName
            s3Region = profile.s3Region.isEmpty ? "auto" : profile.s3Region
            s3AccessKeyID = profile.username
            s3SecretAccessKey = BackupCredentialStore.shared.password(for: profile.taskID) ?? ""
            s3Path = profile.destinationPath
            s3Preset = Self.inferS3Preset(from: profile.host)
        }
    }

    /// Server values for browsing remote folders; WebDAV addresses are normalized first.
    var remoteFolderConfig: (
        host: String,
        port: Int,
        username: String?,
        password: String?,
        privateKey: String?,
        passphrase: String?,
        s3Bucket: String?,
        s3Region: String?
    ) {
        switch selectedTarget {
        case .ftp:
            return (ftpHost, Int(ftpPort) ?? 21, isAnonymous ? nil : ftpUsername, isAnonymous ? nil : ftpPassword, nil, nil, nil, nil)
        case .sftp:
            let key = sftpAuthMethod == .privateKey ? sftpPrivateKey : nil
            let pass = (sftpAuthMethod == .privateKey && !sftpKeyPassphrase.isEmpty) ? sftpKeyPassphrase : nil
            return (sftpHost, Int(sftpPort) ?? 22, sftpUsername, sftpAuthMethod == .password ? sftpPassword : nil, key, pass, nil, nil)
        case .webdav:
            let parsed = Self.parseWebDAVURL(webdavURL, portOverride: webdavPort, fallbackPath: webdavPath)
            return (parsed.host, parsed.port, webdavUsername, webdavPassword, nil, nil, nil, nil)
        case .s3:
            return (
                s3Endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                Int(s3Port) ?? 443,
                s3AccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines),
                s3SecretAccessKey,
                nil,
                nil,
                s3Bucket.trimmingCharacters(in: .whitespacesAndNewlines),
                s3Region.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    /// Turns a user-entered WebDAV address into a `scheme://host/path` string and a port.
    /// Without a scheme, ports 80/5005 mean http and anything else https.
    static func parseWebDAVURL(_ urlString: String, portOverride: String, fallbackPath: String = "") -> (host: String, port: Int) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let overridePort = Int(portOverride)
        guard !trimmed.isEmpty else { return ("", overridePort ?? 443) }

        let cleanedFallback: String = {
            let f = fallbackPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if f.isEmpty || f == "/" || f == Self.legacyDefaultWebDAVPath { return "" }
            return f.hasPrefix("/") ? f : "/\(f)"
        }()

        let lowerTrimmed = trimmed.lowercased()
        let hasScheme = lowerTrimmed.hasPrefix("http://") || lowerTrimmed.hasPrefix("https://")
        let schemeFromPort: String = {
            if let p = overridePort, p == 5005 || p == 80 { return "http" }
            if let p = overridePort, p == 5006 || p == 443 { return "https" }
            return "https"
        }()

        let withScheme = hasScheme ? trimmed : "\(schemeFromPort)://\(trimmed)"

        if let components = URLComponents(string: withScheme) {
            let scheme = components.scheme?.lowercased() ?? schemeFromPort
            let host = components.host ?? trimmed
            let port: Int = components.port ?? overridePort ?? (scheme == "http" ? 80 : 443)
            let path = components.path
            let normalizedPath = (path.isEmpty || path == "/") ? cleanedFallback : path
            let hostForConnect = "\(scheme)://\(host)\(normalizedPath)"
            return (hostForConnect, port)
        }

        // Fallback: strip path then parse host:port
        var host = trimmed
        var path = ""
        if let slashIndex = host.firstIndex(of: "/") {
            path = String(host[slashIndex...])
            host = String(host[..<slashIndex])
        }
        var port = overridePort ?? 443
        if let portRange = host.range(of: ":") {
            let portString = String(host[portRange.upperBound...])
            if let customPort = Int(portString) {
                port = customPort
                host = String(host[..<portRange.lowerBound])
            }
        }
        let scheme = (port == 5005 || port == 80) ? "http" : "https"
        let normalizedPath = (path.isEmpty || path == "/") ? cleanedFallback : path
        let hostForConnect = "\(scheme)://\(host)\(normalizedPath)"
        return (hostForConnect, port)
    }
}

// MARK: - Connection Test

extension BackupFormModel {
    struct ConnectionTestResult {
        let status: ConnectionStatus
        /// Set when an SFTP server presented a host key that was not known before.
        let newSFTPHostKeyFingerprint: String?
        /// Set when a self-signed WebDAV server certificate was trusted for the first time via TOFU.
        var newWebDAVCertificateFingerprint: String? = nil
    }

    /// Connects to the selected server once with the entered credentials.
    func testConnection() async -> ConnectionTestResult {
        do {
            switch selectedTarget {
            case .ftp:
                try await FTPService.shared.connect(
                    host: ftpHost,
                    port: Int(ftpPort) ?? 21,
                    username: isAnonymous ? nil : ftpUsername,
                    password: isAnonymous ? nil : ftpPassword
                )
                return ConnectionTestResult(status: .success("backup.connection_success_ftp".localized), newSFTPHostKeyFingerprint: nil)

            case .sftp:
                let result = try await SFTPService.shared.testConnection(
                    host: sftpHost,
                    port: Int(sftpPort) ?? 22,
                    username: sftpUsername,
                    password: sftpPassword,
                    privateKey: sftpAuthMethod == .privateKey ? sftpPrivateKey : nil,
                    passphrase: sftpAuthMethod == .privateKey ? sftpKeyPassphrase : nil
                )
                return ConnectionTestResult(
                    status: .success("backup.connection_success_sftp".localized),
                    newSFTPHostKeyFingerprint: result.isNewHostKey ? result.fingerprint : nil
                )

            case .webdav:
                let (host, port) = Self.parseWebDAVURL(webdavURL, portOverride: webdavPort, fallbackPath: webdavPath)
                let webDAVService = WebDAVService.shared
                let isConnected = await webDAVService.testConnection(
                    host: host,
                    port: port,
                    username: webdavUsername,
                    password: webdavPassword
                )
                guard isConnected else {
                    let errorMessage = webDAVService.lastError?.localizedDescription ?? "backup.connection_error".localized
                    throw NSError(domain: "WebDAV Error", code: -1,
                                  userInfo: [NSLocalizedDescriptionKey: errorMessage])
                }
                return ConnectionTestResult(
                    status: .success("backup.connection_success_webdav".localized),
                    newSFTPHostKeyFingerprint: nil,
                    newWebDAVCertificateFingerprint: webDAVService.consumeLastPinnedCertificateFingerprint()
                )

            case .s3:
                let pinnedCert = try await S3Service.shared.testConnection(
                    endpoint: s3Endpoint,
                    port: Int(s3Port) ?? 443,
                    bucket: s3Bucket,
                    region: s3Region,
                    accessKeyID: s3AccessKeyID,
                    secretAccessKey: s3SecretAccessKey
                )
                return ConnectionTestResult(
                    status: .success("backup.connection_success_s3".localized),
                    newSFTPHostKeyFingerprint: nil,
                    newWebDAVCertificateFingerprint: pinnedCert
                )
            }
        } catch let error as FTPError {
            return ConnectionTestResult(status: .failure(String(format: "backup.connection_error_ftp".localized, error.localizedDescription)), newSFTPHostKeyFingerprint: nil)
        } catch {
            return ConnectionTestResult(status: .failure(String(format: "backup.connection_error".localized, error.localizedDescription)), newSFTPHostKeyFingerprint: nil)
        }
    }
}

// MARK: - Saving

extension BackupFormModel {
    /// Checks that a source is chosen and readable.
    /// - Returns: The message to show, or `nil` if the source is usable.
    func sourceValidationError() -> String? {
        guard isPhotoLibrarySelected || selectedURL != nil else {
            return "backup.source_required".localized
        }

        if isPhotoLibrarySelected {
            let status = PHPhotoLibrary.authorizationStatus()
            guard status == .authorized || status == .limited else {
                return "backup.photo_permission_required".localized
            }
        }

        if !isPhotoLibrarySelected, let sourceURL = selectedURL {
            guard sourceURL.startAccessingSecurityScopedResource() else {
                return "backup.invalid_folder".localized
            }
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory)
            sourceURL.stopAccessingSecurityScopedResource()

            guard exists && isDirectory.boolValue else {
                return "backup.invalid_folder".localized
            }
        }

        return nil
    }

    /// Message to show when the selected server has no host, or `nil` if one is entered.
    var missingHostMessage: String? {
        server.host.isEmpty ? incompleteSettingsMessage : nil
    }

    var photoAlbumsDisplaySummary: String {
        guard !selectedPhotoAlbumIDs.isEmpty else {
            return "backup.photo_albums.all_library".localized
        }
        let countLabel = "backup.photo_albums.selected_count".localized(with: selectedPhotoAlbumIDs.count)
        let trimmedNames = selectedPhotoAlbumNamesSnapshot.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedNames.isEmpty {
            return countLabel
        }
        return "\(countLabel) · \(trimmedNames)"
    }

    var sftpKeyInspection: SSHKeyInspection? {
        guard sftpAuthMethod == .privateKey,
              !sftpPrivateKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if case .success(let info) = SSHKeyPairUtility.inspectPrivateKey(sftpPrivateKey) {
            return info
        }
        return nil
    }

    @discardableResult
    func generateNewEd25519Key() -> GeneratedSSHKeyPair {
        let generated = SSHKeyPairUtility.generateEd25519KeyPair()
        sftpAuthMethod = .privateKey
        sftpPrivateKey = generated.privateKeyPEM
        sftpKeyPassphrase = ""
        sftpKeyName = generated.suggestedFileName
        return generated
    }

    func applyImportedPrivateKey(_ rawKey: String, suggestedName: String) -> Result<SSHKeyInspection, SSHKeyInspectionError> {
        let result = SSHKeyPairUtility.inspectPrivateKey(rawKey)
        if case .success(let info) = result {
            sftpAuthMethod = .privateKey
            sftpPrivateKey = rawKey
            if !info.isEncrypted {
                sftpKeyPassphrase = ""
            }
            let cleanedName = suggestedName.trimmingCharacters(in: .whitespacesAndNewlines)
            sftpKeyName = cleanedName.isEmpty ? "id_\(info.algorithmName.lowercased().replacingOccurrences(of: " ", with: "_"))" : cleanedName
        }
        return result
    }

    var sourcePath: String {
        isPhotoLibrarySelected ? "PHOTOS_LIBRARY" : (selectedURL?.path ?? "")
    }

    var taskDisplayName: String {
        let trimmed = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return isPhotoLibrarySelected ? selectedMediaType.displayName : (selectedURL?.lastPathComponent ?? "backup.default_task_name".localized)
    }

    var frequency: BackupFrequency {
        let time = ScheduleTime(hour: selectedTime.hour, minute: selectedTime.minute)
        switch frequencyType {
        case .manual: return .manual
        case .daily: return .daily(time: time)
        case .weekly: return .weekly(day: selectedDay, time: time)
        case .monthly: return .monthly(day: selectedMonthDay, time: time)
        case .intervalHours: return .intervalHours(intervalHours)
        }
    }

    /// Whether `task` backs up the same source to the same server folder as this form.
    func describesSameBackup(as task: BackupTask) -> Bool {
        let server = server
        let sameBucket: Bool = {
            guard server.backupType == .s3 else { return true }
            return (task.s3BucketName ?? "").lowercased() == s3Bucket.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }()
        return (task.sourcePath ?? "") == sourcePath
            && task.backupType == server.backupType
            && task.serverHost.lowercased() == server.host.lowercased()
            && task.serverPort == server.port
            && task.destinationPath == server.destinationPath
            && sameBucket
    }

    /// Builds a task from the form. Creating it stores the entered password in the Keychain.
    func makeTask() -> BackupTask {
        let server = server
        let created = BackupTask(
            sourcePath: sourcePath,
            backupType: server.backupType,
            serverHost: server.host,
            serverPort: server.port,
            serverUsername: server.username,
            serverPassword: server.password,
            destinationPath: server.destinationPath,
            displayName: taskDisplayName,
            isEnabled: true,
            isPaused: false,
            frequency: frequency,
            scheduledTime: (frequencyType == .daily || frequencyType == .weekly || frequencyType == .monthly) ? selectedTime : nil,
            scheduledWeekday: (frequencyType == .weekly) ? selectedDay : nil,
            mediaType: isPhotoLibrarySelected ? selectedMediaType : .photosOnly,
            allowCellularForLocalServer: allowCellularForLocalServer,
            includeICloudAssets: isPhotoLibrarySelected ? includeICloudAssets : false,
            photoFolderStructure: isPhotoLibrarySelected ? photoFolderStructure : .flat,
            preserveOriginalPhotoFormat: isPhotoLibrarySelected ? preserveOriginalPhotoFormat : false,
            selectedPhotoAlbumIDs: isPhotoLibrarySelected ? selectedPhotoAlbumIDs : [],
            selectedPhotoAlbumNamesSnapshot: (isPhotoLibrarySelected && !selectedPhotoAlbumIDs.isEmpty && !selectedPhotoAlbumNamesSnapshot.isEmpty) ? selectedPhotoAlbumNamesSnapshot : nil,
            deletionPolicy: deletionPolicy,
            checksumMode: checksumMode,
            allowedStartTime: useAllowedWindow ? allowedStartTime : nil,
            allowedEndTime: useAllowedWindow ? allowedEndTime : nil,
            requiresExternalPower: requiresExternalPower,
            requiresWiFi: requiresWiFi,
            s3BucketName: selectedTarget == .s3 ? s3Bucket.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            s3Region: selectedTarget == .s3 ? (s3Region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "auto" : s3Region.trimmingCharacters(in: .whitespacesAndNewlines)) : nil
        )
        if selectedTarget == .sftp {
            created.sftpAuthMethod = sftpAuthMethod
            if sftpAuthMethod == .privateKey {
                created.sftpKeyName = sftpKeyName.isEmpty ? nil : sftpKeyName
                BackupCredentialStore.shared.savePrivateKey(sftpPrivateKey, for: created.id)
                BackupCredentialStore.shared.savePassphrase(sftpKeyPassphrase, for: created.id)
            } else {
                BackupCredentialStore.shared.deletePrivateKey(for: created.id)
                BackupCredentialStore.shared.deletePassphrase(for: created.id)
            }
        }
        return created
    }

    /// Copies the editable settings of `source` onto an existing task.
    static func copyTaskFields(from source: BackupTask, to target: BackupTask) {
        target.sourcePath = source.sourcePath
        target.backupType = source.backupType
        target.serverHost = source.serverHost
        target.serverPort = source.serverPort
        target.serverUsername = source.serverUsername
        if !source.resolvedServerPassword.isEmpty {
            target.saveServerPassword(source.resolvedServerPassword)
        }
        target.sftpAuthMethod = source.sftpAuthMethod
        target.sftpKeyName = source.sftpKeyName
        target.s3BucketName = source.s3BucketName
        target.s3Region = source.s3Region
        let credentialStore = BackupCredentialStore.shared
        if source.backupType == .sftp && source.sftpAuthMethod == .privateKey {
            if let key = credentialStore.privateKey(for: source.id) {
                credentialStore.savePrivateKey(key, for: target.id)
            }
            if let pass = credentialStore.passphrase(for: source.id) {
                credentialStore.savePassphrase(pass, for: target.id)
            }
        } else {
            credentialStore.deletePrivateKey(for: target.id)
            credentialStore.deletePassphrase(for: target.id)
        }
        credentialStore.deletePrivateKey(for: source.id)
        credentialStore.deletePassphrase(for: source.id)
        target.destinationPath = source.destinationPath
        target.displayName = source.displayName
        target.frequency = source.frequency
        target.scheduledTime = source.scheduledTime
        target.scheduledWeekday = source.scheduledWeekday
        target.mediaType = source.mediaType
        target.allowCellularForLocalServer = source.allowCellularForLocalServer
        target.includeICloudAssets = source.includeICloudAssets
        target.photoFolderStructure = source.photoFolderStructure
        target.preserveOriginalPhotoFormat = source.preserveOriginalPhotoFormat
        target.selectedPhotoAlbumIDs = source.selectedPhotoAlbumIDs
        target.selectedPhotoAlbumNamesSnapshot = source.selectedPhotoAlbumNamesSnapshot
        target.deletionPolicy = source.deletionPolicy
        target.checksumMode = source.checksumMode
        target.allowedStartTime = source.allowedStartTime
        target.allowedEndTime = source.allowedEndTime
        target.requiresExternalPower = source.requiresExternalPower
        target.requiresWiFi = source.requiresWiFi
        target.nextRunTime = nil
    }
}
