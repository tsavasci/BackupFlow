import Foundation
import Network
import Observation

/// Hybrid LAN server discovery orchestrator combining Bonjour (mDNS / DNS-SD)
/// with a two-stage `/24` active TCP port sweep and FTP / SSH / WebDAV protocol verification.
@MainActor
@Observable
final class LocalServerDiscoveryService {
    // Temporary compatibility model removed in Task 6 once LocalServerDiscoverySheet migrates to DiscoveredHost.
    struct DiscoveredServer: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let serviceType: String
        let domain: String
        let target: BackupTarget
        let defaultPort: Int
        let usesHTTPS: Bool
    }

    static let supportedServiceTypes = BonjourDiscoveryScanner.supportedServiceTypes

    private(set) var hosts: [DiscoveredHost] = []
    private(set) var isScanning = false
    private(set) var activeScanProgress: Double = 0
    private(set) var permissionDenied = false
    private(set) var hasWiFiOrEthernet = true
    private(set) var isVPNActive = false
    private(set) var lastErrorMessage: String?

    var discoveredServers: [DiscoveredServer] { [] }

    private let networkInspector: @Sendable () -> LANNetworkState
    private let sweeper: TCPPortSweeper
    private let verifier: ProtocolProbeVerifier
    private let enableBonjour: Bool
    private let bonjourScanner = BonjourDiscoveryScanner()
    private var scanGeneration: UInt64 = 0
    private var activeScanTask: Task<Void, Never>?

    init(
        networkInspector: @escaping @Sendable () -> LANNetworkState = { LANInterfaceInspector.currentNetworkState() },
        sweeper: TCPPortSweeper = TCPPortSweeper(),
        verifier: ProtocolProbeVerifier = ProtocolProbeVerifier(),
        enableBonjour: Bool = true
    ) {
        self.networkInspector = networkInspector
        self.sweeper = sweeper
        self.verifier = verifier
        self.enableBonjour = enableBonjour
    }

    nonisolated static func targetInfo(for serviceType: String) -> (target: BackupTarget, defaultPort: Int, usesHTTPS: Bool) {
        switch serviceType {
        case "_ftp._tcp":
            return (.ftp, 21, false)
        case "_sftp-ssh._tcp", "_ssh._tcp":
            return (.sftp, 22, false)
        case "_webdavs._tcp":
            return (.webdav, 443, true)
        case "_webdav._tcp":
            return (.webdav, 80, false)
        default:
            return (.ftp, 21, false)
        }
    }

    nonisolated static func isProbableSFTPBonjourType(_ serviceType: String) -> Bool {
        serviceType == "_ssh._tcp"
    }

    nonisolated static func fallbackHostName(for serviceName: String) -> String {
        let cleaned = serviceName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
        if cleaned.isEmpty { return "nas.local" }
        return cleaned.hasSuffix(".local") ? cleaned : "\(cleaned).local"
    }

    func visibleHosts(includeUnverified: Bool) -> [DiscoveredHost] {
        if includeUnverified {
            return hosts.filter { !$0.endpoints.isEmpty }
        }
        return hosts.filter { !$0.visibleEndpoints(includeUnverified: false).isEmpty }
    }

    var hiddenUnverifiedHostCount: Int {
        hosts.filter {
            $0.visibleEndpoints(includeUnverified: false).isEmpty && !$0.endpoints.isEmpty
        }.count
    }

    func startDiscovery() {
        stopDiscovery()

        hosts = []
        activeScanProgress = 0
        permissionDenied = false
        lastErrorMessage = nil

        let lanState = networkInspector()
        hasWiFiOrEthernet = lanState.hasWiFiOrEthernet
        isVPNActive = lanState.isVPNActive

        scanGeneration &+= 1
        let generation = scanGeneration
        let aggregator = DiscoveryAggregator()
        let verifier = self.verifier
        let sweeper = self.sweeper

        if enableBonjour {
            bonjourScanner.start(
                verifier: verifier,
                onUpsert: { [weak self] raw, tlsStatus in
                    guard let self, self.scanGeneration == generation else { return }
                    let info = Self.targetInfo(for: raw.serviceType)
                    let hostAddress = raw.resolvedIPv4 ?? raw.resolvedHost ?? Self.fallbackHostName(for: raw.name)
                    let port = raw.resolvedPort ?? info.defaultPort
                    let endpoint = DiscoveredEndpoint(
                        id: "\(raw.id)|\(port)",
                        target: info.target,
                        host: hostAddress,
                        port: port,
                        usesHTTPS: info.usesHTTPS,
                        webdavPath: raw.webdavPath,
                        confidence: .bonjour,
                        isProbableSFTP: Self.isProbableSFTPBonjourType(raw.serviceType),
                        tlsStatus: tlsStatus,
                        bonjourServiceType: raw.serviceType
                    )
                    Task { @MainActor [weak self] in
                        let updated = await aggregator.upsertBonjour(
                            serviceID: raw.id,
                            displayName: raw.name,
                            hostname: Self.fallbackHostName(for: raw.name),
                            resolvedIPv4: raw.resolvedIPv4,
                            endpoint: endpoint
                        )
                        guard let self, self.scanGeneration == generation else { return }
                        self.hosts = updated
                    }
                },
                onRemove: { [weak self] serviceID in
                    Task { @MainActor [weak self] in
                        let updated = await aggregator.removeBonjour(serviceID: serviceID)
                        guard let self, self.scanGeneration == generation else { return }
                        self.hosts = updated
                    }
                },
                onPermissionDenied: { [weak self] in
                    guard let self, self.scanGeneration == generation else { return }
                    self.handlePermissionDenied()
                },
                onError: { [weak self] message in
                    guard let self, self.scanGeneration == generation else { return }
                    self.lastErrorMessage = message
                }
            )
        }

        guard lanState.hasWiFiOrEthernet, !lanState.subnetHosts.isEmpty else {
            isScanning = false
            activeScanProgress = 0
            return
        }

        isScanning = true
        let subnetHosts = lanState.subnetHosts

        activeScanTask = Task { [weak self] in
            guard !Task.isCancelled else { return }

            let (openStream, openContinuation) = AsyncStream<(String, Int)>.makeStream()

            await withTaskGroup(of: Void.self) { outerGroup in
                // Producer: Stage 1 fast TCP sweep
                outerGroup.addTask {
                    await sweeper.sweep(
                        hosts: subnetHosts,
                        onProgress: { completed, total in
                            let ratio = total > 0 ? min(0.98, Double(completed) / Double(total)) : 1.0
                            await MainActor.run { [weak self] in
                                guard let self, self.scanGeneration == generation else { return }
                                self.activeScanProgress = ratio
                            }
                        },
                        onOpenPort: { ip, port in
                            openContinuation.yield((ip, port))
                        },
                        onPermissionDenied: {
                            await MainActor.run { [weak self] in
                                guard let self, self.scanGeneration == generation else { return }
                                self.handlePermissionDenied()
                            }
                        }
                    )
                    openContinuation.finish()
                }

                // Consumer: Stage 2 bounded (16 concurrent) protocol probe verifiers
                outerGroup.addTask {
                    await withTaskGroup(of: (String, DiscoveredEndpoint).self) { verifyGroup in
                        var iterator = openStream.makeAsyncIterator()
                        var inFlight = 0
                        let maxVerifyConcurrency = 16

                        while inFlight < maxVerifyConcurrency, let (ip, port) = await iterator.next() {
                            if Task.isCancelled { break }
                            inFlight += 1
                            verifyGroup.addTask {
                                let verified = await verifier.verify(ip: ip, port: port)
                                return (ip, verified)
                            }
                        }

                        while let (ip, endpoint) = await verifyGroup.next() {
                            inFlight -= 1
                            if !Task.isCancelled {
                                let snapshot = await aggregator.upsertProbeEndpoint(ipAddress: ip, endpoint: endpoint)
                                await MainActor.run { [weak self] in
                                    guard let self, self.scanGeneration == generation else { return }
                                    self.hosts = snapshot
                                }
                            }
                            if !Task.isCancelled, let (nextIP, nextPort) = await iterator.next() {
                                inFlight += 1
                                verifyGroup.addTask {
                                    let verified = await verifier.verify(ip: nextIP, port: nextPort)
                                    return (nextIP, verified)
                                }
                            }
                        }
                    }
                }
            }

            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.scanGeneration == generation else { return }
                self.activeScanProgress = 1.0
                self.isScanning = false
            }
        }
    }

    func stopDiscovery() {
        activeScanTask?.cancel()
        activeScanTask = nil
        bonjourScanner.stop()
        isScanning = false
    }

    func resolve(_ server: DiscoveredServer) async -> (host: String, port: Int) {
        let resolved = await BonjourDiscoveryScanner.resolveEndpoint(
            name: server.name,
            type: server.serviceType,
            domain: server.domain,
            defaultPort: server.defaultPort,
            timeout: 2.5
        )
        return (host: resolved.ipv4 ?? resolved.host, port: resolved.port)
    }

    private func handlePermissionDenied() {
        permissionDenied = true
        activeScanTask?.cancel()
        activeScanTask = nil
        isScanning = false
    }
}
