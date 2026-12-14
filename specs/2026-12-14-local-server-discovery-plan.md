# Local Network Server Discovery & End-to-End WebDAV TOFU Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build a hybrid Bonjour + two-stage `/24` active LAN scanner that discovers and verifies FTP, SFTP, and WebDAV servers, deduplicates hosts by IP with multi-protocol chips, populates `BackupFormModel` in one tap, and enables end-to-end TOFU SHA-256 connections to self-signed HTTPS WebDAV servers.

**Architecture:** Five Bonjour browsers (`_ftp._tcp`, `_sftp-ssh._tcp`, `_ssh._tcp`, `_webdav._tcp`, `_webdavs._tcp`) stream and auto-resolve in parallel with a two-stage `/24` LAN scanner: Stage 1 sweeps ports `[21, 22, 80, 443, 8080, 5005, 5006]` via 80 concurrent 400 ms TCP connections, and Stage 2 verifies only open ports (1.5 s budget) via FTP `220` banners, SSH `SSH-2.` banners (`"SSH/SFTP olası"`), and WebDAV `OPTIONS`/`PROPFIND Depth: 0` probes across 5 candidate subpaths. Results converge in a `DiscoveryAggregator` actor keyed by IPv4, while `WebDAVServerTrustEvaluator` wires `WebDAVCertificateStore` TOFU SHA-256 validation across `FilesProvider` and `WebDAVService`.

**Tech Stack:** Swift 6 (`@MainActor`, `actor`, `Sendable`, structured concurrency), `Network.framework` (`NWBrowser`, `NWConnection`, `NWPath`), POSIX `getifaddrs`, `URLSession` (`ephemeral` + custom `SecTrust` delegates), `Security` / `CryptoKit`, SwiftUI (`@Observable`), XCTest.

**Spec:** `/Users/tamersavasci/Documents/BackupFlow/specs/2026-12-14-local-server-discovery-design.md`

## Global Constraints

- **Swift 6 Strict Concurrency:** All new types crossing concurrency boundaries must be `Sendable`; UI state lives on `@MainActor`; shared mutable aggregation lives inside `actor DiscoveryAggregator`.
- **Info.plist Bonjour & ATS:** `NSBonjourServices` must declare `["_ftp._tcp", "_sftp-ssh._tcp", "_ssh._tcp", "_webdav._tcp", "_webdavs._tcp"]`; `NSAppTransportSecurity -> NSAllowsLocalNetworking = true` must remain active.
- **Socket & File Descriptor Safety:** Stage 1 TCP concurrency is capped at `80` (400 ms timeout) and Stage 2 protocol verification at `16` (1.5 s timeout) so iOS's ~256 fd limit is never exceeded.
- **Security & TOFU (`AGENTS.md` §3.2.5–3.2.6):** Discovery probes use `URLSessionConfiguration.ephemeral` with zero credentials, zero cookies, no cross-host redirects, and **never** write to `WebDAVCertificateStore` (Keychain). Real WebDAV connections (`FilesProvider/RemoteSession`, `WebDAVService`, `WebDAVBackgroundSessionDelegate`) **must** validate self-signed certificates strictly via `WebDAVCertificateStore` TOFU SHA-256 pinning and reject changed certificates (`WebDAVCertificateError.changedCertificate`).
- **Business Model (`AGENTS.md` §3.1):** Paid upfront one-time purchase — zero quotas, paywalls, or StoreKit/IAP gates.
- **Design System & Accessibility (`AGENTS.md` §4.1):** Use `DesignSystem.Colors` / `DashboardTheme`, `.monospacedDigit()` on progress percentages/counts/ports, and honor `@Environment(\.accessibilityReduceMotion)`.
- **12-Language Localization (`AGENTS.md` §4.2):** Zero hardcoded UI strings in Swift; every new key added to all 12 `BackupFlow/<lang>.lproj/Localizable.strings` (`ar, de, en, es, fr, hi, ja, ko, pt, ru, tr, zh`) and verified with `./validate_localizations.sh`.
- **Mandatory Verification & Commit Rule (`AGENTS.md` §5.2):** Never commit before `xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests` prints `** TEST SUCCEEDED **`. Every commit subject must begin with `Ajan Ofisi:`.

## Review Focus

1. **Router login page vs NAS subpath WebDAV (`401` on `/` vs `DAV:`/`207` on subpath, or cross-host HTTP redirect):** A NAS returning `401 + WWW-Authenticate` (without `DAV:`) on `/` while returning `DAV: 1,2` or `207` on `/webdav` or `/remote.php/webdav` must resolve to the specific subpath; an HTTP router returning `200 HTML` or `302` redirect to an external hostname must not follow cross-host redirects and must fall back to `.portOpenOnly` (tested in Task 4).
2. **Unnormalized Bonjour TXT `path` values (`"webdav"`, `"/webdav/"`, `""`, `"/"`):** Must normalize to `"/webdav"` (or `"/"` for root) so `BackupFormModel` never constructs malformed URLs like `"https://192.168.1.50webdav"` (tested in Task 2 & Task 6).
3. **Degenerate or wide netmasks from `getifaddrs` (`/32`, `/31`, `/16`, and link-local `169.254.x.x`):** `/31` and `/32` masks must return `[]` without crashing `ClosedRange` via integer underflow; `/16` and `/8` must clamp to 253 hosts in the device's `/24`; `169.254.x.x` must be rejected as non-LAN (tested in Task 2).
4. **Out-of-order Bonjour IPv4 resolution racing with active TCP scan:** When `"DiskStation"` appears via Bonjour without an IP first, active scan finds `192.168.1.50:22` (`isProbableSFTP = true`), and Bonjour `_sftp-ssh._tcp` later resolves to `192.168.1.50:22`, the temporary unresolved host row must merge into `192.168.1.50` (leaving no duplicate row) and upgrade `isProbableSFTP` to `false` (tested in Task 3).
5. **Changed self-signed TLS certificate on a previously TOFU-pinned WebDAV host:** Connecting via `WebDAVServerTrustEvaluator` must reject a mismatched SHA-256 leaf fingerprint (`cancelAuthenticationChallenge`) without overwriting the stored Keychain trust, whereas a first-time unpinned certificate pins and reports `isNewCertificate = true` with its SHA-256 fingerprint (tested in Task 1).

---

## File Map

