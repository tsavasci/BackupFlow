import SwiftData
import SwiftUI
import UIKit

struct SavedServerProfile: Identifiable, Hashable {
    let id: String
    let taskID: UUID
    let title: String
    let target: BackupTarget
    let host: String
    let port: Int
    let username: String
    let destinationPath: String
    let sftpAuthMethod: SFTPAuthMethod
    let sftpKeyName: String
    let s3BucketName: String
    let s3Region: String
}

struct LocalServerDiscoverySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Query(sort: \BackupTask.createdAt, order: .reverse) private var queriedTasks: [BackupTask]

    @State private var discovery = LocalServerDiscoveryService()
    @State private var showUnverifiedPorts = false

    let onSelectEndpoint: (DiscoveredEndpoint) -> Void
    let onSelectSavedProfile: (SavedServerProfile) -> Void

    private var savedProfiles: [SavedServerProfile] {
        var seen = Set<String>()
        var profiles: [SavedServerProfile] = []
        for task in queriedTasks where task.isLiveInContext {
            let target: BackupTarget = switch task.backupType {
            case .ftp: .ftp
            case .sftp: .sftp
            case .webdav: .webdav
            case .s3: .s3
            }
            let key = "\(task.backupType.rawValue)|\(task.serverHost)|\(task.serverPort)|\(task.serverUsername)|\(task.s3BucketName ?? "")"
            guard !task.serverHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(key).inserted else { continue }
            profiles.append(
                SavedServerProfile(
                    id: key,
                    taskID: task.id,
                    title: task.displayName.isEmpty ? task.serverHost : task.displayName,
                    target: target,
                    host: task.serverHost,
                    port: task.serverPort,
                    username: task.serverUsername,
                    destinationPath: task.destinationPath,
                    sftpAuthMethod: task.sftpAuthMethod,
                    sftpKeyName: task.sftpKeyName ?? "",
                    s3BucketName: task.s3BucketName ?? "",
                    s3Region: task.s3Region ?? "auto"
                )
            )
        }
        return profiles
    }

    private var visibleHosts: [DiscoveredHost] {
        discovery.visibleHosts(includeUnverified: showUnverifiedPorts)
    }

    private var hasStatusBanner: Bool {
        discovery.permissionDenied || !discovery.hasWiFiOrEthernet || discovery.isVPNActive
    }

    var body: some View {
        NavigationStack {
            List {
                if hasStatusBanner {
                    statusBannersSection
                }

                Section {
                    if visibleHosts.isEmpty {
                        if discovery.isScanning {
                            HStack(spacing: 12) {
                                ProgressView()
                                Text("backup.discovery.searching".localized)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 6)
                        } else {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("backup.discovery.empty".localized, systemImage: "network.slash")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 6)
                        }
                    } else {
                        ForEach(visibleHosts) { host in
                            hostRow(for: host)
                        }
                    }

                    if discovery.hiddenUnverifiedHostCount > 0 || showUnverifiedPorts {
                        Toggle(
                            isOn: reduceMotion
                                ? $showUnverifiedPorts
                                : $showUnverifiedPorts.animation(DesignSystem.Animation.swift)
                        ) {
                            Text("backup.discovery.show_all_ports".localized(with: discovery.hiddenUnverifiedHostCount))
                                .font(.footnote)
                                .monospacedDigit()
                        }
                    }

                    if let error = discovery.lastErrorMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(DesignSystem.Colors.error)
                    }
                } header: {
                    HStack {
                        Text("backup.discovery.local_devices".localized)
                        Spacer()
                        if discovery.isScanning {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text(
                                    String(
                                        format: "backup.discovery.scanning_progress".localized,
                                        Int((discovery.activeScanProgress * 100).rounded())
                                    )
                                )
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text("backup.discovery.footer".localized)
                }

                if !savedProfiles.isEmpty {
                    Section("backup.discovery.saved_profiles".localized) {
                        ForEach(savedProfiles) { profile in
                            Button {
                                onSelectSavedProfile(profile)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: profile.target.iconName)
                                        .foregroundStyle(Color.secondary)
                                        .frame(width: 24)
                                        .accessibilityHidden(true)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(profile.title)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text("\(profile.target.rawValue) • \(profile.host):\(profile.port)")
                                            .font(.caption)
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    Image(systemName: "arrow.down.doc")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("backup.discovery.title".localized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("task.details.close".localized) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        discovery.startDiscovery()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .accessibilityHidden(true)
                    }
                }
            }
            .onAppear {
                discovery.startDiscovery()
            }
            .onDisappear {
                discovery.stopDiscovery()
            }
        }
    }

    @ViewBuilder
    private var statusBannersSection: some View {
        Section {
            if discovery.permissionDenied {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .foregroundStyle(DesignSystem.Colors.error)
                            .accessibilityHidden(true)
                        Text("backup.discovery.permission_denied".localized)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                    }
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("backup.discovery.open_settings".localized, systemImage: "gear")
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.vertical, 4)
            }

            if !discovery.hasWiFiOrEthernet {
                HStack(spacing: 10) {
                    Image(systemName: "wifi.slash")
                        .foregroundStyle(DesignSystem.Colors.warning)
                        .accessibilityHidden(true)
                    Text("backup.discovery.no_wifi".localized)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                }
                .padding(.vertical, 4)
            } else if discovery.isVPNActive {
                HStack(spacing: 10) {
                    Image(systemName: "network.badge.shield.half.filled")
                        .foregroundStyle(DesignSystem.Colors.warning)
                        .accessibilityHidden(true)
                    Text("backup.discovery.vpn_active".localized)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                }
                .padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder
    private func hostRow(for host: DiscoveredHost) -> some View {
        let endpoints = host.visibleEndpoints(includeUnverified: showUnverifiedPorts)
        if endpoints.count == 1, let single = endpoints.first {
            Button {
                selectEndpoint(single)
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    hostTitleHeader(for: host)
                    endpointBadgeContent(for: single)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                hostTitleHeader(for: host)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(endpoints) { endpoint in
                        Button {
                            selectEndpoint(endpoint)
                        } label: {
                            endpointBadgeContent(for: endpoint)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func hostTitleHeader(for host: DiscoveredHost) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(host.displayName)
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)

            Spacer()

            if let ip = host.ipAddress, ip != host.displayName {
                Text(ip)
                    .font(.caption.monospaced())
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else if let hostname = host.hostname, hostname != host.displayName {
                Text(hostname)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func endpointBadgeContent(for endpoint: DiscoveredEndpoint) -> some View {
        let color = protocolColor(for: endpoint.target)
        ViewThatFits(in: .horizontal) {
            // Single-line compact layout when label + capsules fit without truncation
            HStack(spacing: 8) {
                Image(systemName: endpoint.target.iconName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(color)
                    .frame(width: 18)
                    .accessibilityHidden(true)

                Text(endpointPrimaryLabel(for: endpoint))
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 4)

                endpointStatusCapsules(for: endpoint)
                    .fixedSize(horizontal: true, vertical: false)

                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }

            // Two-line wrapped layout when subpath + verification/TLS capsules exceed narrow portrait width
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: endpoint.target.iconName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(color)
                        .frame(width: 18)
                        .accessibilityHidden(true)

                    Text(endpointPrimaryLabel(for: endpoint))
                        .font(.footnote.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }

                HStack(spacing: 6) {
                    endpointStatusCapsules(for: endpoint)
                }
                .padding(.leading, 26)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.small, style: .continuous)
                .fill(color.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.small, style: .continuous)
                .strokeBorder(color.opacity(0.28), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func endpointStatusCapsules(for endpoint: DiscoveredEndpoint) -> some View {
        HStack(spacing: 6) {
            confidenceBadge(for: endpoint)

            if endpoint.tlsStatus == .untrustedSelfSigned {
                statusCapsule(
                    icon: "exclamationmark.triangle.fill",
                    text: "backup.discovery.untrusted_cert".localized,
                    color: DesignSystem.Colors.warning
                )
            } else if endpoint.tlsStatus == .certificateMismatch {
                statusCapsule(
                    icon: "xmark.shield.fill",
                    text: "backup.discovery.cert_mismatch".localized,
                    color: DesignSystem.Colors.error
                )
            }
        }
    }

    private func endpointPrimaryLabel(for endpoint: DiscoveredEndpoint) -> String {
        let protocolName: String = switch endpoint.target {
        case .ftp:
            "FTP"
        case .sftp:
            endpoint.isProbableSFTP ? "backup.discovery.probable_sftp".localized : "SFTP"
        case .webdav:
            endpoint.usesHTTPS ? "WebDAVS" : "WebDAV"
        case .s3:
            "S3"
        }

        let pathSuffix = (endpoint.target == .webdav && endpoint.webdavPath != "/") ? endpoint.webdavPath : ""
        if endpoint.preservesHostname {
            return "\(protocolName) :\(endpoint.port)\(pathSuffix) • \(endpoint.host)"
        }
        return "\(protocolName) :\(endpoint.port)\(pathSuffix)"
    }

    @ViewBuilder
    private func confidenceBadge(for endpoint: DiscoveredEndpoint) -> some View {
        switch endpoint.confidence {
        case .bonjour:
            statusCapsule(
                icon: endpoint.isProbableSFTP ? "dot.radiowaves.left.and.right" : "checkmark.seal.fill",
                text: "backup.discovery.bonjour".localized,
                color: DesignSystem.Colors.success
            )
        case .probeVerified:
            if !endpoint.isProbableSFTP {
                statusCapsule(
                    icon: "checkmark.circle.fill",
                    text: "backup.discovery.verified".localized,
                    color: DesignSystem.Colors.success
                )
            }
        case .portOpenOnly:
            statusCapsule(
                icon: "questionmark.circle",
                text: "backup.discovery.unverified_port".localized,
                color: .secondary
            )
        }
    }

    @ViewBuilder
    private func statusCapsule(icon: String, text: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .accessibilityHidden(true)
            Text(text)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            Capsule(style: .continuous)
                .fill(color.opacity(0.14))
        )
    }

    private func protocolColor(for target: BackupTarget) -> Color {
        switch target {
        case .ftp:
            return DashboardTheme.ftp.primary
        case .sftp:
            return DashboardTheme.sftp.primary
        case .webdav:
            return DashboardTheme.webDAV.primary
        case .s3:
            return DashboardTheme.s3.primary
        }
    }

    private func selectEndpoint(_ endpoint: DiscoveredEndpoint) {
        onSelectEndpoint(endpoint)
        dismiss()
    }
}
