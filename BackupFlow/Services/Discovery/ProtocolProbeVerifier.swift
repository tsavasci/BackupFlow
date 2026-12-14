import Foundation
import Network

struct WebDAVHTTPProbeResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let tlsStatus: DiscoveryTLSTrustStatus

    func headerValue(for name: String) -> String? {
        let needle = name.lowercased()
        return headers.first { $0.key.lowercased() == needle }?.value
    }
}

protocol ProtocolProbeTransport: Sendable {
    func readGreetingBanner(host: String, port: Int, maxBytes: Int, timeout: TimeInterval) async -> String?
    func sendHTTPProbe(method: String, url: URL, headers: [String: String], timeout: TimeInterval) async -> WebDAVHTTPProbeResponse?
}

final class LiveProtocolProbeTransport: NSObject, ProtocolProbeTransport, @unchecked Sendable {
    private final class DelegateHandler: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
        private let evaluator = WebDAVServerTrustEvaluator()
        private let lock = NSLock()
        private var tlsStatusByTaskID: [Int: DiscoveryTLSTrustStatus] = [:]
        private var tlsStatusByEndpoint: [String: DiscoveryTLSTrustStatus] = [:]

        func consumeTLSStatus(for taskID: Int, endpointKey: String, isHTTPS: Bool) -> DiscoveryTLSTrustStatus {
            lock.lock()
            defer { lock.unlock() }
            if let recorded = tlsStatusByTaskID.removeValue(forKey: taskID) {
                return recorded
            }
            if let cached = tlsStatusByEndpoint[endpointKey] {
                return cached
            }
            return isHTTPS ? .trusted : .notApplicable
        }

        private func recordTLSStatus(_ status: DiscoveryTLSTrustStatus, for taskID: Int, endpointKey: String) {
            lock.lock()
            tlsStatusByTaskID[taskID] = status
            tlsStatusByEndpoint[endpointKey] = status
            lock.unlock()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            let method = challenge.protectionSpace.authenticationMethod
            if method == NSURLAuthenticationMethodServerTrust,
               let serverTrust = challenge.protectionSpace.serverTrust {
                let host = challenge.protectionSpace.host
                let port = challenge.protectionSpace.port
                let inspection = evaluator.inspectDiscoveryProbeTrust(
                    serverTrust,
                    host: host,
                    port: port
                )
                let endpointKey = "\(host.lowercased()):\(port)"
                recordTLSStatus(
                    DiscoveryTLSTrustStatus(probeInspection: inspection),
                    for: task.taskIdentifier,
                    endpointKey: endpointKey
                )
                // Read-only unauthenticated discovery probe: inspect WebDAV headers without writing to Keychain.
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
                return
            }

            // Never supply credentials during discovery; let 401 + WWW-Authenticate return immediately.
            completionHandler(.performDefaultHandling, nil)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let originalURL = task.originalRequest?.url,
                  let redirectURL = request.url,
                  LiveProtocolProbeTransport.isAllowedSameOriginRedirect(originalURL: originalURL, redirectURL: redirectURL) else {
                // Block cross-host, cross-port, or scheme-changing redirects.
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    static func isAllowedSameOriginRedirect(originalURL: URL, redirectURL: URL) -> Bool {
        guard let origHost = originalURL.host?.lowercased(),
              let redirHost = redirectURL.host?.lowercased(),
              origHost == redirHost,
              effectivePort(for: originalURL) == effectivePort(for: redirectURL),
              originalURL.scheme?.lowercased() == redirectURL.scheme?.lowercased() else {
            return false
        }
        return true
    }

    private static func effectivePort(for url: URL) -> Int {
        if let port = url.port { return port }
        return url.scheme?.lowercased() == "https" ? 443 : 80
    }

    private let delegateHandler = DelegateHandler()
    private let session: URLSession

    override init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 2
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config, delegate: delegateHandler, delegateQueue: nil)
        super.init()
    }

    deinit {
        session.invalidateAndCancel()
    }

    func readGreetingBanner(host: String, port: Int, maxBytes: Int, timeout: TimeInterval) async -> String? {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            return nil
        }

        final class BannerGate: @unchecked Sendable {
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

        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "com.backupflow.discovery.banner")

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let gate = BannerGate()