- **Create:** `BackupFlow/Services/WebDAVServerTrustEvaluator.swift` — Shared `SecTrust` leaf SHA-256 extractor and TOFU / read-only discovery trust evaluator.
- **Modify:** `LocalPackages/FilesProvider/Sources/RemoteSession.swift` — Add optional `serverTrustValidator` hook on `SessionDelegate` for `NSURLAuthenticationMethodServerTrust`.
- **Modify:** `BackupFlow/Services/WebDAVBackgroundSessionDelegate.swift` — Delegate server-trust handling to `WebDAVServerTrustEvaluator` (TOFU enabled by default).
- **Modify:** `BackupFlow/Services/WebDAVService.swift` — Attach `WebDAVServerTrustEvaluator` to `WebDAVFileProvider`'s `SessionDelegate` and foreground `testConnection` `URLSession`, recording newly pinned TOFU fingerprints (`consumeLastPinnedCertificateFingerprint()`).
- **Modify:** `BackupFlow/Info.plist` — Add `_ssh._tcp` to `NSBonjourServices`.
- **Create:** `BackupFlow/Services/Discovery/DiscoveryModels.swift` — `DiscoveryConfidence`, `DiscoveryTLSTrustStatus`, `DiscoveredEndpoint`, `DiscoveredHost`, `LANNetworkState`, WebDAV path normalizer.
- **Create:** `BackupFlow/Services/Discovery/LANInterfaceInspector.swift` — `getifaddrs` reader, RFC 1918 Wi-Fi/Ethernet vs VPN/Cellular detector, `/24`-clamped priority-ordered host generator.
- **Create:** `BackupFlow/Services/Discovery/DiscoveryAggregator.swift` — `actor` deduplicating Bonjour + active probe results by IPv4, handling late Bonjour resolution merges and 3-tier confidence filtering.
- **Create:** `BackupFlow/Services/Discovery/TCPPortSweeper.swift` — Stage 1 concurrent TCP port sweeper (`80` slots, `400 ms` timeout, `localNetworkDenied` detection).
- **Create:** `BackupFlow/Services/Discovery/ProtocolProbeVerifier.swift` — Stage 2 FTP `220`, SSH `SSH-2.`, and 5-path WebDAV `OPTIONS`/`PROPFIND` + read-only TLS verifier.
- **Create:** `BackupFlow/Services/Discovery/BonjourDiscoveryScanner.swift` — 5-service `NWBrowser` manager with TXT `path` extraction, `.waiting` permission detection, and automatic background IPv4 endpoint resolution.
- **Modify:** `BackupFlow/Services/LocalServerDiscoveryService.swift` — `@MainActor @Observable` orchestrator driving Bonjour + Stage 1 + Stage 2 + `DiscoveryAggregator`.
- **Modify:** `BackupFlow/Views/Backup/BackupFormModel.swift` — `applyDiscoveredEndpoint(_:)` with WebDAV subpath population and `newWebDAVCertificateFingerprint` in `ConnectionTestResult`.
- **Modify:** `BackupFlow/Views/Backup/LocalServerDiscoverySheet.swift` — Streaming discovery UI with permission/Wi-Fi/VPN banners, progress indicator, multi-protocol chips, TLS/confidence badges, and `"Tümünü Göster"` toggle.
- **Modify:** `BackupFlow/Views/Backup/BackupView.swift` — Wire updated `LocalServerDiscoverySheet` callback and WebDAV TOFU first-trust fingerprint alert.
- **Modify:** `BackupFlow/{ar,de,en,es,fr,hi,ja,ko,pt,ru,tr,zh}.lproj/Localizable.strings` — Add discovery and WebDAV TOFU localization keys across all 12 languages.
- **Create:** `BackupFlowTests/LocalServerDiscoveryTests.swift` — Unit test suite covering Tasks 1–6 and all 5 Review Focus cases.

*(Note: `BackupFlow.xcodeproj` uses `PBXFileSystemSynchronizedRootGroup`, so new `.swift` files under `BackupFlow/` and `BackupFlowTests/` compile automatically without editing `project.pbxproj`.)*

---

### Task 1: End-to-End WebDAV TOFU Server Trust (`WebDAVServerTrustEvaluator` + `FilesProvider` + `WebDAVService`)

**Files:**
- Create: `BackupFlow/Services/WebDAVServerTrustEvaluator.swift`
- Modify: `LocalPackages/FilesProvider/Sources/RemoteSession.swift:54-63,221-239`
- Modify: `BackupFlow/Services/WebDAVBackgroundSessionDelegate.swift:86-133`
- Modify: `BackupFlow/Services/WebDAVService.swift:156-159,355-376,1350-1375`
- Create: `BackupFlowTests/LocalServerDiscoveryTests.swift`

**Interfaces:**
- Consumes: `WebDAVCertificateStore` (`validate(fingerprint:host:port:) throws -> Bool`, `storedFingerprint(host:port:) -> String?`, `delete(host:port:)`).
- Produces:
  - `struct WebDAVTrustDecision: Sendable, Equatable` with `disposition: URLSession.AuthChallengeDisposition`, `useServerTrustCredential: Bool`, `fingerprint: String?`, `isSystemTrusted: Bool`, `isNewTOFUPin: Bool`, `error: WebDAVCertificateError?`
  - `enum WebDAVProbeTLSInspection: Sendable, Equatable` (`.trustedCA`, `.pinnedTOFU(fingerprint: String)`, `.untrustedSelfSigned(fingerprint: String)`, `.certificateMismatch(fingerprint: String)`)
  - `final class WebDAVServerTrustEvaluator: Sendable` with:
    - `init(store: WebDAVCertificateStore = .shared, systemTrustEvaluator: @escaping @Sendable (SecTrust) -> Bool = ...)`
    - `static func leafCertificateSHA256Base64(from trust: SecTrust) -> String?`
    - `func evaluateConnectionTrust(_ serverTrust: SecTrust, host: String, port: Int, pinnedHashes: Set<String>? = nil, onNewPin: (@Sendable (String) -> Void)? = nil) -> WebDAVTrustDecision`
    - `func inspectDiscoveryProbeTrust(_ serverTrust: SecTrust, host: String, port: Int) -> WebDAVProbeTLSInspection` (read-only: never writes to `store`)
  - `SessionDelegate.serverTrustValidator: ((_ serverTrust: SecTrust, _ host: String, _ port: Int) -> (URLSession.AuthChallengeDisposition, URLCredential?))?` in `FilesProvider`
  - `WebDAVService.consumeLastPinnedCertificateFingerprint() -> String?`

- [ ] **Step 1: Write failing TOFU & discovery read-only trust tests in `BackupFlowTests/LocalServerDiscoveryTests.swift`**

