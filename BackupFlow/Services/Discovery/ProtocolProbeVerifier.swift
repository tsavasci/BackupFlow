import Foundation
import Network
import Security

nonisolated struct WebDAVHTTPProbeResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let tlsStatus: DiscoveryTLSTrustStatus

    func headerValue(for name: String) -> String? {
        let needle = name.lowercased()
        return headers.first { $0.key.lowercased() == needle }?.value
    }
}

nonisolated protocol ProtocolProbeTransport: Sendable {
    func readGreetingBanner(host: String, port: Int, maxBytes: Int, timeout: TimeInterval) async -> String?
    func sendHTTPProbe(method: String, url: URL, headers: [String: String], timeout: TimeInterval) async -> WebDAVHTTPProbeResponse?
    func sendVirtualHostHTTPProbe(
        ip: String,
        port: Int,
        usesHTTPS: Bool,
        virtualHost: String,
        method: String,
        path: String,
        headers: [String: String],
        timeout: TimeInterval
    ) async -> WebDAVHTTPProbeResponse?
}

nonisolated extension ProtocolProbeTransport {
    func sendVirtualHostHTTPProbe(
        ip: String,
        port: Int,
        usesHTTPS: Bool,
        virtualHost: String,
        method: String,
        path: String,
        headers: [String: String],
        timeout: TimeInterval
    ) async -> WebDAVHTTPProbeResponse? {
        var components = URLComponents()
        components.scheme = usesHTTPS ? "https" : "http"
        components.host = virtualHost == "my.keenetic.net" ? ip : virtualHost
        if (usesHTTPS && port != 443) || (!usesHTTPS && port != 80) {
            components.port = port
        }
        components.path = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = components.url else { return nil }
        var merged = headers
        merged["Host"] = virtualHost
        return await sendHTTPProbe(method: method, url: url, headers: merged, timeout: timeout)
    }
}

