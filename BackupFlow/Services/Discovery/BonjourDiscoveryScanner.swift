import Foundation
import Network

nonisolated struct BonjourRawService: Sendable, Equatable {
    let id: String
    let name: String
    let serviceType: String
    let domain: String
    let webdavPath: String
    let resolvedHost: String?
    let resolvedIPv4: String?
    let resolvedPort: Int?
}

@MainActor
final class BonjourDiscoveryScanner {
    static let supportedServiceTypes = [
        "_ftp._tcp",
        "_sftp-ssh._tcp",
        "_ssh._tcp",
        "_webdav._tcp",
        "_webdavs._tcp"
    ]

    private var browsers: [String: NWBrowser] = [:]
    private var knownIDsByType: [String: Set<String>] = [:]
    private var resolutionTasks: [String: Task<Void, Never>] = [:]

    func start(
        verifier: ProtocolProbeVerifier,
        onUpsert: @escaping @MainActor (BonjourRawService, DiscoveryTLSTrustStatus) -> Void,
        onRemove: @escaping @MainActor (String) -> Void,
        onPermissionDenied: @escaping @MainActor () -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        stop()

        for serviceType in Self.supportedServiceTypes {
            let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: serviceType, domain: nil)
            let parameters = NWParameters()
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: descriptor, using: parameters)

            browser.stateUpdateHandler = { state in
                Task { @MainActor in
                    switch state {
                    case .waiting(let error):
                        if TCPPortSweeper.isLocalNetworkPolicyDenied(error) {
                            onPermissionDenied()
                        }
                    case .failed(let error):
                        if TCPPortSweeper.isLocalNetworkPolicyDenied(error) {
                            onPermissionDenied()
                        } else {
                            onError(error.localizedDescription)
                        }
                    default:
                        break
                    }
                }
            }

            browser.browseResultsChangedHandler = { [weak self] results, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    var currentIDs = Set<String>()

                    for result in results {
                        guard case .service(let name, let type, let domain, _) = result.endpoint else {
                            continue
                        }
                        let serviceID = "\(serviceType)|\(name)|\(domain)"
                        currentIDs.insert(serviceID)

                        var rawPath: String?
                        if case .bonjour(let txtRecord) = result.metadata {
                            let pathValue: String? = txtRecord["path"]
                            rawPath = pathValue
                        }
                        let normalizedPath = DiscoveredEndpoint.normalizeWebDAVPath(rawPath)

                        let previousIDs = self.knownIDsByType[serviceType] ?? []
                        if !previousIDs.contains(serviceID) {
                            let initial = BonjourRawService(
                                id: serviceID,
                                name: name,
                                serviceType: serviceType,
                                domain: domain,
                                webdavPath: normalizedPath,
                                resolvedHost: nil,
                                resolvedIPv4: nil,
                                resolvedPort: nil
                            )
                            onUpsert(initial, .notApplicable)

                            self.resolutionTasks[serviceID]?.cancel()
                            self.resolutionTasks[serviceID] = Task { [weak self] in
                                let resolved = await Self.resolveEndpoint(
                                    name: name,
                                    type: type,
                                    domain: domain,
                                    defaultPort: LocalServerDiscoveryService.targetInfo(for: serviceType).defaultPort,
                                    timeout: 2.5
                                )
                                guard !Task.isCancelled else { return }

                                var tlsStatus: DiscoveryTLSTrustStatus = .notApplicable
                                if serviceType == "_webdavs._tcp" {
                                    tlsStatus = await verifier.checkWebDAVTLSOnly(
                                        host: resolved.ipv4 ?? resolved.host,
                                        port: resolved.port,
                                        path: normalizedPath
                                    )
                                }
                                guard !Task.isCancelled else { return }

                                await MainActor.run {
                                    guard self != nil else { return }
                                    let updated = BonjourRawService(
                                        id: serviceID,
                                        name: name,
                                        serviceType: serviceType,
                                        domain: domain,
                                        webdavPath: normalizedPath,
                                        resolvedHost: resolved.host,
                                        resolvedIPv4: resolved.ipv4,
                                        resolvedPort: resolved.port
                                    )
                                    onUpsert(updated, tlsStatus)
                                }
                            }
                        }
                    }

                    let previous = self.knownIDsByType[serviceType] ?? []
                    for removedID in previous.subtracting(currentIDs) {
                        self.resolutionTasks[removedID]?.cancel()
                        self.resolutionTasks.removeValue(forKey: removedID)
                        onRemove(removedID)
                    }
                    self.knownIDsByType[serviceType] = currentIDs
                }
            }

            browsers[serviceType] = browser
            browser.start(queue: .main)
        }
    }

    func stop() {
        for task in resolutionTasks.values {
            task.cancel()
        }
        resolutionTasks.removeAll()
        for browser in browsers.values {
            browser.cancel()
        }
        browsers.removeAll()
        knownIDsByType.removeAll()
    }

    nonisolated static func resolveEndpoint(
        name: String,
        type: String,
        domain: String,
        defaultPort: Int,
        timeout: TimeInterval
    ) async -> (host: String, ipv4: String?, port: Int) {
        let fallbackHost = LocalServerDiscoveryService.fallbackHostName(for: name)
        let fallback = (host: fallbackHost, ipv4: Optional<String>.none, port: defaultPort)

        let endpoint = NWEndpoint.service(name: name, type: type, domain: domain, interface: nil)
        let parameters = NWParameters.tcp
        if let ipOptions = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }
        let connection = NWConnection(to: endpoint, using: parameters)
        let queue = DispatchQueue(label: "com.backupflow.discovery.bonjour.resolve")

        nonisolated final class ResolveGate: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false

            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return false }
                resumed = true
                return true
            }
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let gate = ResolveGate()

                @Sendable func finish(_ value: (host: String, ipv4: String?, port: Int)) {
                    guard gate.claim() else { return }
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    continuation.resume(returning: value)
                }

                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                            let cleaned = "\(host)"
                                .split(separator: "%", maxSplits: 1)
                                .first
                                .map(String.init) ?? fallbackHost
                            let ipv4 = Self.isIPv4Literal(cleaned) ? cleaned : nil
                            finish((host: cleaned, ipv4: ipv4, port: Int(port.rawValue)))
                        } else {
                            finish(fallback)
                        }
                    case .failed, .cancelled:
                        finish(fallback)
                    default:
                        break
                    }
                }

                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    finish(fallback)
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private nonisolated static func isIPv4Literal(_ value: String) -> Bool {
        var addr = in_addr()
        return inet_pton(AF_INET, value, &addr) == 1
    }
}
