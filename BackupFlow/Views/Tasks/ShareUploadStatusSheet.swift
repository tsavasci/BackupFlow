import SwiftData
import SwiftUI

struct ShareUploadStatusSheet: View {
    @Bindable var coordinator: ShareUploadCoordinator
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Spacer(minLength: 16)

                statusIcon

                VStack(spacing: 6) {
                    Text(statusTitle)
                        .font(.headline)
                        .multilineTextAlignment(.center)

                    if !coordinator.activeTargetName.isEmpty {
                        Text(coordinator.activeTargetName)
                            .font(BF.mono)
                            .foregroundStyle(BF.accent)
                    }
                }

                if coordinator.isUploading {
                    VStack(spacing: 10) {
                        ProgressView(value: coordinator.overallProgress)
                            .tint(BF.accent)

                        HStack {
                            Text(coordinator.currentFileName)
                                .font(BF.monoSmall)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if coordinator.totalItems > 0 {
                                Text("\(coordinator.completedItems) / \(coordinator.totalItems)")
                                    .font(BF.monoSmall)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(16)
                    .background(BF.surface)
                    .clipShape(RoundedRectangle(cornerRadius: BF.radius))
                    .padding(.horizontal, 24)
                } else if let error = coordinator.lastErrorMessage {
                    VStack(spacing: 12) {
                        Text(error)
                            .font(BF.monoSmall)
                            .foregroundStyle(BF.fail)
                            .multilineTextAlignment(.center)
                            .padding(14)
                            .frame(maxWidth: .infinity)
                            .background(BF.surface)
                            .clipShape(RoundedRectangle(cornerRadius: BF.radius))

                        if !ShareInboxStore.loadPendingBatches().isEmpty {
                            Button {
                                if let container = BackupScheduler.sharedModelContainer {
                                    Task {
                                        _ = await coordinator.processPendingBatches(in: container, userInitiated: true)
                                    }
                                }
                            } label: {
                                Label("share.status.retry".localized, systemImage: "arrow.clockwise")
                                    .fontWeight(.semibold)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(.horizontal, 24)
                } else if let summary = coordinator.lastSuccessSummary {
                    Text(summary)
                        .font(BF.mono)
                        .monospacedDigit()
                        .foregroundStyle(BF.ok)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(BF.bg)
            .navigationTitle("share.status.title".localized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("task.details.close".localized) {
                        coordinator.isPresentingStatusSheet = false
                    }
                }
            }
        }
        .tint(BF.accent)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium])
    }

    @ViewBuilder
    private var statusIcon: some View {
        if coordinator.isUploading {
            Image(systemName: "arrow.up.doc.fill")
                .font(.system(size: 42))
                .foregroundStyle(BF.accent)
        } else if coordinator.lastErrorMessage != nil {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 42))
                .foregroundStyle(BF.fail)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(BF.ok)
        }
    }

    private var statusTitle: String {
        if coordinator.isWaitingForActiveBackup {
            return "share.status.waiting_active_backup".localized
        }
        if coordinator.isUploading {
            return "share.status.uploading".localized
        }
        if coordinator.lastErrorMessage != nil {
            return "share.status.failed".localized
        }
        return "share.status.completed".localized
    }
}