nonisolated final class LiveProtocolProbeTransport: NSObject, ProtocolProbeTransport, @unchecked Sendable {
    private nonisolated final class DelegateHandler: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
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

        nonisolated final class BannerGate: @unchecked Sendable {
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

    func sendVirtualHostHTTPProbe(
        ip: String,
        port: Int,
        usesHTTPS: Bool,
        virtualHost: String,
        method: String,
        path: String,
        headers: [String: String],
        timeout: TimeInterval
    ) async -> WebDAVHTTPProbeResponse? {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            return nil
        }

        let queue = DispatchQueue(label: "com.backupflow.discovery.sni")
        let evaluator = WebDAVServerTrustEvaluator()

        nonisolated final class ProbeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            private var tlsStatus: DiscoveryTLSTrustStatus
            private var buffer = Data()

            init(isHTTPS: Bool) {
                self.tlsStatus = isHTTPS ? .trusted : .notApplicable
            }

            func claimResume() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return false }
                resumed = true
                return true
            }

            func setTLSStatus(_ status: DiscoveryTLSTrustStatus) {
                lock.lock()
                tlsStatus = status
                lock.unlock()
            }

            func currentTLSStatus() -> DiscoveryTLSTrustStatus {
                lock.lock()
                defer { lock.unlock() }
                return tlsStatus
            }

            func appendAndCheckHeadersComplete(_ chunk: Data) -> Data? {
                lock.lock()
                defer { lock.unlock() }
                buffer.append(chunk)
                if buffer.range(of: Data("\r\n\r\n".utf8)) != nil || buffer.count >= 16_384 {
                    return buffer
                }
                return nil
            }

            func snapshotBuffer() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return buffer
            }
        }

        let box = ProbeBox(isHTTPS: usesHTTPS)
        let parameters: NWParameters
        if usesHTTPS {
            let tlsOptions = NWProtocolTLS.Options()
            sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, virtualHost)
            sec_protocol_options_set_verify_block(
                tlsOptions.securityProtocolOptions,
                { _, secTrustRef, complete in
                    let secTrust = sec_trust_copy_ref(secTrustRef).takeRetainedValue()
                    let inspection = evaluator.inspectDiscoveryProbeTrust(
                        secTrust,
                        host: virtualHost,
                        port: port
                    )
                    box.setTLSStatus(DiscoveryTLSTrustStatus(probeInspection: inspection))
                    complete(true)
                },
                queue
            )
            parameters = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        } else {
            parameters = .tcp
        }

        let connection = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: parameters)
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        let hostHeaderValue = ((usesHTTPS && port == 443) || (!usesHTTPS && port == 80))
            ? virtualHost
            : "\(virtualHost):\(port)"

        var rawLines = [
            "\(method) \(normalizedPath) HTTP/1.1",
            "Host: \(hostHeaderValue)",
            "User-Agent: BackupFlow-Discovery/1.0",
            "Connection: close",
            "Content-Length: 0"
        ]
        for (k, v) in headers where k.lowercased() != "host" {
            rawLines.append("\(k): \(v)")
        }
        let rawRequest = Data((rawLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                @Sendable func finish(_ data: Data?) {
                    guard box.claimResume() else { return }
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    guard let data,
                          let parsed = Self.parseHTTPHead(from: data, tlsStatus: box.currentTLSStatus()) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: parsed)
                }

                @Sendable func readNext() {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { chunk, _, isComplete, error in
                        if let chunk, !chunk.isEmpty {
                            if let full = box.appendAndCheckHeadersComplete(chunk) {
                                finish(full)
                                return
                            }
                        }
                        if isComplete || error != nil {
                            let snap = box.snapshotBuffer()
                            finish(snap.isEmpty ? nil : snap)
                            return
                        }
                        readNext()
                    }
                }

                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.send(content: rawRequest, completion: .contentProcessed { sendError in
                            if sendError != nil {
                                finish(nil)
                                return
                            }
                            readNext()
                        })
                    case .failed, .cancelled:
                        finish(nil)
                    default:
                        break
                    }
                }

                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    let snap = box.snapshotBuffer()
                    finish(snap.isEmpty ? nil : snap)
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private static func parseHTTPHead(from data: Data, tlsStatus: DiscoveryTLSTrustStatus) -> WebDAVHTTPProbeResponse? {
        let headEnd = data.range(of: Data("\r\n\r\n".utf8))?.lowerBound ?? data.endIndex
        let text = String(decoding: data[..<headEnd], as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let code = Int(parts[1]) else {
            return nil
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                headers[key] = value
            }
        }
        return WebDAVHTTPProbeResponse(statusCode: code, headers: headers, tlsStatus: tlsStatus)
    }
}

