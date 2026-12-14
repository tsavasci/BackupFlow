import Foundation

actor DiscoveryAggregator {
    private struct BonjourRecord {
        let serviceID: String
        let displayName: String
        let hostname: String?
        let resolvedIPv4: String?
        let endpoint: DiscoveredEndpoint
    }

    private struct ProbeKey: Hashable {
        let ipAddress: String
        let target: BackupTarget
        let port: Int
    }

    private var bonjourRecords: [String: BonjourRecord] = [:]
    private var probeRecords: [ProbeKey: DiscoveredEndpoint] = [:]

    init() {}

    func reset() {
        bonjourRecords.removeAll()
        probeRecords.removeAll()
    }

    func upsertBonjour(
        serviceID: String,
        displayName: String,
        hostname: String?,
        resolvedIPv4: String?,
        endpoint: DiscoveredEndpoint
    ) -> [DiscoveredHost] {
        bonjourRecords[serviceID] = BonjourRecord(
            serviceID: serviceID,
            displayName: displayName,
            hostname: hostname,
            resolvedIPv4: resolvedIPv4,
            endpoint: endpoint
        )
        return buildSnapshot()
    }

    func removeBonjour(serviceID: String) -> [DiscoveredHost] {
        bonjourRecords.removeValue(forKey: serviceID)
        return buildSnapshot()
    }

    func upsertProbeEndpoint(
        ipAddress: String,
        endpoint: DiscoveredEndpoint
    ) -> [DiscoveredHost] {
        let key = ProbeKey(ipAddress: ipAddress, target: endpoint.target, port: endpoint.port)
        probeRecords[key] = endpoint
        return buildSnapshot()
    }

    func snapshot() -> [DiscoveredHost] {
        buildSnapshot()
    }

    private func buildSnapshot() -> [DiscoveredHost] {
        struct HostAccumulator {
            var key: String
            var ipAddress: String?
            var hostname: String?
            var friendlyName: String?
            var endpointsByPortKey: [String: DiscoveredEndpoint] = [:]
        }

        var groups: [String: HostAccumulator] = [:]

        for record in bonjourRecords.values {
            let groupKey: String
            if let ip = record.resolvedIPv4, !ip.isEmpty {
                groupKey = ip
            } else {
                let fallback = (record.hostname ?? record.displayName)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                groupKey = "bonjour:\(fallback)"
            }

            var acc = groups[groupKey] ?? HostAccumulator(key: groupKey)
            if let ip = record.resolvedIPv4, !ip.isEmpty {
                acc.ipAddress = ip
            }
            if let host = record.hostname, !host.isEmpty, acc.hostname == nil {
                acc.hostname = host
            }
            let trimmedName = record.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedName.isEmpty, acc.friendlyName == nil {
                acc.friendlyName = trimmedName
            }

            let portKey = "\(record.endpoint.target.rawValue)|\(record.endpoint.port)"
            if let existing = acc.endpointsByPortKey[portKey] {
                acc.endpointsByPortKey[portKey] = Self.mergeEndpoints(existing, record.endpoint, preferredIPv4: acc.ipAddress)
            } else {
                acc.endpointsByPortKey[portKey] = Self.withPreferredHost(record.endpoint, ipv4: acc.ipAddress)
            }
            groups[groupKey] = acc
        }

        for (probeKey, endpoint) in probeRecords {
            let groupKey = probeKey.ipAddress
            var acc = groups[groupKey] ?? HostAccumulator(key: groupKey)
            acc.ipAddress = probeKey.ipAddress

            let portKey = "\(endpoint.target.rawValue)|\(endpoint.port)"
            if let existing = acc.endpointsByPortKey[portKey] {
                acc.endpointsByPortKey[portKey] = Self.mergeEndpoints(existing, endpoint, preferredIPv4: probeKey.ipAddress)
            } else {
                acc.endpointsByPortKey[portKey] = Self.withPreferredHost(endpoint, ipv4: probeKey.ipAddress)
            }
            groups[groupKey] = acc
        }

        let hosts: [DiscoveredHost] = groups.values.map { acc in
            let sortedEndpoints = acc.endpointsByPortKey.values.sorted { lhs, rhs in
                if lhs.confidence != rhs.confidence {
                    return lhs.confidence > rhs.confidence
                }
                if lhs.target.rawValue != rhs.target.rawValue {
                    return lhs.target.rawValue < rhs.target.rawValue
                }
                return lhs.port < rhs.port
            }
            let display = acc.friendlyName ?? acc.ipAddress ?? acc.hostname ?? acc.key
            return DiscoveredHost(
                id: acc.key,
                ipAddress: acc.ipAddress,
                hostname: acc.hostname,
                displayName: display,
                endpoints: sortedEndpoints
            )
        }

        return hosts.sorted { lhs, rhs in
            if lhs.highestConfidence != rhs.highestConfidence {
                return lhs.highestConfidence > rhs.highestConfidence
            }
            let lhsSortKey = lhs.ipAddress ?? lhs.displayName
            let rhsSortKey = rhs.ipAddress ?? rhs.displayName
            return lhsSortKey.localizedStandardCompare(rhsSortKey) == .orderedAscending
        }
    }

    private static func withPreferredHost(_ endpoint: DiscoveredEndpoint, ipv4: String?) -> DiscoveredEndpoint {
        guard let ipv4, !ipv4.isEmpty, endpoint.host != ipv4 else {
            return endpoint
        }
        return DiscoveredEndpoint(
            id: "\(ipv4)|\(endpoint.target.rawValue)|\(endpoint.port)",
            target: endpoint.target,
            host: ipv4,
            port: endpoint.port,
            usesHTTPS: endpoint.usesHTTPS,
            webdavPath: endpoint.webdavPath,
            confidence: endpoint.confidence,
            isProbableSFTP: endpoint.isProbableSFTP,
            tlsStatus: endpoint.tlsStatus,
            bonjourServiceType: endpoint.bonjourServiceType
        )
    }

    private static func mergeEndpoints(
        _ a: DiscoveredEndpoint,
        _ b: DiscoveredEndpoint,
        preferredIPv4: String?
    ) -> DiscoveredEndpoint {
        let host = (preferredIPv4?.isEmpty == false ? preferredIPv4! : a.host)
        let confidence = max(a.confidence, b.confidence)
        let usesHTTPS = a.usesHTTPS || b.usesHTTPS
        let webdavPath: String = {
            if a.webdavPath != "/" { return a.webdavPath }
            if b.webdavPath != "/" { return b.webdavPath }
            return "/"
        }()
        // If either source explicitly confirms SFTP (e.g. _sftp-ssh._tcp), clear the probable flag.
        let isProbableSFTP = (a.target == .sftp) ? (a.isProbableSFTP && b.isProbableSFTP) : false
        let tlsStatus = max(a.tlsStatus, b.tlsStatus)
        let bonjourType: String? = {
            if a.bonjourServiceType == "_sftp-ssh._tcp" || b.bonjourServiceType == "_sftp-ssh._tcp" {
                return "_sftp-ssh._tcp"
            }
            return a.bonjourServiceType ?? b.bonjourServiceType
        }()

        return DiscoveredEndpoint(
            id: "\(host)|\(a.target.rawValue)|\(a.port)",
            target: a.target,
            host: host,
            port: a.port,
            usesHTTPS: usesHTTPS,
            webdavPath: webdavPath,
            confidence: confidence,
            isProbableSFTP: isProbableSFTP,
            tlsStatus: tlsStatus,
            bonjourServiceType: bonjourType
        )
    }
}
