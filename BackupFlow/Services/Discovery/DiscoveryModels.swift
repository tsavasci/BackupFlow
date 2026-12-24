import Foundation

nonisolated enum DiscoveryConfidence: Int, Comparable, Sendable, Hashable {
    case portOpenOnly = 1
    case probeVerified = 2
    case bonjour = 3

    static func < (lhs: DiscoveryConfidence, rhs: DiscoveryConfidence) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

nonisolated enum DiscoveryTLSTrustStatus: Int, Comparable, Sendable, Hashable {
    case notApplicable = 0
    case trusted = 1
    case pinnedTOFU = 2
    case untrustedSelfSigned = 3
    case certificateMismatch = 4

    static func < (lhs: DiscoveryTLSTrustStatus, rhs: DiscoveryTLSTrustStatus) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    init(probeInspection: WebDAVProbeTLSInspection) {
        switch probeInspection {
        case .trustedCA:
            self = .trusted
        case .pinnedTOFU:
            self = .pinnedTOFU
        case .untrustedSelfSigned:
            self = .untrustedSelfSigned
        case .certificateMismatch:
            self = .certificateMismatch
        }
    }
}

nonisolated struct DiscoveredEndpoint: Identifiable, Hashable, Sendable {
    let id: String
    let target: BackupTarget
    let host: String
    let port: Int
    let usesHTTPS: Bool
    let webdavPath: String
    let confidence: DiscoveryConfidence
    let isProbableSFTP: Bool
    let tlsStatus: DiscoveryTLSTrustStatus
    let bonjourServiceType: String?
    let preservesHostname: Bool

    init(
        id: String,
        target: BackupTarget,
        host: String,
        port: Int,
        usesHTTPS: Bool,
        webdavPath: String = "/",
        confidence: DiscoveryConfidence,
        isProbableSFTP: Bool = false,
        tlsStatus: DiscoveryTLSTrustStatus = .notApplicable,
        bonjourServiceType: String? = nil,
        preservesHostname: Bool = false
    ) {
        self.id = id
        self.target = target
        self.host = host
        self.port = port
        self.usesHTTPS = usesHTTPS
        self.webdavPath = Self.normalizeWebDAVPath(webdavPath)
        self.confidence = confidence
        self.isProbableSFTP = isProbableSFTP
        self.tlsStatus = tlsStatus
        self.bonjourServiceType = bonjourServiceType
        self.preservesHostname = preservesHostname
    }

    static func normalizeWebDAVPath(_ raw: String?) -> String {
        guard let raw else { return "/" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return "/" }

        let segments = trimmed
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { $0 != "." && $0 != ".." }

        guard !segments.isEmpty else { return "/" }
        return "/" + segments.joined(separator: "/")
    }
}

nonisolated struct DiscoveredHost: Identifiable, Hashable, Sendable {
    let id: String
    let ipAddress: String?
    let hostname: String?
    let displayName: String
    let endpoints: [DiscoveredEndpoint]

    var highestConfidence: DiscoveryConfidence {
        endpoints.map(\.confidence).max() ?? .portOpenOnly
    }

    func visibleEndpoints(includeUnverified: Bool) -> [DiscoveredEndpoint] {
        if includeUnverified {
            return endpoints
        }
        return endpoints.filter { $0.confidence >= .probeVerified }
    }
}

nonisolated struct LANInterfaceSnapshot: Sendable, Equatable {
    let name: String
    let ipv4: String
    let netmask: String
    let isUp: Bool
    let isLoopback: Bool
    let hasRoutableTunnelAddress: Bool?

    init(
        name: String,
        ipv4: String,
        netmask: String,
        isUp: Bool,
        isLoopback: Bool,
        hasRoutableTunnelAddress: Bool? = nil
    ) {
        self.name = name
        self.ipv4 = ipv4
        self.netmask = netmask
        self.isUp = isUp
        self.isLoopback = isLoopback
        self.hasRoutableTunnelAddress = hasRoutableTunnelAddress
    }
}

nonisolated struct LANNetworkState: Sendable, Equatable {
    let localIPv4: String?
    let subnetHosts: [String]
    let hasWiFiOrEthernet: Bool
    let isVPNActive: Bool
}