nonisolated struct ProtocolProbeVerifier: Sendable {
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
        case 21, 2121:
            return await verifyFTP(ip: ip, port: port)
        case 22, 2022, 2222:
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
        let direct = await probeWebDAVHost(
            host: ip,
            port: port,
            usesHTTPS: usesHTTPS,
            preservesHostname: false
        )
        if direct.endpoint.confidence >= .probeVerified {
            return direct.endpoint
        }

        // Keenetic OS routers (Ndm-Sysmode header on :80) serve WebDAV exclusively over their
        // KeenDNS SNI domain (revealed via 302 Location when queried with Host: my.keenetic.net).
        if port == 80,
           direct.rootOptionsResponse?.headerValue(for: "Ndm-Sysmode") != nil,
           let redirectResp = await transport.sendVirtualHostHTTPProbe(
               ip: ip,
               port: 80,
               usesHTTPS: false,
               virtualHost: "my.keenetic.net",
               method: "OPTIONS",
               path: "/webdav/",
               headers: [:],
               timeout: timeout
           ),
           let location = redirectResp.headerValue(for: "Location"),
           let locationURL = URL(string: location),
           locationURL.scheme?.lowercased() == "https",
           let sniHost = locationURL.host?.lowercased(),
           Self.isKeenDNSHostname(sniHost) {
            let sniPort = locationURL.port ?? 443
            let sniResult = await probeVirtualHostWebDAV(
                ip: ip,
                virtualHost: sniHost,
                port: sniPort,
                usesHTTPS: true
            )
            if sniResult.confidence >= .probeVerified {
                return sniResult
            }
        }

        return direct.endpoint
    }

    private func probeVirtualHostWebDAV(
        ip: String,
        virtualHost: String,
        port: Int,
        usesHTTPS: Bool
    ) async -> DiscoveredEndpoint {
        var firstWeakMatch: (path: String, tls: DiscoveryTLSTrustStatus)?
        var observedTLS: DiscoveryTLSTrustStatus = .notApplicable

        for candidatePath in Self.candidateWebDAVPaths {
            if Task.isCancelled { break }

            guard let optionsResp = await transport.sendVirtualHostHTTPProbe(
                ip: ip,
                port: port,
                usesHTTPS: usesHTTPS,
                virtualHost: virtualHost,
                method: "OPTIONS",
                path: candidatePath,
                headers: [:],
                timeout: timeout
            ) else {
                break
            }
            observedTLS = max(observedTLS, optionsResp.tlsStatus)

            if Self.hasDAVHeader(optionsResp) {
                if candidatePath == "/" {
                    if let confirmResp = await transport.sendVirtualHostHTTPProbe(
                        ip: ip,
                        port: port,
                        usesHTTPS: usesHTTPS,
                        virtualHost: virtualHost,
                        method: "PROPFIND",
                        path: candidatePath,
                        headers: ["Depth": "0"],
                        timeout: timeout
                    ) {
                        observedTLS = max(observedTLS, confirmResp.tlsStatus)
                        if confirmResp.statusCode == 404 || confirmResp.statusCode == 405 {
                            continue
                        }
                    }
                }
                return DiscoveredEndpoint(
                    id: "\(virtualHost)|WebDAV|\(port)",
                    target: .webdav,
                    host: virtualHost,
                    port: port,
                    usesHTTPS: usesHTTPS,
                    webdavPath: candidatePath,
                    confidence: .probeVerified,
                    isProbableSFTP: false,
                    tlsStatus: observedTLS,
                    preservesHostname: true
                )
            }

            if candidatePath != "/" && optionsResp.statusCode == 404 {
                continue
            }

            let optionsWWWAuth = optionsResp.headerValue(for: "WWW-Authenticate")?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if candidatePath != "/", firstWeakMatch == nil, optionsResp.statusCode == 401, !optionsWWWAuth.isEmpty {
                return DiscoveredEndpoint(
                    id: "\(virtualHost)|WebDAV|\(port)",
                    target: .webdav,
                    host: virtualHost,
                    port: port,
                    usesHTTPS: usesHTTPS,
                    webdavPath: candidatePath,
                    confidence: .probeVerified,
                    isProbableSFTP: false,
                    tlsStatus: observedTLS,
                    preservesHostname: true
                )
            }

            if candidatePath != "/", firstWeakMatch != nil, optionsResp.statusCode == 401 {
                break
            }

            if let propfindResp = await transport.sendVirtualHostHTTPProbe(
                ip: ip,
                port: port,
                usesHTTPS: usesHTTPS,
                virtualHost: virtualHost,
                method: "PROPFIND",
                path: candidatePath,
                headers: ["Depth": "0"],
                timeout: timeout
            ) {
                observedTLS = max(observedTLS, propfindResp.tlsStatus)
                if propfindResp.statusCode == 207 || Self.hasDAVHeader(propfindResp) {
                    return DiscoveredEndpoint(
                        id: "\(virtualHost)|WebDAV|\(port)",
                        target: .webdav,
                        host: virtualHost,
                        port: port,
                        usesHTTPS: usesHTTPS,
                        webdavPath: candidatePath,
                        confidence: .probeVerified,
                        isProbableSFTP: false,
                        tlsStatus: observedTLS,
                        preservesHostname: true
                    )
                }

                let wwwAuth = propfindResp.headerValue(for: "WWW-Authenticate")?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if propfindResp.statusCode == 401 && !wwwAuth.isEmpty {
                    if candidatePath == "/" {
                        if firstWeakMatch == nil {
                            firstWeakMatch = (candidatePath, observedTLS)
                        }
                    } else if firstWeakMatch == nil {
                        return DiscoveredEndpoint(
                            id: "\(virtualHost)|WebDAV|\(port)",
                            target: .webdav,
                            host: virtualHost,
                            port: port,
                            usesHTTPS: usesHTTPS,
                            webdavPath: candidatePath,
                            confidence: .probeVerified,
                            isProbableSFTP: false,
                            tlsStatus: observedTLS,
                            preservesHostname: true
                        )
                    } else {
                        break
                    }
                }
            }
        }

        if let weak = firstWeakMatch {
            return DiscoveredEndpoint(
                id: "\(virtualHost)|WebDAV|\(port)",
                target: .webdav,
                host: virtualHost,
                port: port,
                usesHTTPS: usesHTTPS,
                webdavPath: weak.path,
                confidence: .probeVerified,
                isProbableSFTP: false,
                tlsStatus: max(observedTLS, weak.tls),
                preservesHostname: true
            )
        }

        return DiscoveredEndpoint(
            id: "\(virtualHost)|WebDAV|\(port)",
            target: .webdav,
            host: virtualHost,
            port: port,
            usesHTTPS: usesHTTPS,
            webdavPath: "/",
            confidence: .portOpenOnly,
            isProbableSFTP: false,
            tlsStatus: observedTLS,
            preservesHostname: true
        )
    }

    private func probeWebDAVHost(
        host: String,
        port: Int,
        usesHTTPS: Bool,
        preservesHostname: Bool
    ) async -> (endpoint: DiscoveredEndpoint, rootOptionsResponse: WebDAVHTTPProbeResponse?) {
        let scheme = usesHTTPS ? "https" : "http"

        var firstWeakMatch: (path: String, tls: DiscoveryTLSTrustStatus)?
        var observedTLS: DiscoveryTLSTrustStatus = .notApplicable
        var rootOptionsResponse: WebDAVHTTPProbeResponse?

        for candidatePath in Self.candidateWebDAVPaths {
            if Task.isCancelled { break }
            guard let url = makeURL(scheme: scheme, host: host, port: port, path: candidatePath) else {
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
            if candidatePath == "/" {
                rootOptionsResponse = optionsResp
            }
            observedTLS = max(observedTLS, optionsResp.tlsStatus)

            if Self.hasDAVHeader(optionsResp) {
                // On root "/", confirm with PROPFIND Depth:0 that the server doesn't reject WebDAV at root with 404/405
                // (e.g. Keenetic Nginx emits global DAV: 1,2,3 on OPTIONS / while mounting WebDAV only at /webdav).
                if candidatePath == "/" {
                    if let confirmResp = await transport.sendHTTPProbe(
                        method: "PROPFIND",
                        url: url,
                        headers: ["Depth": "0"],
                        timeout: timeout
                    ) {
                        observedTLS = max(observedTLS, confirmResp.tlsStatus)
                        if confirmResp.statusCode == 404 || confirmResp.statusCode == 405 {
                            continue
                        }
                    }
                }

                return (
                    DiscoveredEndpoint(
                        id: "\(host)|WebDAV|\(port)",
                        target: .webdav,
                        host: host,
                        port: port,
                        usesHTTPS: usesHTTPS,
                        webdavPath: candidatePath,
                        confidence: .probeVerified,
                        isProbableSFTP: false,
                        tlsStatus: observedTLS,
                        preservesHostname: preservesHostname
                    ),
                    rootOptionsResponse
                )
            }

            // Skip PROPFIND if a subpath already returned 404 Not Found on OPTIONS
            if candidatePath != "/" && optionsResp.statusCode == 404 {
                continue
            }

            // Fast-path & Fail2Ban/Keenetic lockout protection:
            // If root "/" did NOT return 401, and a dedicated subpath (/webdav, /dav, /remote.php/webdav, /remote.php/dav)
            // explicitly challenges OPTIONS with 401 + WWW-Authenticate, return immediately after this single 401.
            let optionsWWWAuth = optionsResp.headerValue(for: "WWW-Authenticate")?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if candidatePath != "/", firstWeakMatch == nil, optionsResp.statusCode == 401, !optionsWWWAuth.isEmpty {
                return (
                    DiscoveredEndpoint(
                        id: "\(host)|WebDAV|\(port)",
                        target: .webdav,
                        host: host,
                        port: port,
                        usesHTTPS: usesHTTPS,
                        webdavPath: candidatePath,
                        confidence: .probeVerified,
                        isProbableSFTP: false,
                        tlsStatus: observedTLS,
                        preservesHostname: preservesHostname
                    ),
                    rootOptionsResponse
                )
            }

            // If root "/" already hit a 401 auth wall and the very next subpath ALSO returns 401 on OPTIONS,
            // auth is global across the vhost (e.g. Synology :5006) — stop early so we don't trigger brute-force bans.
            if candidatePath != "/", firstWeakMatch != nil, optionsResp.statusCode == 401 {
                break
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
                    return (
                        DiscoveredEndpoint(
                            id: "\(host)|WebDAV|\(port)",
                            target: .webdav,
                            host: host,
                            port: port,
                            usesHTTPS: usesHTTPS,
                            webdavPath: candidatePath,
                            confidence: .probeVerified,
                            isProbableSFTP: false,
                            tlsStatus: observedTLS,
                            preservesHostname: preservesHostname
                        ),
                        rootOptionsResponse
                    )
                }

                let wwwAuth = propfindResp.headerValue(for: "WWW-Authenticate")?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if propfindResp.statusCode == 401 && !wwwAuth.isEmpty {
                    if candidatePath == "/" {
                        if firstWeakMatch == nil {
                            firstWeakMatch = (candidatePath, observedTLS)
                        }
                    } else if firstWeakMatch == nil {
                        return (
                            DiscoveredEndpoint(
                                id: "\(host)|WebDAV|\(port)",
                                target: .webdav,
                                host: host,
                                port: port,
                                usesHTTPS: usesHTTPS,
                                webdavPath: candidatePath,
                                confidence: .probeVerified,
                                isProbableSFTP: false,
                                tlsStatus: observedTLS,
                                preservesHostname: preservesHostname
                            ),
                            rootOptionsResponse
                        )
                    } else {
                        break
                    }
                }
            }
        }

        if let weak = firstWeakMatch {
            return (
                DiscoveredEndpoint(
                    id: "\(host)|WebDAV|\(port)",
                    target: .webdav,
                    host: host,
                    port: port,
                    usesHTTPS: usesHTTPS,
                    webdavPath: weak.path,
                    confidence: .probeVerified,
                    isProbableSFTP: false,
                    tlsStatus: max(observedTLS, weak.tls),
                    preservesHostname: preservesHostname
                ),
                rootOptionsResponse
            )
        }

        return (
            DiscoveredEndpoint(
                id: "\(host)|WebDAV|\(port)",
                target: .webdav,
                host: host,
                port: port,
                usesHTTPS: usesHTTPS,
                webdavPath: "/",
                confidence: .portOpenOnly,
                isProbableSFTP: false,
                tlsStatus: observedTLS,
                preservesHostname: preservesHostname
            ),
            rootOptionsResponse
        )
    }

    private static func isKeenDNSHostname(_ host: String) -> Bool {
        let suffixes = [".keenetic.link", ".keenetic.pro", ".keenetic.name", ".keenetic.io", ".keenetic.cloud"]
        return suffixes.contains { host.hasSuffix($0) }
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
