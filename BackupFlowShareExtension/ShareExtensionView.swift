import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ShareExtensionView: View {
    let providers: [NSItemProvider]
    let onOpenMainApp: (URL) -> Void
    let onFinish: () -> Void
    let onCancel: () -> Void

    private static let bg = Color(red: 0.055, green: 0.063, blue: 0.075)
    private static let surface = Color(red: 0.094, green: 0.106, blue: 0.125)
    private static let accent = Color(red: 0.42, green: 0.62, blue: 1.00)
    private static let ok = Color(red: 0.30, green: 0.78, blue: 0.50)
    private static let fail = Color(red: 0.93, green: 0.36, blue: 0.33)
    private static let protoSFTP = Color(red: 0.18, green: 0.58, blue: 0.36)
    private static let protoWebDAV = Color(red: 0.48, green: 0.46, blue: 0.96)
    private static let protoFTP = Color(red: 0.96, green: 0.58, blue: 0.22)
    private static let protoS3 = Color(red: 0.16, green: 0.78, blue: 0.88)
    private static let mono = Font.system(.footnote, design: .monospaced)
    private static let monoSmall = Font.system(.caption, design: .monospaced)

    @State private var targets: [ShareTargetDestination] = []
    @State private var selectedTargetID: UUID?
    @State private var subfolderText = ""
    @State private var previewLabels: [String] = []
    @State private var isStaging = false
    @State private var didQueueSuccess = false
    @State private var errorMessage: String?

    private var selectedTarget: ShareTargetDestination? {
        guard let selectedTargetID else { return targets.first }
        return targets.first(where: { $0.taskID == selectedTargetID }) ?? targets.first
    }

    var body: some View {
        NavigationStack {
            Group {
                if targets.isEmpty {
                    emptyTargetsView
                } else {
                    mainFormView
                }
            }
            .background(Self.bg)
            .navigationTitle(ShareL10n.tr("title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(ShareL10n.tr("cancel")) {
                        onCancel()
                    }
                    .disabled(isStaging)
                }
            }
        }
        .tint(Self.accent)
        .preferredColorScheme(.dark)
        .onAppear {
            loadInitialData()
        }
    }

    private var emptyTargetsView: some View {
        VStack(spacing: 16) {
            Image(systemName: "externaldrive.badge.plus")
                .font(.system(size: 40))
                .foregroundStyle(Self.accent)

            Text(ShareL10n.tr("no_targets_title"))
                .font(.headline)

            Text(ShareL10n.tr("no_targets_body"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Button {
                if let url = URL(string: "\(ShareInboxStore.urlScheme)://open") {
                    onOpenMainApp(url)
                }
                onFinish()
            } label: {
                Text(ShareL10n.tr("open_app"))
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Self.bg)
    }

    private var mainFormView: some View {
        Form {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "doc.on.doc.fill")
                        .foregroundStyle(Self.accent)
                    Text(ShareL10n.itemsCount(providers.count))
                        .fontWeight(.medium)
                        .monospacedDigit()
                }
                if !previewLabels.isEmpty {
                    Text(previewLabels.joined(separator: ", "))
                        .font(Self.monoSmall)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            } header: {
                Text(ShareL10n.tr("items_section").uppercased())
                    .font(Self.monoSmall)
                    .textCase(nil)
            }
            .listRowBackground(Self.surface)

            Section {
                ForEach(targets) { target in
                    Button {
                        selectedTargetID = target.taskID
                    } label: {
                        HStack(spacing: 10) {
                            Text(target.protocolBadge)
                                .font(Self.monoSmall)
                                .fontWeight(.semibold)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(protocolColor(target.protocolRaw).opacity(0.2))
                                .foregroundStyle(protocolColor(target.protocolRaw))
                                .clipShape(RoundedRectangle(cornerRadius: 4))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(target.displayName)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(target.formattedHostSummary)
                                    .font(Self.monoSmall)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer()

                            if selectedTarget?.taskID == target.taskID {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Self.ok)
                            }
                        }
                    }
                    .disabled(isStaging)
                }

                LabeledContent(ShareL10n.tr("subfolder_label")) {
                    TextField(ShareL10n.tr("subfolder_placeholder"), text: $subfolderText)
                        .multilineTextAlignment(.trailing)
                        .font(Self.mono)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(isStaging)
                }
            } header: {
                Text(ShareL10n.tr("destination_section").uppercased())
                    .font(Self.monoSmall)
                    .textCase(nil)
            }
            .listRowBackground(Self.surface)

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(Self.monoSmall)
                        .foregroundStyle(Self.fail)
                }
                .listRowBackground(Self.surface)
            }

            Section {
                if didQueueSuccess {
                    HStack {
                        Spacer()
                        Label(ShareL10n.tr("queued_done"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Self.ok)
                            .fontWeight(.semibold)
                        Spacer()
                    }
                } else if isStaging {
                    HStack(spacing: 10) {
                        Spacer()
                        ProgressView().controlSize(.small)
                        Text(ShareL10n.tr("preparing"))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                } else {
                    Button {
                        Task { await handleSubmit(openImmediately: true) }
                    } label: {
                        HStack {
                            Spacer()
                            Label(ShareL10n.tr("send_now"), systemImage: "arrow.up.circle.fill")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(providers.isEmpty || selectedTarget == nil)

                    Button {
                        Task { await handleSubmit(openImmediately: false) }
                    } label: {
                        HStack {
                            Spacer()
                            Label(ShareL10n.tr("queue_only"), systemImage: "tray.and.arrow.down")
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                    }
                    .disabled(providers.isEmpty || selectedTarget == nil)
                }
            }
            .listRowBackground(Self.surface)
        }
        .scrollContentBackground(.hidden)
    }

    private func protocolColor(_ proto: String) -> Color {
        switch proto.lowercased() {
        case "sftp": return Self.protoSFTP
        case "webdav": return Self.protoWebDAV
        case "ftp": return Self.protoFTP
        case "s3": return Self.protoS3
        default: return .secondary
        }
    }

    private func loadInitialData() {
        let loaded = ShareInboxStore.loadAvailableTargets()
        targets = loaded
        if let savedID = ShareInboxStore.lastSelectedTargetID(),
           loaded.contains(where: { $0.taskID == savedID }) {
            selectedTargetID = savedID
        } else {
            selectedTargetID = loaded.first?.taskID
        }

        previewLabels = providers.enumerated().map { index, provider in
            if let name = provider.suggestedName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                return "Video_\(index + 1)"
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                return "Photo_\(index + 1)"
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                return "Link_\(index + 1)"
            }
            return "File_\(index + 1)"
        }
    }

    private func handleSubmit(openImmediately: Bool) async {
        guard let target = selectedTarget, !providers.isEmpty else { return }
        errorMessage = nil
        isStaging = true

        let batchID = UUID()
        var existingNames = Set<String>()
        var stagedItems: [ShareQueuedItem] = []

        for (index, provider) in providers.enumerated() {
            if let item = await Self.stageProvider(
                provider,
                index: index + 1,
                batchID: batchID,
                existingNames: &existingNames
            ) {
                stagedItems.append(item)
            }
        }

        guard !stagedItems.isEmpty else {
            ShareInboxStore.cleanupStagingDirectory(batchID: batchID)
            isStaging = false
            errorMessage = ShareL10n.tr("no_items_error")
            return
        }

        let batch = ShareUploadBatch(
            id: batchID,
            targetTaskID: target.taskID,
            targetDisplayName: target.displayName,
            subfolderName: ShareInboxStore.sanitizeSubfolder(subfolderText),
            createdAt: Date(),
            items: stagedItems
        )

        do {
            try ShareInboxStore.enqueueBatch(batch)
            ShareInboxStore.setLastSelectedTargetID(target.taskID)
        } catch {
            ShareInboxStore.cleanupStagingDirectory(batchID: batchID)
            isStaging = false
            errorMessage = error.localizedDescription
            return
        }

        if openImmediately, let url = ShareInboxStore.makeHandoffURL(batchID: batchID) {
            onOpenMainApp(url)
            onFinish()
        } else {
            didQueueSuccess = true
            try? await Task.sleep(nanoseconds: 550_000_000)
            onFinish()
        }
    }

    // MARK: - Memory-Safe Disk Streaming for NSItemProvider

    private static func stageProvider(
        _ provider: NSItemProvider,
        index: Int,
        batchID: UUID,
        existingNames: inout Set<String>
    ) async -> ShareQueuedItem? {
        // 1. Prefer file representation for movies, images, PDFs, archives, and generic files (0 RAM spike on 4K videos!)
        let preferredFileTypes: [UTType] = [.movie, .video, .image, .pdf, .archive, .audio, .data, .fileURL, .item]
        for utType in preferredFileTypes where provider.hasItemConformingToTypeIdentifier(utType.identifier) {
            if utType == .url && !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                continue
            }
            if let staged = await copyFileRepresentation(
                from: provider,
                typeIdentifier: utType.identifier,
                fallbackIndex: index,
                fallbackExt: utType.preferredFilenameExtension,
                batchID: batchID,
                existingNames: &existingNames
            ) {
                return staged
            }
        }

        // 2. Fallback for in-memory UIImage (e.g. direct iOS Screenshot preview share)
        if provider.canLoadObject(ofClass: UIImage.self),
           let imageData = await loadUIImageJPEGData(from: provider) {
            let base = provider.suggestedName ?? "SharedPhoto_\(index)"
            let fileName = (base as NSString).pathExtension.isEmpty ? "\(base).jpg" : base
            return try? ShareInboxStore.stageData(
                imageData,
                preferredFileName: fileName,
                batchID: batchID,
                existingNames: &existingNames
            )
        }

        // 3. Fallback for shared Web URL
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
           let sharedURL = await loadURL(from: provider) {
            if sharedURL.isFileURL, FileManager.default.fileExists(atPath: sharedURL.path) {
                return try? ShareInboxStore.stageFile(
                    from: sharedURL,
                    preferredFileName: sharedURL.lastPathComponent,
                    batchID: batchID,
                    existingNames: &existingNames
                )
            }
            let internetShortcut = "[InternetShortcut]\r\nURL=\(sharedURL.absoluteString)\r\n"
            let hostStem = sharedURL.host ?? "Link_\(index)"
            return try? ShareInboxStore.stageData(
                Data(internetShortcut.utf8),
                preferredFileName: "\(hostStem).url",
                batchID: batchID,
                existingNames: &existingNames
            )
        }

        // 4. Fallback for plain text snippet
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
           let text = await loadText(from: provider) {
            let base = provider.suggestedName ?? "SharedNote_\(index)"
            let fileName = (base as NSString).pathExtension.isEmpty ? "\(base).txt" : base
            return try? ShareInboxStore.stageData(
                Data(text.utf8),
                preferredFileName: fileName,
                batchID: batchID,
                existingNames: &existingNames
            )
        }

        return nil
    }

    private static func copyFileRepresentation(
        from provider: NSItemProvider,
        typeIdentifier: String,
        fallbackIndex: Int,
        fallbackExt: String?,
        batchID: UUID,
        existingNames: inout Set<String>
    ) async -> ShareQueuedItem? {
        let suggested = provider.suggestedName
        // Copy inside the callback before iOS deletes the temporary provider URL!
        let tempCopyResult: (tempURL: URL, originalName: String)? = await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let rawName: String = {
                    let urlName = url.lastPathComponent
                    if let suggested, !suggested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let ext = (urlName as NSString).pathExtension
                        if (suggested as NSString).pathExtension.isEmpty, !ext.isEmpty {
                            return "\(suggested).\(ext)"
                        }
                        return suggested
                    }
                    if !urlName.isEmpty { return urlName }
                    let ext = fallbackExt ?? "dat"
                    return "Shared_\(fallbackIndex).\(ext)"
                }()

                let scratchURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("bf_share_\(UUID().uuidString)_\(url.lastPathComponent)")
                do {
                    try FileManager.default.copyItem(at: url, to: scratchURL)
                    continuation.resume(returning: (scratchURL, rawName))
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }

        guard let tempCopy = tempCopyResult else { return nil }
        defer { try? FileManager.default.removeItem(at: tempCopy.tempURL) }

        return try? ShareInboxStore.stageFile(
            from: tempCopy.tempURL,
            preferredFileName: tempCopy.originalName,
            batchID: batchID,
            existingNames: &existingNames
        )
    }

    private static func loadUIImageJPEGData(from provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: UIImage.self) { object, _ in
                guard let image = object as? UIImage else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: image.jpegData(compressionQuality: 0.95))
            }
        }
    }

    private static func loadURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let str = item as? String, let url = URL(string: str) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func loadText(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                if let text = item as? String {
                    continuation.resume(returning: text)
                } else if let data = item as? Data, let text = String(data: data, encoding: .utf8) {
                    continuation.resume(returning: text)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