```swift
import CryptoKit
import Security
import XCTest
@testable import BackupFlow

final class LocalServerDiscoveryTests: XCTestCase {
    private func makeTestSecTrust(seed: String) throws -> (SecTrust, String) {
        // Build a minimal DER self-signed cert fixture (or load two distinct SecCertificate DER blobs)
        // and return (SecTrust, expectedBase64SHA256).
        let certData = Self.sampleSelfSignedCertDER(variant: seed)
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
        var callbackFingerprint: String?
        let firstConn = evaluator.evaluateConnectionTrust(trustA, host: host, port: port) { fp in
            callbackFingerprint = fp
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
}
```
*(Include two small valid X.509 DER fixtures `sampleSelfSignedCertDER(variant: "A" / "B")` differing by serial/subject bytes so `SecCertificateCreateWithData` succeeds deterministically offline.)*

- [ ] **Step 2: Run test to verify it fails**

Run: `xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests/LocalServerDiscoveryTests/testWebDAVTrustEvaluatorReadOnlyProbeDoesNotPinAndDetectsMismatch`
Expected: FAIL (`Cannot find 'WebDAVServerTrustEvaluator' in scope`).

- [ ] **Step 3: Implement `WebDAVServerTrustEvaluator` and wire `RemoteSession`, `WebDAVBackgroundSessionDelegate`, and `WebDAVService`**

1. Create `BackupFlow/Services/WebDAVServerTrustEvaluator.swift` implementing the exact signatures in **Interfaces**:
   - `evaluateConnectionTrust`: checks `pinnedHashes` first if non-empty; else runs `systemTrustEvaluator(serverTrust)` (default `SecTrustEvaluateWithError`); if system-untrusted, computes `leafCertificateSHA256Base64`, validates via `store.validate(fingerprint:host:port:)`, fires `onNewPin` when `isNew == true`, returns `.useCredential`; on `WebDAVCertificateError.changedCertificate` returns `.cancelAuthenticationChallenge` with the error.
   - `inspectDiscoveryProbeTrust`: runs `systemTrustEvaluator`; if false, compares `leafCertificateSHA256Base64` against `store.storedFingerprint(host:port:)` **without** calling `store.validate`.
2. In `LocalPackages/FilesProvider/Sources/RemoteSession.swift`, add `public var serverTrustValidator: ((_ serverTrust: SecTrust, _ host: String, _ port: Int) -> (URLSession.AuthChallengeDisposition, URLCredential?))?` to `SessionDelegate`, and invoke it at the top of `authenticate(didReceive:completionHandler:)` when `challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust`.
3. Update `WebDAVBackgroundSessionDelegate.swift` to delegate `NSURLAuthenticationMethodServerTrust` to `WebDAVServerTrustEvaluator`, defaulting `allowSelfSigned = true` (TOFU-enforced, never blind trust-all).
4. Update `WebDAVService.swift`:
   - Replace the dead `UserDefaults` `allowSelfSignedCertificates` gate with TOFU-backed `WebDAVServerTrustEvaluator`.
   - Track `private var lastPinnedCertificateFingerprint: String?` (guarded or on service queue) and expose `func consumeLastPinnedCertificateFingerprint() -> String?`.
   - In `connect(...)`, set `(provider.session.delegate as? SessionDelegate)?.serverTrustValidator` using `WebDAVServerTrustEvaluator`, capturing `lastError = decision.error` on mismatch so `verifyConnection` surfaces a clear certificate mismatch error.
   - In `testConnection(...)`, replace `URLSession.shared.upload` / `URLSession.shared.data` (lines 1354, 1371) with an ephemeral `URLSession` whose delegate uses the same `WebDAVServerTrustEvaluator`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests/LocalServerDiscoveryTests`
Expected: `** TEST SUCCEEDED **`

- [ ] **Step 5: Commit**

```bash
git add BackupFlow/Services/WebDAVServerTrustEvaluator.swift LocalPackages/FilesProvider/Sources/RemoteSession.swift BackupFlow/Services/WebDAVBackgroundSessionDelegate.swift BackupFlow/Services/WebDAVService.swift BackupFlowTests/LocalServerDiscoveryTests.swift
git commit -m "Ajan Ofisi: WebDAV TOFU SHA-256 sertifika doğrulamasını uçtan uca bağla

