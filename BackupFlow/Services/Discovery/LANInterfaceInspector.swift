import Darwin
import Foundation

nonisolated enum LANInterfaceInspector {
    private static let priorityLastOctets: [UInt32] = [1, 2, 10, 20, 50, 100, 200, 250, 254]
    private static let vpnPrefixes = ["utun", "ipsec", "ppp", "tun", "tap"]
    private static let lanPrefixes = ["en", "bridge"]

    static func currentNetworkState() -> LANNetworkState {
        var firstAddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&firstAddr) == 0, let head = firstAddr else {
            return LANNetworkState(localIPv4: nil, subnetHosts: [], hasWiFiOrEthernet: false, isVPNActive: false)
        }
        defer { freeifaddrs(firstAddr) }

        var snapshots: [LANInterfaceSnapshot] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            let entry = current.pointee
            defer { cursor = entry.ifa_next }

            let flags = Int32(entry.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let name = String(cString: entry.ifa_name)

            guard let addr = entry.ifa_addr else { continue }
            let family = Int32(addr.pointee.sa_family)

            // Detect active VPN tunnel interfaces only when they carry a non-link-local routable IPv4 or IPv6 address
            if isUp && !isLoopback && isVPNInterfaceName(name) && (family == AF_INET || family == AF_INET6) {
                if family == AF_INET6 {
                    if let v6 = ipv6String(from: addr), isRoutableIPv6TunnelAddress(v6) {
                        snapshots.append(
                            LANInterfaceSnapshot(
                                name: name,
                                ipv4: "0.0.0.0",
                                netmask: "255.255.255.255",
                                isUp: true,
                                isLoopback: false,
                                hasRoutableTunnelAddress: true
                            )
                        )
                    }
                    continue
                }
                let ipString = ipv4String(from: addr) ?? "0.0.0.0"
                let maskString = entry.ifa_netmask.flatMap { ipv4String(from: $0) } ?? "255.255.255.255"
                snapshots.append(
                    LANInterfaceSnapshot(
                        name: name,
                        ipv4: ipString,
                        netmask: maskString,
                        isUp: true,
                        isLoopback: false
                    )
                )
                continue
            }

            guard family == AF_INET,
                  let ipString = ipv4String(from: addr),
                  let maskPtr = entry.ifa_netmask,
                  let maskString = ipv4String(from: maskPtr) else {
                continue
            }

            snapshots.append(
                LANInterfaceSnapshot(
                    name: name,
                    ipv4: ipString,
                    netmask: maskString,
                    isUp: isUp,
                    isLoopback: isLoopback
                )
            )
        }

        return analyze(interfaces: snapshots)
    }

    static func analyze(interfaces: [LANInterfaceSnapshot]) -> LANNetworkState {
        let activeNonLoopback = interfaces.filter { $0.isUp && !$0.isLoopback }
        let isVPNActive = activeNonLoopback.contains { isActiveRoutableVPN($0) }

        // Prefer en0 first, then other en*/bridge* interfaces carrying private RFC 1918 IPv4
        let lanCandidates = activeNonLoopback
            .filter { isLANInterfaceName($0.name) }
            .sorted { lhs, rhs in
                if lhs.name == "en0" { return true }
                if rhs.name == "en0" { return false }
                return lhs.name < rhs.name
            }

        guard let selected = lanCandidates.first(where: { snapshot in
            guard let ip = parseIPv4(snapshot.ipv4) else { return false }
            return isPrivateRFC1918(ip)
        }),
        let localIP = parseIPv4(selected.ipv4),
        let rawMask = parseIPv4(selected.netmask) else {
            return LANNetworkState(
                localIPv4: nil,
                subnetHosts: [],
                hasWiFiOrEthernet: false,
                isVPNActive: isVPNActive
            )
        }

        // Clamp wide masks (/0 .. /24) to /24 around device's own IPv4
        let effectiveMask = max(rawMask, 0xFFFF_FF00)
        let hostBitsMask = ~effectiveMask

        // /31 (hostBitsMask == 1) and /32 (hostBitsMask == 0) have no usable broadcast-bounded host range
        guard hostBitsMask >= 3 else {
            return LANNetworkState(
                localIPv4: selected.ipv4,
                subnetHosts: [],
                hasWiFiOrEthernet: true,
                isVPNActive: isVPNActive
            )
        }

        let network = localIP & effectiveMask
        let broadcast = network | hostBitsMask
        let firstHost = network &+ 1
        let lastHost = broadcast &- 1

        guard firstHost <= lastHost else {
            return LANNetworkState(
                localIPv4: selected.ipv4,
                subnetHosts: [],
                hasWiFiOrEthernet: true,
                isVPNActive: isVPNActive
            )
        }

        let localLastOctet = localIP & 0xFF
        var prioritySet = Set<UInt32>()
        var ordered: [UInt32] = []

        func appendIfValid(_ candidate: UInt32) {
            guard candidate >= firstHost,
                  candidate <= lastHost,
                  candidate != localIP,
                  prioritySet.insert(candidate).inserted else {
                return
            }
            ordered.append(candidate)
        }

        let subnetBase24 = localIP & 0xFFFF_FF00
        for octet in priorityLastOctets {
            appendIfValid(subnetBase24 | octet)
        }
        for delta: Int in 1...10 {
            if Int(localLastOctet) - delta >= 1 {
                appendIfValid(subnetBase24 | UInt32(Int(localLastOctet) - delta))
            }
            if Int(localLastOctet) + delta <= 254 {
                appendIfValid(subnetBase24 | UInt32(Int(localLastOctet) + delta))
            }
        }
        for addr in firstHost...lastHost {
            appendIfValid(addr)
        }

        return LANNetworkState(
            localIPv4: selected.ipv4,
            subnetHosts: ordered.map(formatIPv4),
            hasWiFiOrEthernet: true,
            isVPNActive: isVPNActive
        )
    }

    static func isRoutableIPv6TunnelAddress(_ ipv6String: String) -> Bool {
        let clean = ipv6String.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ipv6String
        var addr6 = in6_addr()
        guard inet_pton(AF_INET6, clean, &addr6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
        guard bytes.count == 16 else { return false }

        // Reject unspecified (::) and loopback (::1)
        let allZeroPrefix = bytes.dropLast().allSatisfy { $0 == 0 }
        if allZeroPrefix && (bytes[15] == 0 || bytes[15] == 1) {
            return false
        }
        // Reject link-local fe80::/10 (macOS/iOS system utun0..utunN always carry fe80:: without any active VPN)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            return false
        }
        return true
    }

    private static func isActiveRoutableVPN(_ snapshot: LANInterfaceSnapshot) -> Bool {
        guard isVPNInterfaceName(snapshot.name) else { return false }
        if let explicit = snapshot.hasRoutableTunnelAddress {
            return explicit
        }
        guard let ip = parseIPv4(snapshot.ipv4) else { return false }
        if ip == 0 { return false }
        if (ip & 0xFF00_0000) == 0x7F00_0000 { return false }
        if (ip & 0xFFFF_0000) == 0xA9FE_0000 { return false }
        return true
    }

    private static func isVPNInterfaceName(_ name: String) -> Bool {
        vpnPrefixes.contains { name.hasPrefix($0) }
    }

    private static func isLANInterfaceName(_ name: String) -> Bool {
        lanPrefixes.contains { name.hasPrefix($0) }
    }

    private static func isPrivateRFC1918(_ ip: UInt32) -> Bool {
        // Reject APIPA link-local 169.254.0.0/16 explicitly
        if (ip & 0xFFFF_0000) == 0xA9FE_0000 { return false }
        // 10.0.0.0/8
        if (ip & 0xFF00_0000) == 0x0A00_0000 { return true }
        // 172.16.0.0/12
        if (ip & 0xFFF0_0000) == 0xAC10_0000 { return true }
        // 192.168.0.0/16
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return true }
        return false
    }

    private static func parseIPv4(_ string: String) -> UInt32? {
        var addr = in_addr()
        guard inet_pton(AF_INET, string, &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    private static func formatIPv4(_ ip: UInt32) -> String {
        let b1 = (ip >> 24) & 0xFF
        let b2 = (ip >> 16) & 0xFF
        let b3 = (ip >> 8) & 0xFF
        let b4 = ip & 0xFF
        return "\(b1).\(b2).\(b3).\(b4)"
    }

    private static func ipv4String(from sockaddrPtr: UnsafePointer<sockaddr>) -> String? {
        guard sockaddrPtr.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
        var addrIn = sockaddrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addrIn.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buffer)
    }

    private static func ipv6String(from sockaddrPtr: UnsafePointer<sockaddr>) -> String? {
        guard sockaddrPtr.pointee.sa_family == sa_family_t(AF_INET6) else { return nil }
        var addrIn6 = sockaddrPtr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addrIn6.sin6_addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buffer)
    }
}
