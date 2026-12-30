import Photos
import SwiftUI

struct PhotoAlbumPickerSheet: View {
    let mediaType: MediaType
    @Binding var selectedAlbumIDs: [String]
    @Binding var selectedAlbumNamesSnapshot: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var albums: [PhotoLibraryManager.PhotoAlbumSummary] = []
    @State private var draftSelectedIDs: Set<String> = []
    @State private var searchText = ""
    @State private var isLoading = true

    private var filteredSmartAlbums: [PhotoLibraryManager.PhotoAlbumSummary] {
        albums.filter { album in
            album.isSmartAlbum && matchesSearch(album.title)
        }
    }

    private var filteredUserAlbums: [PhotoLibraryManager.PhotoAlbumSummary] {
        albums.filter { album in
            !album.isSmartAlbum && matchesSearch(album.title)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        toggleAllLibrary()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "photo.on.rectangle.angled")
                                .foregroundStyle(BF.accent)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("backup.photo_albums.all_library".localized)
                                    .foregroundStyle(.primary)
                                Text("backup.photo_albums.all_library_hint".localized)
                                    .font(BF.monoSmall)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if draftSelectedIDs.isEmpty {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(BF.ok)
                            }
                        }
                    }
                    .accessibilityIdentifier("photo_albums.all_library")
                }
                .listRowBackground(BF.surface)

                if isLoading {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("backup.photo_albums.loading".localized)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .listRowBackground(BF.surface)
                } else if albums.isEmpty {
                    Section {
                        Text("backup.photo_albums.empty".localized)
                            .foregroundStyle(.secondary)
                    }
                    .listRowBackground(BF.surface)
                } else {
                    if !filteredSmartAlbums.isEmpty {
                        Section {
                            ForEach(filteredSmartAlbums) { album in
                                albumRow(album)
                            }
                        } header: {
                            Text("backup.photo_albums.smart_section".localized.uppercased())
                                .font(BF.monoSmall)
                                .textCase(nil)
                        }
                        .listRowBackground(BF.surface)
                    }

                    if !filteredUserAlbums.isEmpty {
                        Section {
                            ForEach(filteredUserAlbums) { album in
                                albumRow(album)
                            }
                        } header: {
                            Text("backup.photo_albums.user_section".localized.uppercased())
                                .font(BF.monoSmall)
                                .textCase(nil)
                        }
                        .listRowBackground(BF.surface)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(BF.bg)
            .searchable(text: $searchText, prompt: "backup.photo_albums.search".localized)
            .navigationTitle("backup.photo_albums.title".localized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("alert.cancel".localized) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("backup.ok".localized) {
                        commitSelection()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .tint(BF.accent)
        .preferredColorScheme(.dark)
        .task {
            draftSelectedIDs = Set(selectedAlbumIDs)
            albums = await PhotoLibraryManager.shared.fetchAvailableAlbums(mediaType: mediaType)
            isLoading = false
        }
    }

    @ViewBuilder
    private func albumRow(_ album: PhotoLibraryManager.PhotoAlbumSummary) -> some View {
        let isSelected = draftSelectedIDs.contains(album.id)
        Button {
            toggleAlbum(album.id)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: album.systemImage)
                    .foregroundStyle(isSelected ? BF.ok : BF.accent)
                    .frame(width: 24)
                Text(album.title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                Text("\(album.assetCount)")
                    .font(BF.mono)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? BF.ok : .secondary)
            }
        }
    }

    private func matchesSearch(_ title: String) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return title.localizedCaseInsensitiveContains(query)
    }

    private func toggleAllLibrary() {
        if reduceMotion {
            draftSelectedIDs.removeAll()
        } else {
            withAnimation(.easeInOut(duration: 0.15)) {
                draftSelectedIDs.removeAll()
            }
        }
    }

    private func toggleAlbum(_ id: String) {
        let update = {
            if draftSelectedIDs.contains(id) {
                draftSelectedIDs.remove(id)
            } else {
                draftSelectedIDs.insert(id)
            }
        }
        if reduceMotion {
            update()
        } else {
            withAnimation(.easeInOut(duration: 0.15), update)
        }
    }

    private func commitSelection() {
        if draftSelectedIDs.isEmpty {
            selectedAlbumIDs = []
            selectedAlbumNamesSnapshot = ""
            return
        }

        let orderedAlbums = albums.filter { draftSelectedIDs.contains($0.id) }
        // Preserve any previously selected IDs even if currently empty under a narrower mediaType filter
        var orderedIDs = orderedAlbums.map(\.id)
        for id in draftSelectedIDs where !orderedIDs.contains(id) {
            orderedIDs.append(id)
        }
        selectedAlbumIDs = orderedIDs
        let names = orderedAlbums.map(\.title)
        selectedAlbumNamesSnapshot = names.joined(separator: ", ")
    }
}
