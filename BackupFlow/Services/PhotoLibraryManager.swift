@preconcurrency import Photos
import PhotosUI
import SwiftUI
import Combine
import OSLog
import UniformTypeIdentifiers

class PhotoLibraryManager: NSObject, ObservableObject {
    static let shared = PhotoLibraryManager()
    private let logger = Logger(subsystem: "com.backupflow.app", category: "PhotoLibrary")
    private let fileNameFormatterLock = NSLock()
    private lazy var fileNameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter
    }()
    
    @Published var authorizationStatus: PHAuthorizationStatus = .notDetermined
    @Published var hasAccess: Bool = false

    var hasFullLibraryAccess: Bool {
        PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
    }
    
    private override init() {
        super.init()
        checkAuthorizationStatus()
    }
    
    enum AssetFileExportResult {
        case success(url: URL, size: Int64)
        case iCloudOnly
        case timedOut
        case unavailable
    }

    struct PhotoAlbumSummary: Identifiable, Hashable, Sendable {
        let id: String
        let title: String
        let assetCount: Int
        let isSmartAlbum: Bool
        let systemImage: String
    }
    
    func requestAuthorization(completion: ((Bool) -> Void)? = nil) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            DispatchQueue.main.async {
                self.handleAuthorizationStatus(status)
                completion?(status == .authorized || status == .limited)
            }
        }
    }
    
    func checkAuthorizationStatus() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        handleAuthorizationStatus(status)
    }
    
    private func handleAuthorizationStatus(_ status: PHAuthorizationStatus) {
        self.authorizationStatus = status
        switch status {
        case .authorized, .limited:
            self.hasAccess = true
            logger.info("Fotoğraf kütüphanesine erişim izni verildi")
        case .denied, .restricted:
            self.hasAccess = false
            logger.warning("Fotoğraf kütüphanesine erişim reddedildi veya kısıtlandı")
        case .notDetermined:
            self.hasAccess = false
            logger.info("Fotoğraf kütüphanesi izni henüz istenmedi")
        @unknown default:
            self.hasAccess = false
            logger.error("Bilinmeyen izin durumu: \(status.rawValue)")
        }
    }
    
    // MARK: - Backup Support Methods
    nonisolated private func makeAssetFetchOptions(mediaType: MediaType) -> PHFetchOptions {
        let fetchOptions = PHFetchOptions()
        fetchOptions.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared]
        fetchOptions.includeHiddenAssets = false

        switch mediaType {
        case .photosOnly:
            fetchOptions.predicate = NSPredicate(format: "mediaType = %d", PHAssetMediaType.image.rawValue)
        case .videosOnly:
            fetchOptions.predicate = NSPredicate(format: "mediaType = %d", PHAssetMediaType.video.rawValue)
        case .photosAndVideos:
            fetchOptions.predicate = NSPredicate(
                format: "mediaType = %d OR mediaType = %d",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue
            )
        }

        fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        return fetchOptions
    }

    func getAllAssets(mediaType: MediaType) async throws -> [PHAsset] {
        try await fetchAssetsForBackup(mediaType: mediaType, albumIdentifiers: []).assets
    }

    func fetchAssetsForBackup(
        mediaType: MediaType,
        albumIdentifiers: [String]
    ) async throws -> (assets: [PHAsset], allRequestedAlbumsFound: Bool) {
        let currentStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        handleAuthorizationStatus(currentStatus)
        guard currentStatus == .authorized || currentStatus == .limited else {
            throw NSError(domain: "PhotoLibraryManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "error.photo_library.no_access".localized])
        }

        let fetchOptions = makeAssetFetchOptions(mediaType: mediaType)
        let requestedIDs = Array(Set(albumIdentifiers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }))

        if requestedIDs.isEmpty {
            let fetchResult = PHAsset.fetchAssets(with: fetchOptions)
            var assets: [PHAsset] = []
            assets.reserveCapacity(fetchResult.count)
            fetchResult.enumerateObjects { asset, _, _ in
                assets.append(asset)
            }
            logger.info("📱 BackupFlow: \(assets.count) adet \(mediaType.displayName) bulundu (Tüm Galeri)")
            return (assets, true)
        }

        let collectionsResult = PHAssetCollection.fetchAssetCollections(
            withLocalIdentifiers: requestedIDs,
            options: nil
        )
        var collections: [PHAssetCollection] = []
        var foundIDs = Set<String>()
        collectionsResult.enumerateObjects { collection, _, _ in
            collections.append(collection)
            foundIDs.insert(collection.localIdentifier)
        }

        let allFound = foundIDs.count == requestedIDs.count
        if !allFound {
            logger.warning("⚠️ Seçilen albümlerden bazıları kütüphanede bulunamadı (\(foundIDs.count)/\(requestedIDs.count))")
        }

        var seenAssetIDs = Set<String>()
        var deduplicatedAssets: [PHAsset] = []
        for collection in collections {
            let result = PHAsset.fetchAssets(in: collection, options: fetchOptions)
            result.enumerateObjects { asset, _, _ in
                if seenAssetIDs.insert(asset.localIdentifier).inserted {
                    deduplicatedAssets.append(asset)
                }
            }
        }

        deduplicatedAssets.sort { lhs, rhs in
            let lDate = lhs.creationDate ?? .distantPast
            let rDate = rhs.creationDate ?? .distantPast
            if lDate == rDate {
                return lhs.localIdentifier < rhs.localIdentifier
            }
            return lDate < rDate
        }

        logger.info("📱 BackupFlow: Seçili \(collections.count) albümden \(deduplicatedAssets.count) adet \(mediaType.displayName) bulundu")
        return (deduplicatedAssets, allFound)
    }

    func fetchAvailableAlbums(mediaType: MediaType) async -> [PhotoAlbumSummary] {
        let currentStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        handleAuthorizationStatus(currentStatus)
        guard currentStatus == .authorized || currentStatus == .limited else {
            return []
        }

        return await Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return [] }
            let assetOptions = self.makeAssetFetchOptions(mediaType: mediaType)
            var summaries: [PhotoAlbumSummary] = []
            var seenAlbumIDs = Set<String>()

            let smartAlbumSpecs: [(PHAssetCollectionSubtype, String)] = [
                (.smartAlbumFavorites, "heart.fill"),
                (.smartAlbumScreenshots, "camera.viewfinder"),
                (.smartAlbumSelfPortraits, "person.crop.square"),
                (.smartAlbumLivePhotos, "livephoto"),
                (.smartAlbumPanoramas, "pano"),
                (.smartAlbumVideos, "video.fill"),
                (.smartAlbumCinematic, "film"),
                (.smartAlbumSlomoVideos, "slowmo"),
                (.smartAlbumTimelapses, "timelapse")
            ]

            for (subtype, icon) in smartAlbumSpecs {
                let result = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
                result.enumerateObjects { collection, _, _ in
                    guard seenAlbumIDs.insert(collection.localIdentifier).inserted else { return }
                    let count = PHAsset.fetchAssets(in: collection, options: assetOptions).count
                    guard count > 0 else { return }
                    let title = (collection.localizedTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty else { return }
                    summaries.append(
                        PhotoAlbumSummary(
                            id: collection.localIdentifier,
                            title: title,
                            assetCount: count,
                            isSmartAlbum: true,
                            systemImage: icon
                        )
                    )
                }
            }

            var userAlbums: [PhotoAlbumSummary] = []
            let albumResult = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            albumResult.enumerateObjects { collection, _, _ in
                guard seenAlbumIDs.insert(collection.localIdentifier).inserted else { return }
                let title = (collection.localizedTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { return }
                let count = PHAsset.fetchAssets(in: collection, options: assetOptions).count
                let icon = collection.assetCollectionSubtype == .albumCloudShared ? "person.2.crop.square.stack" : "rectangle.stack"
                userAlbums.append(
                    PhotoAlbumSummary(
                        id: collection.localIdentifier,
                        title: title,
                        assetCount: count,
                        isSmartAlbum: false,
                        systemImage: icon
                    )
                )
            }

            userAlbums.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            summaries.append(contentsOf: userAlbums)
            return summaries
        }.value
    }

    private func primaryResource(for asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        switch asset.mediaType {
        case .image:
            return resources.first(where: { $0.type == .photo || $0.type == .fullSizePhoto }) ?? resources.first
        case .video:
            return resources.first(where: { $0.type == .video || $0.type == .fullSizeVideo }) ?? resources.first
        default:
            return nil
        }
    }

    /// Reads the byte size reported by Photos metadata without exporting the asset to disk.
    /// Allows unchanged remote files to be skipped immediately during background syncs.
    func localResourceSize(for asset: PHAsset) -> Int64? {
        guard let resource = primaryResource(for: asset),
              let sizeNumber = resource.value(forKey: "fileSize") as? NSNumber else {
            return nil
        }
        let size = sizeNumber.int64Value
        return size > 0 ? size : nil
    }
    
    func exportAssetToTemporaryFile(asset: PHAsset, fileName: String, allowNetworkAccess: Bool = false) async -> AssetFileExportResult {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("backupflow_exports", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: tempRoot.path
            )
        } catch {
            logger.warning("⚠️ Geçici medya klasörü oluşturulamadı: \(error.localizedDescription)")
            return .unavailable
        }

        let safeTempName = (fileName as NSString).lastPathComponent
        let tempURL = tempRoot.appendingPathComponent(safeTempName)
        if FileManager.default.fileExists(atPath: tempURL.path) {
            try? FileManager.default.removeItem(at: tempURL)
        }

        return await withCheckedContinuation { continuation in
            let resumeLock = NSLock()
            var didResume = false
            let mediaType = asset.mediaType
            let assetIdentifier = asset.localIdentifier

            func tryResume(_ result: AssetFileExportResult) -> Bool {
                resumeLock.lock()
                defer { resumeLock.unlock() }
                if didResume { return false }
                didResume = true
                continuation.resume(returning: result)
                return true
            }

            Task {
                // Multi-GB videos (e.g. 2.4+ GB 4K recordings) need generous export time, especially in background/locked state.
                let timeout: UInt64 = mediaType == .video ? 600_000_000_000 : 90_000_000_000
                try? await Task.sleep(nanoseconds: timeout)
                if tryResume(.timedOut) {
                    try? FileManager.default.removeItem(at: tempURL)
                    self.logger.warning("⚠️ Medya dosyası dışa aktarma zaman aşımı: \(assetIdentifier.prefix(8))")
                }
            }

            DispatchQueue.global(qos: .userInitiated).async {
                guard let resource = self.primaryResource(for: asset) else {
                    _ = tryResume(.unavailable)
                    return
                }

                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = allowNetworkAccess

                PHAssetResourceManager.default().writeData(for: resource, toFile: tempURL, options: options) { error in
                    if let error {
                        let nsError = error as NSError
                        try? FileManager.default.removeItem(at: tempURL)
                        if !allowNetworkAccess, nsError.domain == "PHPhotosErrorDomain", (nsError.code == 3164 || nsError.code == 3169) {
                            _ = tryResume(.iCloudOnly)
                        } else {
                            self.logger.warning("⚠️ Medya dosyası dışa aktarılamadı: \(error.localizedDescription)")
                            _ = tryResume(.unavailable)
                        }
                        return
                    }

                    try? FileManager.default.setAttributes(
                        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                        ofItemAtPath: tempURL.path
                    )
                    let fileSize = Int64((try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    if fileSize > 0 {
                        if !tryResume(.success(url: tempURL, size: fileSize)) {
                            try? FileManager.default.removeItem(at: tempURL)
                        }
                    } else {
                        try? FileManager.default.removeItem(at: tempURL)
                        _ = tryResume(.unavailable)
                    }
                }
            }
        }
    }
    
    func generateFileName(for asset: PHAsset, preserveOriginalExtension: Bool = false) -> String {
        if let ledgerEntry = RestoredPhotoLedgerStore.shared.entry(forLocalIdentifier: asset.localIdentifier) {
            return ledgerEntry.originalFileName
        }
        let origExt: String? = preserveOriginalExtension ? originalFileExtension(for: asset) : nil
        return Self.formatFileName(
            creationDate: asset.creationDate ?? Date(),
            localIdentifier: asset.localIdentifier,
            mediaType: asset.mediaType,
            originalExtension: origExt,
            preserveOriginalExtension: preserveOriginalExtension,
            formatterLock: fileNameFormatterLock,
            dateFormatter: fileNameDateFormatter
        )
    }

    func generateRelativePath(
        for asset: PHAsset,
        folderStructure: PhotoFolderStructure = .flat,
        preserveOriginalExtension: Bool = false
    ) -> String {
        if let ledgerEntry = RestoredPhotoLedgerStore.shared.entry(forLocalIdentifier: asset.localIdentifier) {
            return ledgerEntry.relativePath
        }
        let creationDate = asset.creationDate ?? Date()
        let fileName = generateFileName(for: asset, preserveOriginalExtension: preserveOriginalExtension)
        if let prefix = folderStructure.subfolderPrefix(for: creationDate) {
            return "\(prefix)/\(fileName)"
        }
        return fileName
    }

    static func resolveFileName(
        creationDate: Date,
        localIdentifier: String,
        mediaType: PHAssetMediaType,
        originalExtension: String? = nil,
        preserveOriginalExtension: Bool = false
    ) -> String {
        if let ledgerEntry = RestoredPhotoLedgerStore.shared.entry(forLocalIdentifier: localIdentifier) {
            return ledgerEntry.originalFileName
        }
        return formatFileName(
            creationDate: creationDate,
            localIdentifier: localIdentifier,
            mediaType: mediaType,
            originalExtension: originalExtension,
            preserveOriginalExtension: preserveOriginalExtension
        )
    }

    static func resolveRelativePath(
        creationDate: Date,
        localIdentifier: String,
        mediaType: PHAssetMediaType,
        folderStructure: PhotoFolderStructure = .flat,
        originalExtension: String? = nil,
        preserveOriginalExtension: Bool = false
    ) -> String {
        if let ledgerEntry = RestoredPhotoLedgerStore.shared.entry(forLocalIdentifier: localIdentifier) {
            return ledgerEntry.relativePath
        }
        let fileName = resolveFileName(
            creationDate: creationDate,
            localIdentifier: localIdentifier,
            mediaType: mediaType,
            originalExtension: originalExtension,
            preserveOriginalExtension: preserveOriginalExtension
        )
        if let prefix = folderStructure.subfolderPrefix(for: creationDate) {
            return "\(prefix)/\(fileName)"
        }
        return fileName
    }

    /// Reads the original file extension (e.g. `heic`, `dng`, `mov`, `png`) from asset metadata.
    private func originalFileExtension(for asset: PHAsset) -> String? {
        if let fastName = asset.value(forKey: "filename") as? String {
            let ext = (fastName as NSString).pathExtension.lowercased()
            if !ext.isEmpty { return ext }
        }
        if let resourceName = primaryResource(for: asset)?.originalFilename {
            let ext = (resourceName as NSString).pathExtension.lowercased()
            if !ext.isEmpty { return ext }
        }
        return nil
    }

    static func formatFileName(
        creationDate: Date,
        localIdentifier: String,
        mediaType: PHAssetMediaType,
        originalExtension: String? = nil,
        preserveOriginalExtension: Bool = false,
        formatterLock: NSLock? = nil,
        dateFormatter: DateFormatter? = nil
    ) -> String {
        let dateString: String
        if let lock = formatterLock, let formatter = dateFormatter {
            dateString = lock.withLock { formatter.string(from: creationDate) }
        } else {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            dateString = formatter.string(from: creationDate)
        }

        let defaultExtension: String
        if mediaType == .image {
            defaultExtension = "jpg"
        } else if mediaType == .video {
            defaultExtension = "mp4"
        } else {
            defaultExtension = "unknown"
        }

        let cleanedOriginal = originalExtension?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()

        let fileExtension: String
        if preserveOriginalExtension, let cleanedOriginal, !cleanedOriginal.isEmpty {
            fileExtension = cleanedOriginal
        } else {
            fileExtension = defaultExtension
        }

        let sanitizedIdentifier = localIdentifier
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        let idFragment = String(sanitizedIdentifier.prefix(12))

        return "\(dateString)_\(idFragment).\(fileExtension)"
    }
}

