import CryptoKit
import Foundation
import Network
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

    func testWebDAVTrustEvaluatorReadOnlyProbeDoesNotPinAndDetectsMismatch() async throws {
        let host = "unit-test-probe-\(UUID().uuidString).local"
        let port = 5006
        defer { WebDAVCertificateStore.shared.delete(host: host, port: port) }

        let certDataA = try Self.sampleSelfSignedCertDER(variant: "A")
        let certDataB = try Self.sampleSelfSignedCertDER(variant: "B")

        try await Task.detached(priority: .userInitiated) {
            let certA = try XCTUnwrap(SecCertificateCreateWithData(nil, certDataA as CFData))
            var rawTrustA: SecTrust?
            XCTAssertEqual(SecTrustCreateWithCertificates(certA, SecPolicyCreateBasicX509(), &rawTrustA), errSecSuccess)
            let trustA = try XCTUnwrap(rawTrustA)
            let hashA = Data(SHA256.hash(data: certDataA)).base64EncodedString()

            let certB = try XCTUnwrap(SecCertificateCreateWithData(nil, certDataB as CFData))
            var rawTrustB: SecTrust?
            XCTAssertEqual(SecTrustCreateWithCertificates(certB, SecPolicyCreateBasicX509(), &rawTrustB), errSecSuccess)
            let trustB = try XCTUnwrap(rawTrustB)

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
        }.value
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

    struct MockProbeTransport: ProtocolProbeTransport {
        var banners: [String: String] = [:]
        var httpHandler: @Sendable (String, URL, [String: String]) -> WebDAVHTTPProbeResponse?

        func readGreetingBanner(host: String, port: Int, maxBytes: Int, timeout: TimeInterval) async -> String? {
            banners["\(host):\(port)"]
        }

        func sendHTTPProbe(method: String, url: URL, headers: [String: String], timeout: TimeInterval) async -> WebDAVHTTPProbeResponse? {
            httpHandler(method, url, headers)
        }
    }

    func testProtocolProbeVerifierValidatesFTPAndProbableSSHBanners() async {
        let transport = MockProbeTransport(
            banners: [
                "192.168.1.10:21": "220-Welcome to vsFTPd\r\n220 Ready\r\n",
                "192.168.1.10:22": "SSH-2.0-OpenSSH_9.6\r\n",
                "192.168.1.11:21": "500 Service unavailable\r\n"
            ],
            httpHandler: { _, _, _ in nil }
        )
        let verifier = ProtocolProbeVerifier(transport: transport)

        let ftpOK = await verifier.verify(ip: "192.168.1.10", port: 21)
        XCTAssertEqual(ftpOK.target, .ftp)
        XCTAssertEqual(ftpOK.confidence, .probeVerified)

        let sshProbable = await verifier.verify(ip: "192.168.1.10", port: 22)
        XCTAssertEqual(sshProbable.target, .sftp)
        XCTAssertEqual(sshProbable.confidence, .probeVerified)
        XCTAssertTrue(sshProbable.isProbableSFTP)

        let ftpBad = await verifier.verify(ip: "192.168.1.11", port: 21)
        XCTAssertEqual(ftpBad.confidence, .portOpenOnly)
    }

    func testProtocolProbeVerifierEliminatesRoutersPrefersNextcloudWebDAVAndUpgradesSubpath() async {
        // Review Focus #1
        let transport = MockProbeTransport(httpHandler: { method, url, _ in
            let host = url.host ?? ""
            let path = url.path.isEmpty ? "/" : url.path
            switch (host, method, path) {
            case ("192.168.1.1", "OPTIONS", _):
                return WebDAVHTTPProbeResponse(statusCode: 200, headers: ["Allow": "GET, POST"], tlsStatus: .notApplicable)
            case ("192.168.1.1", "PROPFIND", _):
                return WebDAVHTTPProbeResponse(statusCode: 405, headers: [:], tlsStatus: .notApplicable)

            case ("192.168.1.50", "OPTIONS", "/"):
                return WebDAVHTTPProbeResponse(statusCode: 401, headers: ["WWW-Authenticate": "Basic"], tlsStatus: .untrustedSelfSigned)
            case ("192.168.1.50", "PROPFIND", "/"):
                return WebDAVHTTPProbeResponse(statusCode: 401, headers: ["WWW-Authenticate": "Basic"], tlsStatus: .untrustedSelfSigned)
            case ("192.168.1.50", "OPTIONS", "/webdav"):
                return WebDAVHTTPProbeResponse(statusCode: 200, headers: ["DAV": "1, 2"], tlsStatus: .untrustedSelfSigned)

            case ("192.168.1.120", _, "/remote.php/webdav"), ("192.168.1.120", _, "/remote.php/dav"):
                return WebDAVHTTPProbeResponse(statusCode: 401, headers: ["WWW-Authenticate": "Basic realm=\"Nextcloud\""], tlsStatus: .notApplicable)
            default:
                return WebDAVHTTPProbeResponse(statusCode: 404, headers: [:], tlsStatus: .notApplicable)
            }
        })

        let verifier = ProtocolProbeVerifier(transport: transport)

        let router = await verifier.verify(ip: "192.168.1.1", port: 80)
        XCTAssertEqual(router.confidence, .portOpenOnly)

        let synology = await verifier.verify(ip: "192.168.1.50", port: 5006)
        XCTAssertEqual(synology.confidence, .probeVerified)
        XCTAssertEqual(synology.webdavPath, "/webdav")
        XCTAssertTrue(synology.usesHTTPS)
        XCTAssertEqual(synology.tlsStatus, .untrustedSelfSigned)

        let nextcloud = await verifier.verify(ip: "192.168.1.120", port: 8080)
        XCTAssertEqual(nextcloud.confidence, .probeVerified)
        XCTAssertEqual(nextcloud.webdavPath, "/remote.php/webdav")
    }

    func testTCPPortSweeperStreamsOpenPortsAndStopsOnPermissionDenied() async {
        let sweeper = TCPPortSweeper(ports: [21, 22], maxConcurrency: 4, timeout: 0.1) { host, port, _ in
            if host == "192.168.1.10" && port == 22 { return .open }
            return .closedOrTimeout
        }
        actor Collector {
            var opened: [(String, Int)] = []
            var finalProgress: (Int, Int) = (0, 0)
            var denied = false
            func add(_ ip: String, _ p: Int) { opened.append((ip, p)) }
            func progress(_ c: Int, _ t: Int) { finalProgress = (c, t) }
            func markDenied() { denied = true }
        }
        let collector = Collector()
        await sweeper.sweep(
            hosts: ["192.168.1.1", "192.168.1.10"],
            onProgress: { c, t in await collector.progress(c, t) },
            onOpenPort: { ip, p in await collector.add(ip, p) },
            onPermissionDenied: {}
        )
        let opened = await collector.opened
        let progress = await collector.finalProgress
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(opened.first?.0, "192.168.1.10")
        XCTAssertEqual(opened.first?.1, 22)
        XCTAssertEqual(progress.0, 4)
        XCTAssertEqual(progress.1, 4)

        let deniedSweeper = TCPPortSweeper(ports: [21, 22], maxConcurrency: 1, timeout: 0.1) { _, _, _ in
            .localNetworkDenied
        }
        await deniedSweeper.sweep(
            hosts: ["192.168.1.1", "192.168.1.2", "192.168.1.3"],
            onProgress: { _, _ in },
            onOpenPort: { _, _ in },
            onPermissionDenied: { await collector.markDenied() }
        )
        let denied = await collector.denied
        XCTAssertTrue(denied)
    }

    @MainActor
    func testDiscoveryServiceTargetInfoIncludesSSHBannerAndProbableFlag() {
        let ssh = LocalServerDiscoveryService.targetInfo(for: "_ssh._tcp")
        XCTAssertEqual(ssh.target, .sftp)
        XCTAssertEqual(ssh.defaultPort, 22)
        XCTAssertFalse(ssh.usesHTTPS)
        XCTAssertTrue(LocalServerDiscoveryService.isProbableSFTPBonjourType("_ssh._tcp"))
        XCTAssertFalse(LocalServerDiscoveryService.isProbableSFTPBonjourType("_sftp-ssh._tcp"))
    }

    @MainActor
    func testDiscoveryServiceStreamsActiveScanAndSkipsSweepWhenOffWiFi() async {
        let offlineService = LocalServerDiscoveryService(
            networkInspector: { LANNetworkState(localIPv4: nil, subnetHosts: [], hasWiFiOrEthernet: false, isVPNActive: false) },
            enableBonjour: false
        )
        offlineService.startDiscovery()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(offlineService.hasWiFiOrEthernet)
        XCTAssertFalse(offlineService.isScanning)

        let sweeper = TCPPortSweeper(ports: [21, 80], maxConcurrency: 2, timeout: 0.05) { host, port, _ in
            if (host == "192.168.1.20" && port == 21) || (host == "192.168.1.1" && port == 80) {
                return .open
            }
            return .closedOrTimeout
        }
        let verifier = ProtocolProbeVerifier(
            transport: MockProbeTransport(
                banners: ["192.168.1.20:21": "220 FTP Ready\r\n"],
                httpHandler: { _, _, _ in WebDAVHTTPProbeResponse(statusCode: 404, headers: [:], tlsStatus: .notApplicable) }
            )
        )
        let service = LocalServerDiscoveryService(
            networkInspector: { LANNetworkState(localIPv4: "192.168.1.5", subnetHosts: ["192.168.1.1", "192.168.1.20"], hasWiFiOrEthernet: true, isVPNActive: true) },
            sweeper: sweeper,
            verifier: verifier,
            enableBonjour: false
        )
        service.startDiscovery()
        while service.isScanning {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(service.isVPNActive)
        XCTAssertEqual(service.activeScanProgress, 1.0, accuracy: 0.001)
        XCTAssertEqual(service.visibleHosts(includeUnverified: false).count, 1)
        XCTAssertEqual(service.visibleHosts(includeUnverified: false).first?.ipAddress, "192.168.1.20")
        XCTAssertEqual(service.hiddenUnverifiedHostCount, 1)
        XCTAssertEqual(service.visibleHosts(includeUnverified: true).count, 2)
    }

    @MainActor
    func testBackupFormModelAppliesDiscoveredEndpointWithWebDAVSubpath() {
        let form = BackupFormModel()

        // Nextcloud subpath WebDAV
        let nextcloud = DiscoveredEndpoint(
            id: "nc",
            target: .webdav,
            host: "192.168.1.120",
            port: 8080,
            usesHTTPS: false,
            webdavPath: "/remote.php/webdav",
            confidence: .probeVerified,
            isProbableSFTP: false,
            tlsStatus: .notApplicable,
            bonjourServiceType: nil
        )
        form.applyDiscoveredEndpoint(nextcloud)
        XCTAssertEqual(form.selectedTarget, .webdav)
        XCTAssertEqual(form.webdavURL, "http://192.168.1.120/remote.php/webdav")
        XCTAssertEqual(form.webdavPort, "8080")
        XCTAssertEqual(form.server.host, "http://192.168.1.120/remote.php/webdav")
        XCTAssertEqual(form.server.port, 8080)

        // Root HTTPS WebDAV on port 5006
        let rootDAV = DiscoveredEndpoint(
            id: "syn",
            target: .webdav,
            host: "192.168.1.50",
            port: 5006,
            usesHTTPS: true,
            webdavPath: "/",
            confidence: .probeVerified,
            isProbableSFTP: false,
            tlsStatus: .untrustedSelfSigned,
            bonjourServiceType: nil
        )
        form.applyDiscoveredEndpoint(rootDAV)
        XCTAssertEqual(form.webdavURL, "https://192.168.1.50")
        XCTAssertEqual(form.webdavPort, "5006")

        // FTP & SFTP
        let ftpEndpoint = DiscoveredEndpoint(
            id: "ftp",
            target: .ftp,
            host: "192.168.1.20",
            port: 21,
            usesHTTPS: false,
            confidence: .probeVerified
        )
        form.applyDiscoveredEndpoint(ftpEndpoint)
        XCTAssertEqual(form.selectedTarget, .ftp)
        XCTAssertEqual(form.ftpHost, "192.168.1.20")
        XCTAssertEqual(form.ftpPort, "21")

        let sftpEndpoint = DiscoveredEndpoint(
            id: "sftp",
            target: .sftp,
            host: "192.168.1.50",
            port: 2222,
            usesHTTPS: false,
            confidence: .bonjour,
            isProbableSFTP: true
        )
        form.applyDiscoveredEndpoint(sftpEndpoint)
        XCTAssertEqual(form.selectedTarget, .sftp)
        XCTAssertEqual(form.sftpHost, "192.168.1.50")
        XCTAssertEqual(form.sftpPort, "2222")
    }

    func testProtocolProbeVerifierPreservesObservedTLSStatusAcrossSubpathRequestsAndRedirects() async {
        // Important #1: First TLS handshake on "/" records .untrustedSelfSigned, follow-up keep-alive request
        // on "/webdav" skips challenge (.trusted fallback) -> returned endpoint MUST preserve .untrustedSelfSigned.
        let transport = MockProbeTransport(httpHandler: { method, url, _ in
            let path = url.path.isEmpty ? "/" : url.path
            switch (method, path) {
            case ("OPTIONS", "/"):
                return WebDAVHTTPProbeResponse(statusCode: 401, headers: ["WWW-Authenticate": "Basic"], tlsStatus: .untrustedSelfSigned)
            case ("PROPFIND", "/"):
                return WebDAVHTTPProbeResponse(statusCode: 401, headers: ["WWW-Authenticate": "Basic"], tlsStatus: .trusted)
            case ("OPTIONS", "/webdav"):
                return WebDAVHTTPProbeResponse(statusCode: 200, headers: ["DAV": "1, 2"], tlsStatus: .trusted)
            default:
                return WebDAVHTTPProbeResponse(statusCode: 404, headers: [:], tlsStatus: .trusted)
            }
        })
        let verifier = ProtocolProbeVerifier(transport: transport)
        let endpoint = await verifier.verify(ip: "192.168.1.50", port: 5006)
        XCTAssertEqual(endpoint.webdavPath, "/webdav")
        XCTAssertEqual(endpoint.tlsStatus, .untrustedSelfSigned)

        // Same-host path redirect allowed; cross-host, cross-port, or scheme change blocked
        XCTAssertTrue(
            LiveProtocolProbeTransport.isAllowedSameOriginRedirect(
                originalURL: URL(string: "https://192.168.1.50:5006/webdav")!,
                redirectURL: URL(string: "https://192.168.1.50:5006/webdav/")!
            )
        )
        XCTAssertFalse(
            LiveProtocolProbeTransport.isAllowedSameOriginRedirect(
                originalURL: URL(string: "http://192.168.1.1/webdav")!,
                redirectURL: URL(string: "http://router.asus.com/Main_Login.asp")!
            )
        )
        XCTAssertFalse(
            LiveProtocolProbeTransport.isAllowedSameOriginRedirect(
                originalURL: URL(string: "https://192.168.1.50:5006/webdav")!,
                redirectURL: URL(string: "http://192.168.1.50:5005/webdav")!
            )
        )
    }

    func testLANInterfaceInspectorIgnoresLinkLocalIPv6TunnelForVPNDetection() {
        // Important #2: Apple system utun0..utun7 interfaces carrying only fe80:: link-local IPv6 or 0.0.0.0 must NOT flag VPN
        let normalWiFiWithSystemUtun = LANInterfaceInspector.analyze(interfaces: [
            LANInterfaceSnapshot(name: "en0", ipv4: "192.168.1.25", netmask: "255.255.255.0", isUp: true, isLoopback: false),
            LANInterfaceSnapshot(name: "utun0", ipv4: "0.0.0.0", netmask: "255.255.255.255", isUp: true, isLoopback: false, hasRoutableTunnelAddress: false),
            LANInterfaceSnapshot(name: "utun1", ipv4: "169.254.1.1", netmask: "255.255.0.0", isUp: true, isLoopback: false, hasRoutableTunnelAddress: false)
        ])
        XCTAssertTrue(normalWiFiWithSystemUtun.hasWiFiOrEthernet)
        XCTAssertFalse(normalWiFiWithSystemUtun.isVPNActive)
        XCTAssertFalse(LANInterfaceInspector.isRoutableIPv6TunnelAddress("fe80::1"))
        XCTAssertTrue(LANInterfaceInspector.isRoutableIPv6TunnelAddress("fd00::10:8:0:2"))
    }

    @MainActor
    func testDiscoveryServiceRejectsOutOfOrderStaleAggregatorSnapshots() async {
        // Important #3: Earlier lower-version snapshot arriving late on @MainActor must not clobber newer hosts state
        let aggregator = DiscoveryAggregator()
        let v1 = await aggregator.upsertProbeEndpointWithVersion(
            ipAddress: "192.168.1.10",
            endpoint: DiscoveredEndpoint(id: "a", target: .ftp, host: "192.168.1.10", port: 21, usesHTTPS: false, confidence: .probeVerified)
        )
        let v2 = await aggregator.upsertProbeEndpointWithVersion(
            ipAddress: "192.168.1.20",
            endpoint: DiscoveredEndpoint(id: "b", target: .sftp, host: "192.168.1.20", port: 22, usesHTTPS: false, confidence: .probeVerified, isProbableSFTP: true)
        )
        XCTAssertLessThan(v1.version, v2.version)

        let service = LocalServerDiscoveryService(enableBonjour: false)
        service.applyVersionedSnapshot(version: v2.version, hosts: v2.hosts)
        XCTAssertEqual(service.hosts.count, 2)

        // Late arrival of older v1 snapshot must be ignored
        service.applyVersionedSnapshot(version: v1.version, hosts: v1.hosts)
        XCTAssertEqual(service.hosts.count, 2)
    }

    @MainActor
    func testWebDAVErrorMapperAndServicePreserveCertificateMismatchError() {
        // Important #4: Changed WebDAV certificate must surface as WebDAVCertificateError, not cancelled/unknown
        let mismatch = WebDAVCertificateError.changedCertificate(host: "192.168.1.50", port: 5006)
        let mappedDirect = WebDAVErrorMapper.mapError(mismatch)
        XCTAssertEqual(mappedDirect as? WebDAVCertificateError, mismatch)

        let nsCertErr = NSError(
            domain: "WebDAVCertificateError",
            code: NSURLErrorServerCertificateUntrusted,
            userInfo: [NSLocalizedDescriptionKey: mismatch.localizedDescription]
        )
        let mappedNSError = WebDAVErrorMapper.mapError(nsCertErr) as NSError
        XCTAssertEqual(mappedNSError.domain, "WebDAVCertificateError")

        WebDAVService.shared.recordCertificateError(mismatch)
        let cancelledTaskError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        let resolved = WebDAVService.shared.resolveTransferError(cancelledTaskError)
        XCTAssertEqual(resolved as? WebDAVCertificateError, mismatch)
    }

    func testProtocolProbeVerifierKeepsRootPathWhenAuthWallReturns401OnAllPaths() async {
        // Re-graded Important #5 (from Minor #3): Synology :5006 / root-auth WebDAV returns 401 + WWW-Authenticate
        // on "/" AND "/webdav" because auth sits at root. Must resolve to "/", not "/webdav".
        let transport = MockProbeTransport(httpHandler: { _, _, _ in
            WebDAVHTTPProbeResponse(
                statusCode: 401,
                headers: ["WWW-Authenticate": "Basic realm=\"Synology WebDAV\""],
                tlsStatus: .untrustedSelfSigned
            )
        })
        let verifier = ProtocolProbeVerifier(transport: transport)
        let synologyRoot = await verifier.verify(ip: "192.168.1.50", port: 5006)
        XCTAssertEqual(synologyRoot.confidence, .probeVerified)
        XCTAssertEqual(synologyRoot.webdavPath, "/")
        XCTAssertEqual(synologyRoot.tlsStatus, .untrustedSelfSigned)
    }

    func testSFTPSubsystemTimeoutFailsInsteadOfHangingWhenServerLacksSFTPSubsystem() async {
        actor CloseFlag {
            var didClose = false
            func markClosed() { didClose = true }
        }
        let flag = CloseFlag()

        do {
            _ = try await SFTPService.runWithSubsystemTimeout(
                seconds: 0.08,
                onTimeoutClose: { await flag.markClosed() },
                operation: {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return "never"
                }
            )
            XCTFail("Expected SFTP subsystem timeout error when SSH server does not enable Subsystem sftp")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "SFTPError")
        }
        let closed = await flag.didClose
        XCTAssertTrue(closed)
    }

    func testTCPPortSweeperLiveConnectorHandlesClosedPortWithoutUnconnectedPathSpam() async {
        let outcome = await TCPPortSweeper.liveConnector("127.0.0.1", 65431, 0.2)
        XCTAssertEqual(outcome, .closedOrTimeout)
    }

    func testKeeneticRouterSNIWebDAVAndPort2022MergeUnderSingleIP() async throws {
        XCTAssertTrue(TCPPortSweeper.defaultPorts.contains(2022))
        XCTAssertTrue(TCPPortSweeper.defaultPorts.contains(2222))
        XCTAssertTrue(TCPPortSweeper.defaultPorts.contains(2121))

        let transport = MockProbeTransport(
            banners: [
                "192.168.1.1:21": "220---------- Welcome to Pure-FTPd [privsep] ----------\r\n",
                "192.168.1.1:2022": "SSH-2.0-server\r\n"
            ],
            httpHandler: { method, url, headers in
                let host = url.host ?? ""
                let path = url.path.isEmpty ? "/" : url.path
                let hostHeader = headers["Host"] ?? ""

                // Raw IP on Keenetic router: OPTIONS / has Ndm-Sysmode: router, PROPFIND returns 405,
                // Host: my.keenetic.net returns 302 Location: https://tamersavasci.keenetic.link/webdav/
                if host == "192.168.1.1" {
                    if hostHeader == "my.keenetic.net" {
                        return WebDAVHTTPProbeResponse(
                            statusCode: 302,
                            headers: ["Location": "https://tamersavasci.keenetic.link/webdav/"],
                            tlsStatus: .notApplicable
                        )
                    }
                    if method == "OPTIONS" {
                        return WebDAVHTTPProbeResponse(
                            statusCode: 200,
                            headers: ["Server": "Web server", "Ndm-Sysmode": "router"],
                            tlsStatus: .notApplicable
                        )
                    }
                    return WebDAVHTTPProbeResponse(statusCode: 405, headers: [:], tlsStatus: .notApplicable)
                }

                // KeenDNS SNI domain on :443: OPTIONS / emits global DAV: 1,2,3 while PROPFIND / returns 405,
                // and PROPFIND /webdav returns 401 + WWW-Authenticate with trusted Let's Encrypt cert.
                if host == "tamersavasci.keenetic.link" {
                    switch (method, path) {
                    case ("OPTIONS", "/"):
                        return WebDAVHTTPProbeResponse(statusCode: 200, headers: ["DAV": "1,2,3"], tlsStatus: .trusted)
                    case ("PROPFIND", "/"):
                        return WebDAVHTTPProbeResponse(statusCode: 405, headers: [:], tlsStatus: .trusted)
                    case ("OPTIONS", "/webdav"):
                        return WebDAVHTTPProbeResponse(statusCode: 401, headers: ["WWW-Authenticate": "Basic realm=\"Keenetic Hopper DSL\""], tlsStatus: .trusted)
                    case ("PROPFIND", "/webdav"):
                        return WebDAVHTTPProbeResponse(statusCode: 401, headers: ["WWW-Authenticate": "Basic realm=\"Keenetic Hopper DSL\""], tlsStatus: .trusted)
                    default:
                        return WebDAVHTTPProbeResponse(statusCode: 404, headers: [:], tlsStatus: .trusted)
                    }
                }
                return nil
            }
        )

        let verifier = ProtocolProbeVerifier(transport: transport)
        let ftp = await verifier.verify(ip: "192.168.1.1", port: 21)
        let sftp2022 = await verifier.verify(ip: "192.168.1.1", port: 2022)
        let webdavFrom80 = await verifier.verify(ip: "192.168.1.1", port: 80)
        let raw443 = await verifier.verify(ip: "192.168.1.1", port: 443)

        XCTAssertEqual(ftp.target, .ftp)
        XCTAssertEqual(ftp.confidence, .probeVerified)

        XCTAssertEqual(sftp2022.target, .sftp)
        XCTAssertEqual(sftp2022.port, 2022)
        XCTAssertEqual(sftp2022.confidence, .probeVerified)
        XCTAssertTrue(sftp2022.isProbableSFTP)

        XCTAssertEqual(webdavFrom80.target, .webdav)
        XCTAssertEqual(webdavFrom80.host, "tamersavasci.keenetic.link")
        XCTAssertEqual(webdavFrom80.port, 443)
        XCTAssertTrue(webdavFrom80.usesHTTPS)
        XCTAssertEqual(webdavFrom80.webdavPath, "/webdav")
        XCTAssertEqual(webdavFrom80.confidence, .probeVerified)
        XCTAssertEqual(webdavFrom80.tlsStatus, .trusted)
        XCTAssertTrue(webdavFrom80.preservesHostname)

        let aggregator = DiscoveryAggregator()
        _ = await aggregator.upsertProbeEndpoint(ipAddress: "192.168.1.1", endpoint: ftp)
        _ = await aggregator.upsertProbeEndpoint(ipAddress: "192.168.1.1", endpoint: sftp2022)
        _ = await aggregator.upsertProbeEndpoint(ipAddress: "192.168.1.1", endpoint: raw443)
        let hosts = await aggregator.upsertProbeEndpoint(ipAddress: "192.168.1.1", endpoint: webdavFrom80)

        XCTAssertEqual(hosts.count, 1)
        let visible = hosts[0].visibleEndpoints(includeUnverified: false)
        XCTAssertEqual(visible.count, 3)
        let mergedWebDAV = try XCTUnwrap(visible.first { $0.target == .webdav })
        XCTAssertEqual(mergedWebDAV.host, "tamersavasci.keenetic.link")
        XCTAssertEqual(mergedWebDAV.port, 443)
        XCTAssertEqual(mergedWebDAV.webdavPath, "/webdav")
        XCTAssertEqual(mergedWebDAV.tlsStatus, .trusted)
    }

    func testLiveProtocolProbeTransportVirtualHostSendsExactHostHeaderAndStopsAfterSingle401() async throws {
        // 1. Real NWListener TCP server verifying LiveProtocolProbeTransport sends exact "Host: my.keenetic.net"
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "com.backupflow.tests.vhost")
        let lock = NSLock()
        nonisolated(unsafe) var capturedRequest = ""

        let readyExp = expectation(description: "listener ready")
        listener.stateUpdateHandler = { state in
            if case .ready = state { readyExp.fulfill() }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                if let data {
                    lock.lock()
                    capturedRequest = String(decoding: data, as: UTF8.self)
                    lock.unlock()
                }
                let reply = Data("HTTP/1.1 302 Moved Temporarily\r\nLocation: https://tamersavasci.keenetic.link/webdav/\r\nContent-Length: 0\r\n\r\n".utf8)
                conn.send(content: reply, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        await fulfillment(of: [readyExp], timeout: 3.0)

        let port = Int(try XCTUnwrap(listener.port).rawValue)
        let transport = LiveProtocolProbeTransport()
        let resp = await transport.sendVirtualHostHTTPProbe(
            ip: "127.0.0.1",
            port: port,
            usesHTTPS: false,
            virtualHost: "my.keenetic.net",
            method: "OPTIONS",
            path: "/webdav/",
            headers: [:],
            timeout: 2.0
        )
        XCTAssertEqual(resp?.statusCode, 302)
        XCTAssertEqual(resp?.headerValue(for: "Location"), "https://tamersavasci.keenetic.link/webdav/")
        let reqText = lock.withLock { capturedRequest }
        XCTAssertTrue(reqText.contains("Host: my.keenetic.net:\(port)") || reqText.contains("Host: my.keenetic.net"))

        // 2. Verify subpath WebDAV stops after 1 single 401 response (never triggering Keenetic/Fail2Ban brute-force bans)
        let counterLock = NSLock()
        nonisolated(unsafe) var count401 = 0
        let countingTransport = MockProbeTransport(httpHandler: { method, url, _ in
            let path = url.path.isEmpty ? "/" : url.path
            if path == "/" {
                return method == "OPTIONS"
                    ? WebDAVHTTPProbeResponse(statusCode: 200, headers: ["DAV": "1,2,3"], tlsStatus: .trusted)
                    : WebDAVHTTPProbeResponse(statusCode: 405, headers: [:], tlsStatus: .trusted)
            }
            counterLock.lock()
            count401 += 1
            counterLock.unlock()
            return WebDAVHTTPProbeResponse(statusCode: 401, headers: ["WWW-Authenticate": "Basic"], tlsStatus: .trusted)
        })
        let endpoint = await ProtocolProbeVerifier(transport: countingTransport).verify(ip: "192.168.1.1", port: 443)
        XCTAssertEqual(endpoint.webdavPath, "/webdav")
        let observed401s = counterLock.withLock { count401 }
        XCTAssertEqual(observed401s, 1, "Verifier must stop immediately on first dedicated subpath 401 without probing /dav or /remote.php/*")
    }
}