                @Sendable func finish(_ text: String?) {
                    guard gate.claim() else { return }
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    continuation.resume(returning: text)
                }

                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.receive(minimumIncompleteLength: 1, maximumLength: maxBytes) { data, _, _, _ in
                            guard let data, !data.isEmpty else {
                                finish(nil)
                                return
                            }
                            let decoded = String(decoding: data, as: UTF8.self)
                            finish(decoded)
                        }
                    case .failed, .cancelled:
                        finish(nil)
                    default:
                        break
                    }
                }

                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    finish(nil)
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    func sendHTTPProbe(
        method: String,
        url: URL,
        headers: [String: String],
        timeout: TimeInterval
    ) async -> WebDAVHTTPProbeResponse? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("close", forHTTPHeaderField: "Connection")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let isHTTPS = url.scheme?.lowercased() == "https"
        let endpointKey = "\((url.host ?? "").lowercased()):\(Self.effectivePort(for: url))"
        let taskBoxLock = NSLock()
        nonisolated(unsafe) var createdTaskID: Int?
        nonisolated(unsafe) var activeTask: URLSessionDataTask?

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task = session.dataTask(with: request) { [delegateHandler] _, response, _ in
                    var taskID = 0
                    taskBoxLock.lock()
                    taskID = createdTaskID ?? 0
                    taskBoxLock.unlock()

                    let tlsStatus = delegateHandler.consumeTLSStatus(
                        for: taskID,
                        endpointKey: endpointKey,
                        isHTTPS: isHTTPS
                    )
                    guard let http = response as? HTTPURLResponse else {
                        continuation.resume(returning: nil)
                        return
                    }

                    var normalizedHeaders: [String: String] = [:]
                    for (k, v) in http.allHeaderFields {
                        normalizedHeaders["\(k)"] = "\(v)"
                    }
                    continuation.resume(
                        returning: WebDAVHTTPProbeResponse(
                            statusCode: http.statusCode,
                            headers: normalizedHeaders,
                            tlsStatus: tlsStatus
                        )
                    )
                }
                taskBoxLock.lock()
                createdTaskID = task.taskIdentifier
                activeTask = task
                taskBoxLock.unlock()
                task.resume()
            }
        } onCancel: {
            taskBoxLock.lock()
            let toCancel = activeTask
            taskBoxLock.unlock()
            toCancel?.cancel()
        }
    }
}

struct ProtocolProbeVerifier: Sendable {
    static let candidateWebDAVPaths = [
        "/",
        "/webdav",
        "/dav",
        "/remote.php/webdav",
        "/remote.php/dav"
    ]

    let transport: any ProtocolProbeTransport
    let timeout: TimeInterval

    init(
        transport: any ProtocolProbeTransport = LiveProtocolProbeTransport(),
        timeout: TimeInterval = 1.5
    ) {
        self.transport = transport
        self.timeout = timeout
    }

    func verify(ip: String, port: Int) async -> DiscoveredEndpoint {
        switch port {
        case 21:
            return await verifyFTP(ip: ip, port: port)
        case 22:
            return await verifySSH(ip: ip, port: port)
        default:
            return await verifyWebDAV(ip: ip, port: port)
        }
    }

    func checkWebDAVTLSOnly(host: String, port: Int, path: String) async -> DiscoveryTLSTrustStatus {
        let normalizedPath = DiscoveredEndpoint.normalizeWebDAVPath(path)
        guard let url = makeURL(scheme: "https", host: host, port: port, path: normalizedPath) else {
            return .untrustedSelfSigned
        }
        guard let response = await transport.sendHTTPProbe(
            method: "OPTIONS",
            url: url,
            headers: [:],
            timeout: timeout
        ) else {
            return .notApplicable
        }
        return response.tlsStatus
    }

    private func verifyFTP(ip: String, port: Int) async -> DiscoveredEndpoint {
        let banner = await transport.readGreetingBanner(host: ip, port: port, maxBytes: 512, timeout: timeout)
        let isFTP = Self.hasFTPBanner(banner)
        return DiscoveredEndpoint(
            id: "\(ip)|FTP|\(port)",
            target: .ftp,
            host: ip,
            port: port,
            usesHTTPS: false,
            webdavPath: "/",
            confidence: isFTP ? .probeVerified : .portOpenOnly,
            isProbableSFTP: false,
            tlsStatus: .notApplicable
        )
    }

    private func verifySSH(ip: String, port: Int) async -> DiscoveredEndpoint {
        let banner = await transport.readGreetingBanner(host: ip, port: port, maxBytes: 256, timeout: timeout)
        let isSSH = Self.hasSSHBanner(banner)
        return DiscoveredEndpoint(
            id: "\(ip)|SFTP|\(port)",
            target: .sftp,
            host: ip,
            port: port,
            usesHTTPS: false,
            webdavPath: "/",
            confidence: isSSH ? .probeVerified : .portOpenOnly,
            isProbableSFTP: isSSH,
            tlsStatus: .notApplicable
        )
    }

