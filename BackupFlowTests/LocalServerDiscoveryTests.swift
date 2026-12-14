import CryptoKit
import Foundation
import Security
import XCTest
@testable import BackupFlow

final class LocalServerDiscoveryTests: XCTestCase {
    private static func sampleSelfSignedCertDER(variant: String) throws -> Data {
        let base64: String
        switch variant {
        case "A":
            base64 = "MIICDzCCAbYCCQD+5mAVP9oyCjAKBggqhkjOPQQDAjAWMRQwEgYDVQQDDAtuYXMtYS5sb2NhbDAeFw0yNjEyMTQxMTAwMjNaFw0zNjEyMTExMTAwMjNaMBYxFDASBgNVBAMMC25hcy1hLmxvY2FsMIIBSzCCAQMGByqGSM49AgEwgfcCAQEwLAYHKoZIzj0BAQIhAP////8AAAABAAAAAAAAAAAAAAAA////////////////MFsEIP////8AAAABAAAAAAAAAAAAAAAA///////////////8BCBaxjXYqjqT57PrvVV2mIa8ZR0GsMxTsPY7zjw+J9JgSwMVAMSdNgiG5wSTamZ44ROdJreBn36QBEEEaxfR8uEsQkf4vOblY6RA8ncDfYEt6zOg9KE5RdiYwpZP40Li/hp/m47n60p8D54WK84zV2sxXs7LtkBoN79R9QIhAP////8AAAAA//////////+85vqtpxeehPO5ysL8YyVRAgEBA0IABLhV0MD4ZhT5GuwHs4UFTifLLivgZdJATIKzmPOVZJ7/K/cCwb+d47c5vp00VE0YUBHT8iEdZeVckT2Jt0Okyg4wCgYIKoZIzj0EAwIDRwAwRAIgH/SBc04alK9zT7KohGseIA91mTugVfSzvP3Bh2zreUYCIHsOKakWcUgQOo09xr0g1Hh6qawy4pmjaGwwtDXahdFg"
        default:
            base64 = "MIICDzCCAbYCCQCNlI0ZhO+/2TAKBggqhkjOPQQDAjAWMRQwEgYDVQQDDAtuYXMtYi5sb2NhbDAeFw0yNjEyMTQxMTAwMjNaFw0zNjEyMTExMTAwMjNaMBYxFDASBgNVBAMMC25hcy1iLmxvY2FsMIIBSzCCAQMGByqGSM49AgEwgfcCAQEwLAYHKoZIzj0BAQIhAP////8AAAABAAAAAAAAAAAAAAAA////////////////MFsEIP////8AAAABAAAAAAAAAAAAAAAA///////////////8BCBaxjXYqjqT57PrvVV2mIa8ZR0GsMxTsPY7zjw+J9JgSwMVAMSdNgiG5wSTamZ44ROdJreBn36QBEEEaxfR8uEsQkf4vOblY6RA8ncDfYEt6zOg9KE5RdiYwpZP40Li/hp/m47n60p8D54WK84zV2sxXs7LtkBoN79R9QIhAP////8AAAAA//////////+85vqtpxeehPO5ysL8YyVRAgEBA0IABO7ko8jPFdaXey+gJWblXblcqFQAE48J3uhSoMU1WCD5Cg9fGQE8CCU9lMkJqxsr4VfDuzvewsZtcjsSI7LxNj0wCgYIKoZIzj0EAwIDRwAwRAIgXjNBeZMsdPjX5aJz2oBkMDLef9150+D4cMv7DpL/Jr0CICeMOnk8pubXNK9at2z4HKDnOhjwy7pVFDeWKg3fvoZ7"
        }
        return try XCTUnwrap(Data(base64Encoded: base64))
    }