nonisolated struct LocalPhotoAssetSnapshot: Sendable, Hashable {
    let localIdentifier: String
    let idFragment: String
    let creationDate: Date?
    let isVideo: Bool
    let resourceSize: Int64?

    init(
        localIdentifier: String,
        creationDate: Date?,
        isVideo: Bool,
        resourceSize: Int64?
    ) {
        self.localIdentifier = localIdentifier
        let sanitized = localIdentifier
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        self.idFragment = String(sanitized.prefix(12))
        self.creationDate = creationDate
        self.isVideo = isVideo
        self.resourceSize = resourceSize
    }
}

protocol PhotoLibraryInventoryProviding: Sendable {
    func currentAuthorizationStatus() async -> PHAuthorizationStatus
    func fetchAssetSnapshots(mediaType: MediaType) async throws -> [LocalPhotoAssetSnapshot]
}

extension PhotoLibraryManager: @unchecked Sendable, PhotoLibraryInventoryProviding {
    func currentAuthorizationStatus() async -> PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    func fetchAssetSnapshots(mediaType: MediaType) async throws -> [LocalPhotoAssetSnapshot] {
        let assets = try await getAllAssets(mediaType: mediaType)
        return assets.map { asset in
            LocalPhotoAssetSnapshot(
                localIdentifier: asset.localIdentifier,
                creationDate: asset.creationDate,
                isVideo: asset.mediaType == .video,
                resourceSize: localResourceSize(for: asset)
            )
        }
    }
}