    private func verifyWebDAV(ip: String, port: Int) async -> DiscoveredEndpoint {
        let usesHTTPS = (port == 443 || port == 5006)
        let scheme = usesHTTPS ? "https" : "http"

        var firstWeakMatch: (path: String, tls: DiscoveryTLSTrustStatus)?
        var observedTLS: DiscoveryTLSTrustStatus = .notApplicable

        for candidatePath in Self.candidateWebDAVPaths {
            if Task.isCancelled { break }
            guard let url = makeURL(scheme: scheme, host: ip, port: port, path: candidatePath) else {
                continue
            }

            // 1. OPTIONS check for DAV: header
            guard let optionsResp = await transport.sendHTTPProbe(
                method: "OPTIONS",
                url: url,
                headers: [:],
                timeout: timeout
            ) else {
                // Connection/TLS timed out on this port; avoid retrying 4 more subpaths on an unresponsive HTTP server
                break
            }
            observedTLS = max(observedTLS, optionsResp.tlsStatus)

            if Self.hasDAVHeader(optionsResp) {
                return DiscoveredEndpoint(
                    id: "\(ip)|WebDAV|\(port)",
                    target: .webdav,
                    host: ip,
                    port: port,
                    usesHTTPS: usesHTTPS,
                    webdavPath: candidatePath,
                    confidence: .probeVerified,
                    isProbableSFTP: false,
                    tlsStatus: observedTLS
                )
            }

            // Skip PROPFIND if a subpath already returned 404 Not Found on OPTIONS
            if candidatePath != "/" && optionsResp.statusCode == 404 {
                continue
            }

            // 2. Fallback PROPFIND Depth: 0
            if let propfindResp = await transport.sendHTTPProbe(
                method: "PROPFIND",
                url: url,
                headers: ["Depth": "0"],
                timeout: timeout
            ) {
                observedTLS = max(observedTLS, propfindResp.tlsStatus)
                if propfindResp.statusCode == 207 || Self.hasDAVHeader(propfindResp) {
                    return DiscoveredEndpoint(
                        id: "\(ip)|WebDAV|\(port)",
                        target: .webdav,
                        host: ip,
                        port: port,
                        usesHTTPS: usesHTTPS,
                        webdavPath: candidatePath,
                        confidence: .probeVerified,
                        isProbableSFTP: false,
                        tlsStatus: observedTLS
                    )
                }

                let wwwAuth = propfindResp.headerValue(for: "WWW-Authenticate")?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if propfindResp.statusCode == 401 && !wwwAuth.isEmpty && firstWeakMatch == nil {
                    // Record the first weak 401+WWW-Authenticate match (e.g. "/" on Synology :5006 or "/remote.php/webdav"
                    // on Nextcloud where "/" returned 200/405), and keep scanning only in case a later subpath returns explicit DAV: or 207.
                    firstWeakMatch = (candidatePath, observedTLS)
                }
            }
        }

        if let weak = firstWeakMatch {
            return DiscoveredEndpoint(
                id: "\(ip)|WebDAV|\(port)",
                target: .webdav,
                host: ip,
                port: port,
                usesHTTPS: usesHTTPS,
                webdavPath: weak.path,
                confidence: .probeVerified,
                isProbableSFTP: false,
                tlsStatus: max(observedTLS, weak.tls)
            )
        }

        return DiscoveredEndpoint(
            id: "\(ip)|WebDAV|\(port)",
            target: .webdav,
            host: ip,
            port: port,
            usesHTTPS: usesHTTPS,
            webdavPath: "/",
            confidence: .portOpenOnly,
            isProbableSFTP: false,
            tlsStatus: observedTLS
        )
    }

    private func makeURL(scheme: String, host: String, port: Int, path: String) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        if (scheme == "http" && port != 80) || (scheme == "https" && port != 443) {
            components.port = port
        }
        components.path = path.hasPrefix("/") ? path : "/\(path)"
        return components.url
    }

    private static func hasFTPBanner(_ banner: String?) -> Bool {
        guard let banner else { return false }
        let lines = banner.split(whereSeparator: \.isNewline)
        return lines.contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed == "220" || trimmed.hasPrefix("220 ") || trimmed.hasPrefix("220-")
        }
    }

    private static func hasSSHBanner(_ banner: String?) -> Bool {
        guard let banner else { return false }
        let lines = banner.split(whereSeparator: \.isNewline)
        return lines.contains { line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("SSH-2.")
        }
    }

    private static func hasDAVHeader(_ response: WebDAVHTTPProbeResponse) -> Bool {
        guard let dav = response.headerValue(for: "DAV") else { return false }
        return !dav.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