    private func makeTestSecTrust(seed: String) throws -> (SecTrust, String) {
        let certData = try Self.sampleSelfSignedCertDER(variant: seed)
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, certData as CFData))
        var trust: SecTrust?
        let status = SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust)
        XCTAssertEqual(status, errSecSuccess)
        let unwrapped = try XCTUnwrap(trust)
        let expectedHash = Data(SHA256.hash(data: certData)).base64EncodedString()
        return (unwrapped, expectedHash)
    }

    func testWebDAVTrustEvaluatorReadOnlyProbeDoesNotPinAndDetectsMismatch() throws {
        let host = "unit-test-probe-\(UUID().uuidString).local"
        let port = 5006
        defer { WebDAVCertificateStore.shared.delete(host: host, port: port) }

        let (trustA, hashA) = try makeTestSecTrust(seed: "A")
        let (trustB, _) = try makeTestSecTrust(seed: "B")
        let evaluator = WebDAVServerTrustEvaluator(systemTrustEvaluator: { _ in false })

        // Read-only discovery probe must report untrustedSelfSigned and leave Keychain empty
        let initial = evaluator.inspectDiscoveryProbeTrust(trustA, host: host, port: port)
        XCTAssertEqual(initial, .untrustedSelfSigned(fingerprint: hashA))
        XCTAssertNil(WebDAVCertificateStore.shared.storedFingerprint(host: host, port: port))

        // First real connection pins via TOFU and reports isNewTOFUPin = true
        let lock = NSLock()
        nonisolated(unsafe) var callbackFingerprint: String?
        let firstConn = evaluator.evaluateConnectionTrust(trustA, host: host, port: port) { fp in
            lock.lock()
            callbackFingerprint = fp
            lock.unlock()
        }
        XCTAssertEqual(firstConn.disposition, .useCredential)
        XCTAssertTrue(firstConn.isNewTOFUPin)
        XCTAssertEqual(callbackFingerprint, hashA)
        XCTAssertEqual(WebDAVCertificateStore.shared.storedFingerprint(host: host, port: port), hashA)

        // Subsequent probe sees pinnedTOFU for cert A, and certificateMismatch for cert B
        XCTAssertEqual(evaluator.inspectDiscoveryProbeTrust(trustA, host: host, port: port), .pinnedTOFU(fingerprint: hashA))
        if case .certificateMismatch = evaluator.inspectDiscoveryProbeTrust(trustB, host: host, port: port) {
            // expected
        } else {
            XCTFail("Expected certificateMismatch on changed self-signed cert")
        }

        // Review Focus #5: real connection with changed cert B MUST cancel and preserve stored hashA
        let mismatchConn = evaluator.evaluateConnectionTrust(trustB, host: host, port: port)
        XCTAssertEqual(mismatchConn.disposition, .cancelAuthenticationChallenge)
        XCTAssertNotNil(mismatchConn.error)
        XCTAssertEqual(WebDAVCertificateStore.shared.storedFingerprint(host: host, port: port), hashA)
    }

    func testNormalizeWebDAVPathHandlesMissingAndTrailingSlashes() {
        // Review Focus #2
        XCTAssertEqual(DiscoveredEndpoint.normalizeWebDAVPath(nil), "/")
        XCTAssertEqual(DiscoveredEndpoint.normalizeWebDAVPath(""), "/")
        XCTAssertEqual(DiscoveredEndpoint.normalizeWebDAVPath("/"), "/")
        XCTAssertEqual(DiscoveredEndpoint.normalizeWebDAVPath("webdav"), "/webdav")
        XCTAssertEqual(DiscoveredEndpoint.normalizeWebDAVPath("/webdav/"), "/webdav")
        XCTAssertEqual(DiscoveredEndpoint.normalizeWebDAVPath("remote.php/webdav/"), "/remote.php/webdav")
    }

    func testLANInterfaceInspectorClampsWideMasksRejectsLinkLocalAndDetectsVPN() throws {
        // Review Focus #3: /16 clamp to 253 hosts, priority ordering, VPN + Wi-Fi coexistence
        let state = LANInterfaceInspector.analyze(interfaces: [
            LANInterfaceSnapshot(name: "en0", ipv4: "192.168.1.42", netmask: "255.255.0.0", isUp: true, isLoopback: false),
            LANInterfaceSnapshot(name: "utun3", ipv4: "10.8.0.2", netmask: "255.255.255.255", isUp: true, isLoopback: false)
        ])
        XCTAssertTrue(state.hasWiFiOrEthernet)
        XCTAssertTrue(state.isVPNActive)
        XCTAssertEqual(state.localIPv4, "192.168.1.42")
        XCTAssertEqual(state.subnetHosts.count, 253)
        XCTAssertFalse(state.subnetHosts.contains("192.168.1.42"))
        // Priority offsets (.1, .50, neighbors) come ahead of tail addresses like .187
        let idxGateway = try XCTUnwrap(state.subnetHosts.firstIndex(of: "192.168.1.1"))
        let idxTail = try XCTUnwrap(state.subnetHosts.firstIndex(of: "192.168.1.187"))
        XCTAssertLessThan(idxGateway, idxTail)

        // /31 and /32 point-to-point masks must never crash ClosedRange and return []
        let slash32 = LANInterfaceInspector.analyze(interfaces: [
            LANInterfaceSnapshot(name: "en0", ipv4: "192.168.1.10", netmask: "255.255.255.255", isUp: true, isLoopback: false)
        ])
        XCTAssertTrue(slash32.subnetHosts.isEmpty)

        let slash31 = LANInterfaceInspector.analyze(interfaces: [
            LANInterfaceSnapshot(name: "en0", ipv4: "192.168.1.10", netmask: "255.255.255.254", isUp: true, isLoopback: false)
        ])
        XCTAssertTrue(slash31.subnetHosts.isEmpty)

        // Cellular + APIPA link-local (169.254.x.x) -> no Wi-Fi LAN
        let cellularOnly = LANInterfaceInspector.analyze(interfaces: [
            LANInterfaceSnapshot(name: "en0", ipv4: "169.254.12.5", netmask: "255.255.0.0", isUp: true, isLoopback: false),
            LANInterfaceSnapshot(name: "pdp_ip0", ipv4: "100.64.1.9", netmask: "255.255.255.0", isUp: true, isLoopback: false)
        ])
        XCTAssertFalse(cellularOnly.hasWiFiOrEthernet)
        XCTAssertTrue(cellularOnly.subnetHosts.isEmpty)
    }

    func testInfoPlistDeclaresAllFiveBonjourServiceTypes() {
        let services = Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String] ?? []
        XCTAssertEqual(
            Set(services),
            Set(["_ftp._tcp", "_sftp-ssh._tcp", "_ssh._tcp", "_webdav._tcp", "_webdavs._tcp"])
        )
    }

    func testDiscoveryAggregatorMergesLateBonjourResolutionAndUpgradesProbableSFTP() async throws {
        // Review Focus #4
        let aggregator = DiscoveryAggregator()

        // 1. Unresolved Bonjour _sftp-ssh._tcp arrives first (no IP yet)
        let unresolvedEndpoint = DiscoveredEndpoint(
            id: "sftp-22",
            target: .sftp,
            host: "DiskStation.local",
            port: 22,
            usesHTTPS: false,
            webdavPath: "/",
            confidence: .bonjour,
            isProbableSFTP: false,
            tlsStatus: .notApplicable,
            bonjourServiceType: "_sftp-ssh._tcp"
        )
        var hosts = await aggregator.upsertBonjour(
            serviceID: "_sftp-ssh._tcp|DiskStation|local.",
            displayName: "DiskStation",
            hostname: "DiskStation.local",
            resolvedIPv4: nil,
            endpoint: unresolvedEndpoint
        )
        XCTAssertEqual(hosts.count, 1)

        // 2. Active probe finds 192.168.1.50:22 (SSH banner -> isProbableSFTP = true) and :5006 (/webdav, self-signed)
        _ = await aggregator.upsertProbeEndpoint(
            ipAddress: "192.168.1.50",
            endpoint: DiscoveredEndpoint(
                id: "probe-sftp-22",
                target: .sftp,
                host: "192.168.1.50",
                port: 22,
                usesHTTPS: false,
                webdavPath: "/",
                confidence: .probeVerified,
                isProbableSFTP: true,
                tlsStatus: .notApplicable,
                bonjourServiceType: nil
            )
        )
        hosts = await aggregator.upsertProbeEndpoint(
            ipAddress: "192.168.1.50",
            endpoint: DiscoveredEndpoint(
                id: "probe-webdav-5006",
                target: .webdav,
                host: "192.168.1.50",
                port: 5006,
                usesHTTPS: true,
                webdavPath: "/webdav",
                confidence: .probeVerified,
                isProbableSFTP: false,
                tlsStatus: .untrustedSelfSigned,
                bonjourServiceType: nil
            )
        )
        XCTAssertEqual(hosts.count, 2) // Still separate until Bonjour resolves IP

        // 3. Bonjour resolves DiskStation -> 192.168.1.50:22 (plus _ssh._tcp also arrives on same IP)
        _ = await aggregator.upsertBonjour(
            serviceID: "_ssh._tcp|DiskStation|local.",
            displayName: "DiskStation",
            hostname: "DiskStation.local",
            resolvedIPv4: "192.168.1.50",
            endpoint: DiscoveredEndpoint(
                id: "ssh-22",
                target: .sftp,
                host: "192.168.1.50",
                port: 22,
                usesHTTPS: false,
                webdavPath: "/",
                confidence: .bonjour,
                isProbableSFTP: true,
                tlsStatus: .notApplicable,
                bonjourServiceType: "_ssh._tcp"
            )
        )
        hosts = await aggregator.upsertBonjour(
            serviceID: "_sftp-ssh._tcp|DiskStation|local.",
            displayName: "DiskStation",
            hostname: "DiskStation.local",
            resolvedIPv4: "192.168.1.50",
            endpoint: DiscoveredEndpoint(
                id: "sftp-22",
                target: .sftp,
                host: "192.168.1.50",
                port: 22,
                usesHTTPS: false,
                webdavPath: "/",
                confidence: .bonjour,
                isProbableSFTP: false,
                tlsStatus: .notApplicable,
                bonjourServiceType: "_sftp-ssh._tcp"
            )
        )

        // Merged into a single host row with friendly name "DiskStation", IP 192.168.1.50, 2 endpoints (:22, :5006)
        XCTAssertEqual(hosts.count, 1)
        let merged = hosts[0]
        XCTAssertEqual(merged.displayName, "DiskStation")
        XCTAssertEqual(merged.ipAddress, "192.168.1.50")
        XCTAssertEqual(merged.endpoints.count, 2)
        let sftpEndpoint = try XCTUnwrap(merged.endpoints.first { $0.target == .sftp })
        XCTAssertEqual(sftpEndpoint.confidence, .bonjour)
        XCTAssertFalse(sftpEndpoint.isProbableSFTP) // _sftp-ssh._tcp overrides _ssh._tcp / banner probable flag
    }

    func testDiscoveryAggregatorRanksConfidenceTiersAndFiltersPortOpenOnly() async {
        let aggregator = DiscoveryAggregator()
        _ = await aggregator.upsertProbeEndpoint(
            ipAddress: "192.168.1.1",
            endpoint: DiscoveredEndpoint(id: "router-80", target: .webdav, host: "192.168.1.1", port: 80, usesHTTPS: false, webdavPath: "/", confidence: .portOpenOnly, isProbableSFTP: false, tlsStatus: .notApplicable, bonjourServiceType: nil)
        )
        let hosts = await aggregator.upsertProbeEndpoint(
            ipAddress: "192.168.1.20",
            endpoint: DiscoveredEndpoint(id: "ftp-21", target: .ftp, host: "192.168.1.20", port: 21, usesHTTPS: false, webdavPath: "/", confidence: .probeVerified, isProbableSFTP: false, tlsStatus: .notApplicable, bonjourServiceType: nil)
        )
        XCTAssertEqual(hosts.map(\.ipAddress), ["192.168.1.20", "192.168.1.1"])
        XCTAssertTrue(hosts[1].visibleEndpoints(includeUnverified: false).isEmpty)
        XCTAssertEqual(hosts[1].visibleEndpoints(includeUnverified: true).count, 1)
    }
}