- Shield Ops & Arch Swift: WebDAVServerTrustEvaluator eklendi, FilesProvider RemoteSession, WebDAVBackgroundSessionDelegate ve WebDAVService TOFU doğrulamasına bağlandı.
- Test Guard: LocalServerDiscoveryTests altında salt-okunur prob ve sertifika değişimi (mismatch) birim testleri eklendi."
```

---

### Task 2: Discovery Domain Models, `Info.plist` Bonjour Types & `LANInterfaceInspector`

**Files:**
- Modify: `BackupFlow/Info.plist:48-55`
- Create: `BackupFlow/Services/Discovery/DiscoveryModels.swift`
- Create: `BackupFlow/Services/Discovery/LANInterfaceInspector.swift`
- Modify: `BackupFlowTests/LocalServerDiscoveryTests.swift`

**Interfaces:**
- Consumes: `BackupTarget` (`.ftp`, `.sftp`, `.webdav`).
- Produces:
  - `enum DiscoveryConfidence: Int, Comparable, Sendable, Hashable` (`.portOpenOnly = 1`, `.probeVerified = 2`, `.bonjour = 3`)
  - `enum DiscoveryTLSTrustStatus: Sendable, Hashable` (`.notApplicable`, `.trusted`, `.pinnedTOFU`, `.untrustedSelfSigned`, `.certificateMismatch`)
  - `struct DiscoveredEndpoint: Identifiable, Hashable, Sendable` (`id: String`, `target: BackupTarget`, `host: String`, `port: Int`, `usesHTTPS: Bool`, `webdavPath: String`, `confidence: DiscoveryConfidence`, `isProbableSFTP: Bool`, `tlsStatus: DiscoveryTLSTrustStatus`, `bonjourServiceType: String?`; static helper `normalizeWebDAVPath(_ raw: String?) -> String`)
  - `struct DiscoveredHost: Identifiable, Hashable, Sendable` (`id: String`, `ipAddress: String?`, `hostname: String?`, `displayName: String`, `endpoints: [DiscoveredEndpoint]`, `highestConfidence: DiscoveryConfidence`, `visibleEndpoints(includeUnverified: Bool) -> [DiscoveredEndpoint]`)
  - `struct LANInterfaceSnapshot: Sendable, Equatable` (`name: String`, `ipv4: String`, `netmask: String`, `isUp: Bool`, `isLoopback: Bool`)
  - `struct LANNetworkState: Sendable, Equatable` (`localIPv4: String?`, `subnetHosts: [String]`, `hasWiFiOrEthernet: Bool`, `isVPNActive: Bool`)
  - `enum LANInterfaceInspector`:
    - `static func currentNetworkState() -> LANNetworkState` (reads `getifaddrs`)
    - `static func analyze(interfaces: [LANInterfaceSnapshot]) -> LANNetworkState`

- [ ] **Step 1: Write failing tests for Bonjour plist list, WebDAV path normalization, and `/24` + degenerate netmask inspection**

Add to `BackupFlowTests/LocalServerDiscoveryTests.swift`:
```swift
    func testNormalizeWebDAVPathHandlesMissingAndTrailingSlashes() {
        // Review Focus #2
        XCTAssertEqual(DiscoveredEndpoint.normalizeWebDAVPath(nil), "/")
        XCTAssertEqual(DiscoveredEndpoint.normalizeWebDAVPath(""), "/")
        XCTAssertEqual(DiscoveredEndpoint.normalizeWebDAVPath("/"), "/")
        XCTAssertEqual(DiscoveredEndpoint.normalizeWebDAVPath("webdav"), "/webdav")
        XCTAssertEqual(DiscoveredEndpoint.normalizeWebDAVPath("/webdav/"), "/webdav")
        XCTAssertEqual(DiscoveredEndpoint.normalizeWebDAVPath("remote.php/webdav/"), "/remote.php/webdav")
    }

    func testLANInterfaceInspectorClampsWideMasksRejectsLinkLocalAndDetectsVPN() {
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
        let idxGateway = try! XCTUnwrap(state.subnetHosts.firstIndex(of: "192.168.1.1"))
        let idxTail = try! XCTUnwrap(state.subnetHosts.firstIndex(of: "192.168.1.187"))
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
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests/LocalServerDiscoveryTests`
Expected: FAIL (`Cannot find 'DiscoveredEndpoint'` / `Cannot find 'LANInterfaceInspector'`).

- [ ] **Step 3: Update `BackupFlow/Info.plist` and implement `DiscoveryModels.swift` & `LANInterfaceInspector.swift`**

1. Add `<string>_ssh._tcp</string>` under `NSBonjourServices` in `BackupFlow/Info.plist`.
2. Implement `BackupFlow/Services/Discovery/DiscoveryModels.swift` with the exact types in **Interfaces**. `normalizeWebDAVPath` trims whitespace, ensures a single leading `/`, strips trailing `/` when length > 1, and collapses `..` segments.
3. Implement `BackupFlow/Services/Discovery/LANInterfaceInspector.swift`:
   - `currentNetworkState()` enumerates `getifaddrs` (`defer { freeifaddrs(firstAddr) }`) for `AF_INET` interfaces and delegates to `analyze(interfaces:)`.
   - `analyze(interfaces:)`:
     - Marks `isVPNActive = true` if any active non-loopback `utun*`, `ipsec*`, `ppp*`, `tun*`, or `tap*` interface is present.
     - Selects the first active `en*` or `bridge*` interface whose IPv4 falls inside RFC 1918 (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, explicitly excluding `169.254.0.0/16`).
     - Computes `effectiveMask = max(parsedNetmaskUInt32, 0xFFFFFF00)` (clamping `/0`..`/24` to `/24`). If `~effectiveMask <= 1` (`/31` or `/32`), returns `subnetHosts = []`. Otherwise generates `(network + 1) ... (broadcast - 1)` excluding the device's own IP, ordered with priority last-octets (`[1, 2, 10, 20, 50, 100, 200, 250, 254]` + `deviceLastOctet ± 1...10`) first, followed by the remaining addresses in ascending numeric order.

- [ ] **Step 4: Run tests to verify they pass**

Run: `xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests/LocalServerDiscoveryTests`
Expected: `** TEST SUCCEEDED **`

- [ ] **Step 5: Commit**

```bash
git add BackupFlow/Info.plist BackupFlow/Services/Discovery/DiscoveryModels.swift BackupFlow/Services/Discovery/LANInterfaceInspector.swift BackupFlowTests/LocalServerDiscoveryTests.swift
git commit -m "Ajan Ofisi: Sunucu keşif veri modellerini, Info.plist Bonjour tiplerini ve LAN alt ağ analizcisini ekle

- Arch Swift: DiscoveryModels, LANInterfaceInspector (/24 sınırlandırma, VPN/hücresel tespiti, öncelikli IP sırası) ve Info.plist _ssh._tcp kaydı eklendi.
- Test Guard: WebDAV yol normalizasyonu ve /31-/32-/16 ağ maskesi birim testleri eklendi."
```

---

### Task 3: `DiscoveryAggregator` Actor (IP Deduplication, Late Bonjour Merge & Confidence Ranking)

**Files:**
- Create: `BackupFlow/Services/Discovery/DiscoveryAggregator.swift`
- Modify: `BackupFlowTests/LocalServerDiscoveryTests.swift`

**Interfaces:**
- Consumes: `DiscoveredHost`, `DiscoveredEndpoint`, `DiscoveryConfidence`, `DiscoveryTLSTrustStatus`.
- Produces:
  - `actor DiscoveryAggregator`:
    - `init()`
    - `func reset()`
    - `func upsertBonjour(serviceID: String, displayName: String, hostname: String?, resolvedIPv4: String?, endpoint: DiscoveredEndpoint) -> [DiscoveredHost]`
    - `func removeBonjour(serviceID: String) -> [DiscoveredHost]`
    - `func upsertProbeEndpoint(ipAddress: String, endpoint: DiscoveredEndpoint) -> [DiscoveredHost]`
    - `func snapshot() -> [DiscoveredHost]`

- [ ] **Step 1: Write failing tests for IP deduplication, late Bonjour IPv4 merge, `_sftp-ssh` vs `_ssh` precedence, and confidence sorting**

Add to `BackupFlowTests/LocalServerDiscoveryTests.swift`:
```swift
    func testDiscoveryAggregatorMergesLateBonjourResolutionAndUpgradesProbableSFTP() async {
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
        let sftpEndpoint = try! XCTUnwrap(merged.endpoints.first { $0.target == .sftp })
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
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests/LocalServerDiscoveryTests`
Expected: FAIL (`Cannot find 'DiscoveryAggregator' in scope`).

- [ ] **Step 3: Implement `DiscoveryAggregator.swift`**

Implement `BackupFlow/Services/Discovery/DiscoveryAggregator.swift`:
- Store raw Bonjour records by `serviceID` and raw probe endpoints by `(ipAddress, target, port)`, then recompute merged `[DiscoveredHost]` cleanly on every mutation (keeping state small—at most ~300 records—so recomputation is O(N) <0.2 ms and completely immune to stale ghost rows when `upsertBonjour` updates `resolvedIPv4` from `nil` to `"192.168.1.50"` or `removeBonjour` fires!).
- Grouping key: `resolvedIPv4` when present, otherwise normalized lowercase `hostname ?? displayName`.
- Endpoint merge rules for identical `(groupKey, target, port)`:
  - `confidence = max(a.confidence, b.confidence)`
  - `isProbableSFTP = a.isProbableSFTP && b.isProbableSFTP` (any explicit `_sftp-ssh._tcp` source sets `false`, clearing `"olası"`).
  - `webdavPath`: prefer non-`"/"` path over `"/"`.
  - `tlsStatus`: prefer informative TLS status (`.certificateMismatch` > `.untrustedSelfSigned` > `.pinnedTOFU` > `.trusted` > `.notApplicable`).
  - `host`: prefer IPv4 literal if resolved, otherwise `.local` hostname.
- Sort `DiscoveredHost` by `(highestConfidence descending, displayName/ipAddress localizedStandardCompare ascending)`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests/LocalServerDiscoveryTests`
Expected: `** TEST SUCCEEDED **`

- [ ] **Step 5: Commit**

```bash
git add BackupFlow/Services/Discovery/DiscoveryAggregator.swift BackupFlowTests/LocalServerDiscoveryTests.swift
git commit -m "Ajan Ofisi: IP bazlı sunucu tekilleştirme ve güven sıralaması aktörünü ekle

- Arch Swift: DiscoveryAggregator aktörü ile Bonjour ve aktif tarama sonuçlarının IP bazında tekilleştirilmesi ve güven katmanları eklendi.
- Test Guard: Geç çözümlenen Bonjour birleştirmesi ve _sftp-ssh/_ssh öncelik testleri eklendi."
```

---

### Task 4: Two-Stage Active Scanner (`TCPPortSweeper` + `ProtocolProbeVerifier`)

**Files:**
- Create: `BackupFlow/Services/Discovery/TCPPortSweeper.swift`
- Create: `BackupFlow/Services/Discovery/ProtocolProbeVerifier.swift`
- Modify: `BackupFlowTests/LocalServerDiscoveryTests.swift`

**Interfaces:**
- Consumes: `DiscoveredEndpoint`, `DiscoveryConfidence`, `DiscoveryTLSTrustStatus`, `WebDAVServerTrustEvaluator`, `WebDAVProbeTLSInspection`.
- Produces:
  - `enum TCPConnectOutcome: Sendable, Equatable` (`.open`, `.closedOrTimeout`, `.localNetworkDenied`)
  - `typealias TCPPortConnector = @Sendable (_ host: String, _ port: Int, _ timeout: TimeInterval) async -> TCPConnectOutcome`
  - `struct TCPPortSweeper: Sendable`:
    - `static let defaultPorts = [21, 22, 80, 443, 8080, 5005, 5006]`
    - `init(ports: [Int] = Self.defaultPorts, maxConcurrency: Int = 80, timeout: TimeInterval = 0.4, connector: @escaping TCPPortConnector = Self.liveConnector)`
    - `func sweep(hosts: [String], onProgress: @escaping @Sendable (_ completed: Int, _ total: Int) async -> Void, onOpenPort: @escaping @Sendable (_ ip: String, _ port: Int) async -> Void, onPermissionDenied: @escaping @Sendable () async -> Void) async`
  - `struct WebDAVHTTPProbeResponse: Sendable` (`statusCode: Int`, `headers: [String: String]`, `tlsStatus: DiscoveryTLSTrustStatus`)
  - `protocol ProtocolProbeTransport: Sendable`:
    - `func readGreetingBanner(host: String, port: Int, maxBytes: Int, timeout: TimeInterval) async -> String?`
    - `func sendHTTPProbe(method: String, url: URL, headers: [String: String], timeout: TimeInterval) async -> WebDAVHTTPProbeResponse?`
  - `struct ProtocolProbeVerifier: Sendable`:
    - `static let candidateWebDAVPaths = ["/", "/webdav", "/dav", "/remote.php/webdav", "/remote.php/dav"]`
    - `init(transport: any ProtocolProbeTransport = LiveProtocolProbeTransport(), timeout: TimeInterval = 1.5)`
    - `func verify(ip: String, port: Int) async -> DiscoveredEndpoint`
    - `func checkWebDAVTLSOnly(host: String, port: Int, path: String) async -> DiscoveryTLSTrustStatus`

- [ ] **Step 1: Write failing tests for TCP sweeper concurrency/permission abort and FTP/SSH/WebDAV verification rules**

Add to `BackupFlowTests/LocalServerDiscoveryTests.swift`:
```swift
    private struct MockProbeTransport: ProtocolProbeTransport {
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
        // Review Focus #1:
        // - 192.168.1.1:80 router returns 200 HTML / 405 on PROPFIND -> .portOpenOnly (filtered out!)
        // - 192.168.1.50:5006 NAS returns 401 (no DAV:) on "/" but DAV: 1,2 on "/webdav" with self-signed TLS -> "/webdav" + .untrustedSelfSigned
        // - 192.168.1.120:8080 Nextcloud returns 401 + WWW-Authenticate on both /remote.php/webdav and /remote.php/dav -> picks /remote.php/webdav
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
                if method == "PROPFIND" {
                    return WebDAVHTTPProbeResponse(statusCode: 401, headers: ["WWW-Authenticate": "Basic realm=\"Nextcloud\""], tlsStatus: .notApplicable)
                }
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
            func add(_ ip: String, _ p: Int) { opened.append((ip, p)) }
            func progress(_ c: Int, _ t: Int) { finalProgress = (c, t) }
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
    }
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests/LocalServerDiscoveryTests`
Expected: FAIL (`Cannot find 'TCPPortSweeper'` / `Cannot find 'ProtocolProbeVerifier'`).

- [ ] **Step 3: Implement `TCPPortSweeper.swift` and `ProtocolProbeVerifier.swift`**

1. Create `BackupFlow/Services/Discovery/TCPPortSweeper.swift`:
   - Flatten `(host, port)` pairs preserving `hosts` priority order.
   - Use `withTaskGroup` capped at `maxConcurrency` (sliding window: seed up to `maxConcurrency` tasks, spawn next as each finishes, respecting `Task.isCancelled`).
   - `liveConnector`: uses `NWConnection(host: .init(host), port: .init(rawValue: UInt16(port))!, using: .tcp)` with a thread-safe single-resume lock and `timeout` timer; checks `connection.currentPath?.unsatisfiedReason == .localNetworkDenied` and `.waiting(.dns(-65570))` to return `.localNetworkDenied`. When `.localNetworkDenied` occurs, invoke `onPermissionDenied()` and cancel remaining sweep tasks immediately.
2. Create `BackupFlow/Services/Discovery/ProtocolProbeVerifier.swift`:
   - `LiveProtocolProbeTransport`:
     - `readGreetingBanner`: opens `NWConnection`, calls `receive(minimumIncompleteLength: 1, maximumLength: maxBytes)` once upon `.ready` with `timeout`, cancels connection immediately.
     - `sendHTTPProbe`: uses a shared `ephemeral` `URLSession` (`timeoutIntervalForRequest = timeout`, zero cookies/credentials) with a custom delegate that:
       - Uses `WebDAVServerTrustEvaluator().inspectDiscoveryProbeTrust(...)` on `NSURLAuthenticationMethodServerTrust` and completes with `URLCredential(trust: serverTrust)` so read-only headers can be inspected while recording `DiscoveryTLSTrustStatus` per task.
       - Rejects cross-host HTTP redirects in `willPerformHTTPRedirection` (only same-host, same-port path redirects allowed, e.g. `/webdav` -> `/webdav/`).
       - Returns `.performDefaultHandling` with `nil` on HTTP Basic/Digest auth challenges so `401 + WWW-Authenticate` comes back immediately.
   - `verify(ip:port:)`:
     - Port `21`: greeting lines contain a line starting with `"220 "` or `"220-"` → `.probeVerified` FTP; else `.portOpenOnly`.
     - Port `22`: greeting lines contain a line starting with `"SSH-2."` → `.probeVerified` SFTP (`isProbableSFTP = true`); else `.portOpenOnly`.
     - Ports `80, 443, 8080, 5005, 5006` (`usesHTTPS = (port == 443 || port == 5006)`): iterate `candidateWebDAVPaths`. Track strong match (`DAV` header present or `PROPFIND` `207`) vs weak match (`PROPFIND` `401` + non-empty `WWW-Authenticate` header). Return immediately on the first strong match; if `/` only produced a weak `401` match, continue checking subpaths in case a subpath produces a strong `DAV:`/`207` match, then fall back to the first weak match; if neither matched, return `.portOpenOnly`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests/LocalServerDiscoveryTests`
Expected: `** TEST SUCCEEDED **`

- [ ] **Step 5: Commit**

```bash
git add BackupFlow/Services/Discovery/TCPPortSweeper.swift BackupFlow/Services/Discovery/ProtocolProbeVerifier.swift BackupFlowTests/LocalServerDiscoveryTests.swift
git commit -m "Ajan Ofisi: İki aşamalı TCP port tarayıcı ve FTP/SSH/WebDAV protokol doğrulayıcısını ekle

- Arch Swift & Shield Ops: TCPPortSweeper (80 eşzamanlı, 400ms timeout) ve ProtocolProbeVerifier (FTP 220, SSH-2.0, 5 yollu WebDAV OPTIONS/PROPFIND + salt-okunur TLS kontrolü) eklendi.
- Test Guard: Modem eleme, Nextcloud yol önceliği ve alt yol yükseltme birim testleri eklendi."
```

---

### Task 5: `BonjourDiscoveryScanner` & `LocalServerDiscoveryService` Orchestrator

**Files:**
- Create: `BackupFlow/Services/Discovery/BonjourDiscoveryScanner.swift`
- Modify: `BackupFlow/Services/LocalServerDiscoveryService.swift`
- Modify: `BackupFlowTests/LocalServerDiscoveryTests.swift`

**Interfaces:**
- Consumes: `LANInterfaceInspector`, `TCPPortSweeper`, `ProtocolProbeVerifier`, `DiscoveryAggregator`, `DiscoveredHost`, `DiscoveredEndpoint`.
- Produces:
  - `struct BonjourRawService: Sendable, Equatable` (`id: String`, `name: String`, `serviceType: String`, `domain: String`, `webdavPath: String`, `resolvedHost: String?`, `resolvedIPv4: String?`, `resolvedPort: Int?`)
  - `final class BonjourDiscoveryScanner` (`@MainActor`):
    - `static let supportedServiceTypes = ["_ftp._tcp", "_sftp-ssh._tcp", "_ssh._tcp", "_webdav._tcp", "_webdavs._tcp"]`
    - Starts/cancels `NWBrowser` per service type, extracts `path` from `NWBrowser.Result.Metadata.bonjour` (`NWTXTRecord`), detects `.waiting(.dns(-65570))` policy denial, and resolves discovered services in background (`2.5 s` timeout) preferring IPv4 literal when available.
  - `@MainActor @Observable final class LocalServerDiscoveryService`:
    - `static let supportedServiceTypes = BonjourDiscoveryScanner.supportedServiceTypes`
    - `private(set) var hosts: [DiscoveredHost] = []`
    - `private(set) var isScanning: Bool = false`
    - `private(set) var activeScanProgress: Double = 0` (`0.0 ... 1.0`)
    - `private(set) var permissionDenied: Bool = false`
    - `private(set) var hasWiFiOrEthernet: Bool = true`
    - `private(set) var isVPNActive: Bool = false`
    - `private(set) var lastErrorMessage: String?`
    - `func visibleHosts(includeUnverified: Bool) -> [DiscoveredHost]`
    - `var hiddenUnverifiedHostCount: Int { get }`
    - `func startDiscovery()`
    - `func stopDiscovery()`
    - Preserves static helpers `targetInfo(for:)` (updated so `"_ssh._tcp"` returns `(.sftp, 22, false)`) and `fallbackHostName(for:)` so existing `BackupFlowTests` pass unbroken, and temporarily retains `struct DiscoveredServer`, `var discoveredServers: [DiscoveredServer] { [] }`, and `func resolve(_ server: DiscoveredServer) async -> (host: String, port: Int)` until Task 6 replaces `LocalServerDiscoverySheet` and `BackupFormModel.applyDiscoveredServer`.

- [ ] **Step 1: Write failing orchestrator tests (Wi-Fi missing skips active scan, `_ssh._tcp` targetInfo, streaming aggregation)**

Add to `BackupFlowTests/LocalServerDiscoveryTests.swift`:
```swift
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
        // Off Wi-Fi (cellular only): sets hasWiFiOrEthernet = false, finishes active scan immediately
        let offlineService = LocalServerDiscoveryService(
            networkInspector: { LANNetworkState(localIPv4: nil, subnetHosts: [], hasWiFiOrEthernet: false, isVPNActive: false) },
            enableBonjour: false
        )
        offlineService.startDiscovery()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(offlineService.hasWiFiOrEthernet)
        XCTAssertFalse(offlineService.isScanning)

        // On Wi-Fi with mocked sweeper + verifier: streams verified host and hides portOpenOnly host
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
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests/LocalServerDiscoveryTests`
Expected: FAIL (`Extra arguments in LocalServerDiscoveryService.init` / missing properties).

- [ ] **Step 3: Implement `BonjourDiscoveryScanner.swift` and rewrite `LocalServerDiscoveryService.swift`**

1. Create `BackupFlow/Services/Discovery/BonjourDiscoveryScanner.swift`:
   - Browses all 5 `supportedServiceTypes` with `domain: nil` (`includePeerToPeer = true`).
   - In `stateUpdateHandler`, catches `.failed(let error)` and `.waiting(let error)`: if `error == .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))` (`-65570`), invokes `onPermissionDenied()`.
   - In `browseResultsChangedHandler`, parses `result.metadata` (`case .bonjour(let txt): txt["path"]`) via `DiscoveredEndpoint.normalizeWebDAVPath`, emits unresolved service immediately so UI displays Bonjour hits with 0 ms latency, and kicks off background endpoint resolution (`NWConnection` to `.service(...)`, `2.5 s` timeout, extracting clean IPv4 without `%interface` zone suffix) + `verifier.checkWebDAVTLSOnly` when `serviceType == "_webdavs._tcp"`.
2. Rewrite `BackupFlow/Services/LocalServerDiscoveryService.swift`:
   - Inject default `networkInspector`, `sweeper`, `verifier`, and `enableBonjour: Bool = true` in `init(...)` so `LocalServerDiscoveryService()` zero-arg call in production views stays unchanged.
   - Coordinate Stage 1 `sweeper.sweep` feeding an async verification task pool (capped at 16 concurrent `verifier.verify` tasks) that streams into `DiscoveryAggregator` and updates `hosts` + `activeScanProgress` smoothly on `@MainActor`.
   - Cancel active `Task`s and `BonjourDiscoveryScanner` cleanly in `stopDiscovery()`.

- [ ] **Step 4: Run tests (both new suite and existing `BackupFlowTests`) to verify they pass**

Run: `xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests/LocalServerDiscoveryTests`
Expected: `** TEST SUCCEEDED **`

- [ ] **Step 5: Commit**

```bash
git add BackupFlow/Services/Discovery/BonjourDiscoveryScanner.swift BackupFlow/Services/LocalServerDiscoveryService.swift BackupFlowTests/LocalServerDiscoveryTests.swift
git commit -m "Ajan Ofisi: Bonjour otomatik çözümleyici ve hibrit yerel ağ keşif orkestratörünü kur

