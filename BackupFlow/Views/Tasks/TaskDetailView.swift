import SwiftUI
import SwiftData

struct TaskDetailView: View {
    let task: BackupTask
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @State private var histories: [BackupHistory] = []
    @State private var isLoading = true
    @State private var showingEdit = false
    @State private var showingRestore = false
    
    init(task: BackupTask) {
        self.task = task
    }
    
    private static let taskDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM.yyyy HH:mm"
        formatter.locale = Locale.current
        formatter.timeZone = TimeZone.current
        return formatter
    }()

    private static let fileSizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = true
        return formatter
    }()
    
    var body: some View {
        Form {
            // Genel Bilgiler
            Section {
                LabeledContent(
                    "task.details.source".localized,
                    value: task.sourcePath == "PHOTOS_LIBRARY"
                        ? "backup.photos_option".localized
                        : URL(fileURLWithPath: task.sourcePath ?? "").lastPathComponent
                )
                if task.sourcePath == "PHOTOS_LIBRARY" {
                    let albumSummary: String = {
                        let ids = task.selectedPhotoAlbumIDs
                        guard !ids.isEmpty else { return "backup.photo_albums.all_library".localized }
                        if let snapshot = task.selectedPhotoAlbumNamesSnapshot, !snapshot.isEmpty {
                            return snapshot
                        }
                        return "backup.photo_albums.selected_count".localized(with: ids.count)
                    }()
                    LabeledContent("backup.photo_albums.label".localized, value: albumSummary)
                    LabeledContent("backup.photo_folder_structure".localized, value: task.photoFolderStructure.displayName)
                    if task.preserveOriginalPhotoFormat {
                        LabeledContent("backup.preserve_original_format".localized, value: "backup.ok".localized)
                    }
                }
                LabeledContent("task.details.status".localized, value: task.backupStatus.displayName)
                LabeledContent("task.details.schedule".localized, value: task.frequency.displayText)
                LabeledContent("backup.deletion_policy".localized, value: task.deletionPolicy.displayName)
                LabeledContent("backup.checksum".localized, value: task.checksumMode.displayName)
                if task.requiresWiFi {
                    LabeledContent("task.details.network".localized, value: "backup.require_wifi".localized)
                }
                if task.requiresExternalPower {
                    LabeledContent("task.details.power".localized, value: "backup.require_external_power".localized)
                }
                if let category = task.lastFailureCategory {
                    LabeledContent("task.details.last_failure".localized) {
                        Text(category.displayName)
                            .foregroundStyle(BF.fail)
                    }
                }
                if let nextRun = task.nextRunTime {
                    LabeledContent("task.details.next_backup".localized) {
                        Text(Self.taskDateFormatter.string(from: nextRun))
                            .font(BF.mono)
                            .monospacedDigit()
                    }
                }
            } header: {
                sectionLabel("task.details.general".localized.uppercased())
            }
            .listRowBackground(BF.surface)

            // Sunucu Bilgileri
            Section {
                LabeledContent("task.details.server".localized) {
                    Text(task.ftpHost).font(BF.mono)
                }
                if task.backupType == .s3 {
                    if let bucket = task.s3BucketName, !bucket.isEmpty {
                        LabeledContent("backup.s3_bucket".localized) {
                            Text(bucket).font(BF.mono)
                        }
                    }
                    if let region = task.s3Region, !region.isEmpty {
                        LabeledContent("backup.s3_region".localized) {
                            Text(region).font(BF.mono)
                        }
                    }
                    LabeledContent("backup.s3_access_key".localized) {
                        Text(task.ftpUsername).font(BF.mono)
                    }
                } else {
                    LabeledContent("task.details.port".localized) {
                        Text(String(task.ftpPort)).font(BF.mono).monospacedDigit()
                    }
                    LabeledContent("task.details.user".localized) {
                        Text(task.isAnonymous ? "task.details.anonymous".localized : task.ftpUsername)
                            .font(BF.mono)
                    }
                }
                if task.backupType == .sftp {
                    let authValue: String = {
                        guard task.sftpAuthMethod == .privateKey else {
                            return task.sftpAuthMethod.displayName
                        }
                        if let keyName = task.sftpKeyName, !keyName.isEmpty {
                            return "\(task.sftpAuthMethod.displayName) (\(keyName))"
                        }
                        return task.sftpAuthMethod.displayName
                    }()
                    LabeledContent("backup.sftp_auth_method".localized) {
                        Text(authValue).font(BF.mono)
                    }
                }
            } header: {
                sectionLabel("task.details.server_section".localized.uppercased())
            }
            .listRowBackground(BF.surface)

            // Son Yedeklemeler
            Section {
                if isLoading {
                    ProgressView()
                } else if histories.isEmpty {
                    Text("task.details.no_backups".localized)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(histories.filter { $0.isLiveInContext }) { history in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(Self.taskDateFormatter.string(from: history.timestamp))
                                    .font(BF.mono)
                                    .monospacedDigit()
                                Spacer()
                                Text(BackupHistory.localizedStatus(history.status))
                                    .font(BF.monoSmall)
                                    .foregroundStyle(history.status == BackupStatus.completed.rawValue ? BF.ok : BF.fail)
                            }

                            if history.status == BackupStatus.completed.rawValue {
                                Text("\(history.totalFiles)\("task.details.files_size".localized)\(Self.fileSizeFormatter.string(fromByteCount: history.totalBytes))")
                                    .font(BF.monoSmall)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)

                                Text("task.details.duration_prefix".localized + formatDuration(history.duration))
                                    .font(BF.monoSmall)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            } header: {
                sectionLabel("task.details.recent_backups".localized.uppercased())
            }
            .listRowBackground(BF.surface)
        }
        .scrollContentBackground(.hidden)
        .background(BF.bg)
        .tint(BF.accent)
        .preferredColorScheme(.dark)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                HStack(spacing: 12) {
                    Button("common.edit".localized) {
                        showingEdit = true
                    }
                    Button {
                        showingRestore = true
                    } label: {
                        Label("restore.action".localized, systemImage: "arrow.down.doc")
                    }
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("task.details.close".localized, action: { dismiss() })
                    .accessibilityIdentifier("sheet.close")
            }
        }
        .sheet(isPresented: $showingEdit) {
            NavigationStack {
                BackupView(editingTask: task)
            }
        }
        .sheet(isPresented: $showingRestore) {
            RestoreBrowserView(task: task)
        }
        .onAppear {
            loadHistories()
        }
    }
    
    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(BF.monoSmall)
            .textCase(nil)
    }

    private func loadHistories() {
        guard task.isLiveInContext else {
            histories = []
            isLoading = false
            return
        }
        let descriptor = FetchDescriptor<BackupHistory>(
            sortBy: [SortDescriptor(\BackupHistory.timestamp, order: .reverse)]
        )
        
        do {
            let all = try modelContext.fetch(descriptor)
            histories = all.filter { $0.belongs(to: task) }
        } catch {
            debugLog("Histories yükleme hatası: \(error)")
        }
        isLoading = false
    }
    
    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        if minutes > 0 {
            return "\(minutes)\("task.details.minutes_short".localized)\(seconds)\("task.details.seconds_short".localized)"
        } else {
            return "\(seconds)\("task.details.seconds_short".localized)"
        }
    }
}

extension BackupFrequency {
    var displayText: String {
        switch self {
        case .manual:
            return "task.details.manual".localized
        case .daily(let time):
            return "task.details.daily_prefix".localized + String(format: "%02d:%02d", time.hour, time.minute)
        case .weekly(let day, let time):
            let dayNames = [
                "day.names.sunday".localized,
                "day.names.monday".localized,
                "day.names.tuesday".localized,
                "day.names.wednesday".localized,
                "day.names.thursday".localized,
                "day.names.friday".localized,
                "day.names.saturday".localized
            ]
            let dayName = (day >= 1 && day <= 7) ? dayNames[day - 1] : ""
            return "task.details.weekly_prefix".localized + dayName + " " + String(format: "%02d:%02d", time.hour, time.minute)
        case .monthly(let day, let time):
            return "task.details.monthly_format".localized(with: day, String(format: "%02d:%02d", time.hour, time.minute))
        case .intervalHours(let hours):
            return "task.details.interval_hours_format".localized(with: hours)
        }
    }
}