- Arch Swift: BonjourDiscoveryScanner (TXT path okuma, .waiting izin yakalama, otomatik IPv4 çözümleme) ve LocalServerDiscoveryService hibrit akışı tamamlandı.
- Test Guard: Hücresel/VPN durumu ve canlı akış orkestrasyon testleri eklendi."
```

---

### Task 6: Form Integration, Streaming `LocalServerDiscoverySheet` UI, WebDAV TOFU Alert & 12-Language Localizations

**Files:**
- Modify: `BackupFlow/Services/LocalServerDiscoveryService.swift` (remove temporary `DiscoveredServer` shim once callers are migrated)
- Modify: `BackupFlow/Views/Backup/BackupFormModel.swift:303-325,425-479`
- Modify: `BackupFlow/Views/Backup/LocalServerDiscoverySheet.swift`
- Modify: `BackupFlow/Views/Backup/BackupView.swift:80-85,187-203,659-667`
- Modify: `BackupFlow/{ar,de,en,es,fr,hi,ja,ko,pt,ru,tr,zh}.lproj/Localizable.strings`
- Modify: `BackupFlowTests/LocalServerDiscoveryTests.swift`

**Interfaces:**
- Consumes: `LocalServerDiscoveryService`, `DiscoveredHost`, `DiscoveredEndpoint`, `DiscoveryConfidence`, `DiscoveryTLSTrustStatus`, `WebDAVService.consumeLastPinnedCertificateFingerprint()`.
- Produces:
  - `BackupFormModel.applyDiscoveredEndpoint(_ endpoint: DiscoveredEndpoint)`:
    - Sets `selectedTarget = endpoint.target`
    - `.ftp`: `ftpHost = endpoint.host`, `ftpPort = "\(endpoint.port)"`
    - `.sftp`: `sftpHost = endpoint.host`, `sftpPort = "\(endpoint.port)"`
    - `.webdav`: `let scheme = endpoint.usesHTTPS ? "https" : "http"`, `let pathPart = endpoint.webdavPath == "/" ? "" : endpoint.webdavPath`, `webdavURL = "\(scheme)://\(endpoint.host)\(pathPart)"`, `webdavPort = "\(endpoint.port)"`
  - `BackupFormModel.ConnectionTestResult.newWebDAVCertificateFingerprint: String?`
  - Redesigned `LocalServerDiscoverySheet(onSelectEndpoint: (DiscoveredEndpoint) -> Void, onSelectSavedProfile: (SavedServerProfile) -> Void)`

- [ ] **Step 1: Write failing tests for `BackupFormModel.applyDiscoveredEndpoint` (FTP, SFTP, root WebDAV, Nextcloud subpath WebDAV)**

Add to `BackupFlowTests/LocalServerDiscoveryTests.swift`:
```swift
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
    }
```

- [ ] **Step 2: Run test to verify it fails**

Run: `xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests/LocalServerDiscoveryTests/testBackupFormModelAppliesDiscoveredEndpointWithWebDAVSubpath`
Expected: FAIL (`Value of type 'BackupFormModel' has no member 'applyDiscoveredEndpoint'`).

- [ ] **Step 3: Implement `BackupFormModel`, `LocalServerDiscoverySheet`, `BackupView`, and 12-language `Localizable.strings`**

1. **`BackupFormModel.swift`:**
   - Implement `applyDiscoveredEndpoint(_ endpoint: DiscoveredEndpoint)` as specified in **Interfaces**.
   - Add `let newWebDAVCertificateFingerprint: String?` to `ConnectionTestResult` (populated from `WebDAVService.shared.consumeLastPinnedCertificateFingerprint()` on successful `.webdav` testConnection, `nil` elsewhere).
2. **`LocalServerDiscoverySheet.swift`:**
   - Observe `@Environment(\.accessibilityReduceMotion) private var reduceMotion` and `@State private var showUnverifiedPorts = false`.
   - **Top Status Banners Section** (rendered only when applicable):
     - `discovery.permissionDenied`: warning card (`DesignSystem.Colors.error` / `warning`) + `"backup.discovery.open_settings".localized` button opening `UIApplication.openSettingsURLString`.
     - `!discovery.hasWiFiOrEthernet`: `"backup.discovery.no_wifi".localized` banner.
     - `discovery.hasWiFiOrEthernet && discovery.isVPNActive`: `"backup.discovery.vpn_active".localized` banner.
   - **Section Header & Streaming Progress:**
     - Header displays `"backup.discovery.local_devices".localized` alongside live scan progress (`Int(discovery.activeScanProgress * 100)%` with `.monospacedDigit()` + compact `ProgressView` while `discovery.isScanning`).
   - **Host Rows (`discovery.visibleHosts(includeUnverified: showUnverifiedPorts)`):**
     - Title (`host.displayName`) + secondary IP/hostname subtitle (`font(.caption.monospaced())` when distinct).
     - Protocol chips (`FlowLayout` or wrapping horizontal/vertical stack using `DashboardTheme` protocol colors):
       - Label includes protocol (`FTP`, `WebDAV`, or `"backup.discovery.probable_sftp".localized` when `endpoint.isProbableSFTP` else `SFTP`), `:port` (`.monospacedDigit()`), and non-root `endpoint.webdavPath`.
       - Confidence/source indicator: `"Bonjour"` badge for `.bonjour`, checkmark `✓` (`"backup.discovery.verified".localized`) for `.probeVerified` (non-probable), `"backup.discovery.unverified_port".localized` for `.portOpenOnly`.
       - TLS badge: `"backup.discovery.untrusted_cert".localized` (`DesignSystem.Colors.warning`) for `.untrustedSelfSigned` and `"backup.discovery.cert_mismatch".localized` (`DesignSystem.Colors.error`) for `.certificateMismatch`.
     - Interaction: if a host has **1 visible endpoint**, tapping anywhere on the row selects it and dismisses; if **2+ visible endpoints**, each protocol chip is an explicit `Button` (`buttonStyle(.plain)`) that selects that specific endpoint and dismisses.
   - **Empty / Toggle Footer Controls:**
     - When `!discovery.isScanning` and visible hosts are empty, show clear `"backup.discovery.empty".localized` state (no infinite spinner).
     - When `discovery.hiddenUnverifiedHostCount > 0 || showUnverifiedPorts`, show a `Toggle` (`"backup.discovery.show_all_ports".localized(with: discovery.hiddenUnverifiedHostCount)`).
   - Keep `SavedServerProfile` section intact below.
3. **`BackupView.swift`:**
   - Update `.sheet(isPresented: $showingLocalServerDiscovery)` to call `form.applyDiscoveredEndpoint(endpoint)`.
   - Add WebDAV TOFU first-pin alert (`webdav.certificate_pinned_title` / `webdav.certificate_pinned_message`) parallel to `showingSFTPHostKeyAlert` when `result.newWebDAVCertificateFingerprint` is non-nil.
4. **12-Language Localizations (`ar, de, en, es, fr, hi, ja, ko, pt, ru, tr, zh`):**
   - Update `backup.discovery.local_devices`, `backup.discovery.footer` and add:
     - `backup.discovery.scanning_progress` (`"Scanning %d%%"` / `"Taranıyor %%%d"`)
     - `backup.discovery.empty`
     - `backup.discovery.permission_denied`
     - `backup.discovery.open_settings`
     - `backup.discovery.no_wifi`
     - `backup.discovery.vpn_active`
     - `backup.discovery.verified`
     - `backup.discovery.bonjour`
     - `backup.discovery.probable_sftp` (`"SSH/SFTP probable"` / `"SSH/SFTP olası"`)
     - `backup.discovery.untrusted_cert` (`"Untrusted Certificate"` / `"Güvenilmeyen Sertifika"`)
     - `backup.discovery.cert_mismatch` (`"Certificate Changed"` / `"Sertifika Değişti"`)
     - `backup.discovery.unverified_port` (`"Open Port"` / `"Açık Port"`)
     - `backup.discovery.show_all_ports` (`"Show unverified open ports (%d)"` / `"Tümünü göster (doğrulanmamış %d cihaz)"`)
     - `webdav.certificate_pinned_title`
     - `webdav.certificate_pinned_message`

- [ ] **Step 4: Run localization validator and full `BackupFlowTests` suite**

Run: `./validate_localizations.sh && xcodebuild test -project BackupFlow.xcodeproj -scheme BackupFlow -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:BackupFlowTests`
Expected: Localization validation reports 0 missing keys across all 12 languages, and `xcodebuild` prints `** TEST SUCCEEDED **`.

- [ ] **Step 5: Commit**

```bash
git add BackupFlow/Views/Backup/BackupFormModel.swift BackupFlow/Views/Backup/LocalServerDiscoverySheet.swift BackupFlow/Views/Backup/BackupView.swift BackupFlow/*.lproj/Localizable.strings BackupFlowTests/LocalServerDiscoveryTests.swift
git commit -m "Ajan Ofisi: Canlı yerel ağ keşif arayüzünü, form doldurma akışını ve 12 dil çevirilerini tamamla

- Arch Swift & Care Hero: LocalServerDiscoverySheet (izin/Wi-Fi/VPN bantları, çoklu protokol rozetleri, sertifika uyarıları, Tümünü Göster filtresi), BackupFormModel WebDAV alt yol doldurma ve 12 dil Localizable.strings güncellendi.
- Test Guard: Form doldurma testleri ve tüm BackupFlowTests paketi doğrulandı."
```
