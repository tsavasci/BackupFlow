import CryptoKit
import Foundation
import Security

nonisolated struct WebDAVTrustDecision: Sendable, Equatable {
    let disposition: URLSession.AuthChallengeDisposition
    let useServerTrustCredential: Bool
    let fingerprint: String?
    let isSystemTrusted: Bool
    let isNewTOFUPin: Bool
    let error: WebDAVCertificateError?
}

nonisolated enum WebDAVProbeTLSInspection: Sendable, Equatable {
    case trustedCA
    case pinnedTOFU(fingerprint: String)
    case untrustedSelfSigned(fingerprint: String)
    case certificateMismatch(fingerprint: String)
}

nonisolated final class WebDAVServerTrustEvaluator: Sendable {
    private let store: WebDAVCertificateStore
    private let systemTrustEvaluator: @Sendable (SecTrust) -> Bool

    init(
        store: WebDAVCertificateStore = .shared,
        systemTrustEvaluator: @escaping @Sendable (SecTrust) -> Bool = { trust in
            var secError: CFError?
            return SecTrustEvaluateWithError(trust, &secError)
        }
    ) {
        self.store = store
        self.systemTrustEvaluator = systemTrustEvaluator
    }

    static func leafCertificateSHA256Base64(from trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        let data = SecCertificateCopyData(leaf) as Data
        let hash = SHA256.hash(data: data)
        return Data(hash).base64EncodedString()
    }

    func evaluateConnectionTrust(
        _ serverTrust: SecTrust,
        host: String,
        port: Int,
        pinnedHashes: Set<String>? = nil,
        allowTOFUForSelfSigned: Bool = true,
        onNewPin: (@Sendable (String) -> Void)? = nil
    ) -> WebDAVTrustDecision {
        let leafHash = Self.leafCertificateSHA256Base64(from: serverTrust)

        if let pins = pinnedHashes, !pins.isEmpty, let leafHash {
            if pins.contains(leafHash) {
                return WebDAVTrustDecision(
                    disposition: .useCredential,
                    useServerTrustCredential: true,
                    fingerprint: leafHash,
                    isSystemTrusted: false,
                    isNewTOFUPin: false,
                    error: nil
                )
            } else {
                return WebDAVTrustDecision(
                    disposition: .cancelAuthenticationChallenge,
                    useServerTrustCredential: false,
                    fingerprint: leafHash,
                    isSystemTrusted: false,
                    isNewTOFUPin: false,
                    error: .changedCertificate(host: host, port: port)
                )
            }
        }

        if systemTrustEvaluator(serverTrust) {
            return WebDAVTrustDecision(
                disposition: .performDefaultHandling,
                useServerTrustCredential: false,
                fingerprint: leafHash,
                isSystemTrusted: true,
                isNewTOFUPin: false,
                error: nil
            )
        }

        guard allowTOFUForSelfSigned, let leafHash else {
            return WebDAVTrustDecision(
                disposition: .performDefaultHandling,
                useServerTrustCredential: false,
                fingerprint: leafHash,
                isSystemTrusted: false,
                isNewTOFUPin: false,
                error: nil
            )
        }

        do {
            let isNew = try store.validate(fingerprint: leafHash, host: host, port: port)
            if isNew {
                onNewPin?(leafHash)
            }
            return WebDAVTrustDecision(
                disposition: .useCredential,
                useServerTrustCredential: true,
                fingerprint: leafHash,
                isSystemTrusted: false,
                isNewTOFUPin: isNew,
                error: nil
            )
        } catch let certError as WebDAVCertificateError {
            return WebDAVTrustDecision(
                disposition: .cancelAuthenticationChallenge,
                useServerTrustCredential: false,
                fingerprint: leafHash,
                isSystemTrusted: false,
                isNewTOFUPin: false,
                error: certError
            )
        } catch {
            return WebDAVTrustDecision(
                disposition: .cancelAuthenticationChallenge,
                useServerTrustCredential: false,
                fingerprint: leafHash,
                isSystemTrusted: false,
                isNewTOFUPin: false,
                error: .keychainFailure(errSecInternalError)
            )
        }
    }

    /// Read-only inspection for unauthenticated LAN discovery probes.
    /// Never writes or pins certificates into Keychain.
    func inspectDiscoveryProbeTrust(
        _ serverTrust: SecTrust,
        host: String,
        port: Int
    ) -> WebDAVProbeTLSInspection {
        if systemTrustEvaluator(serverTrust) {
            return .trustedCA
        }
        let leafHash = Self.leafCertificateSHA256Base64(from: serverTrust) ?? ""
        if let stored = store.storedFingerprint(host: host, port: port) {
            if stored == leafHash {
                return .pinnedTOFU(fingerprint: leafHash)
            } else {
                return .certificateMismatch(fingerprint: leafHash)
            }
        }
        return .untrustedSelfSigned(fingerprint: leafHash)
    }
}

nonisolated final class WebDAVForegroundTrustSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    private let evaluator: WebDAVServerTrustEvaluator
    private let credential: URLCredential?
    private let onNewPin: (@Sendable (String) -> Void)?
    private let onTrustError: (@Sendable (WebDAVCertificateError) -> Void)?

    init(
        evaluator: WebDAVServerTrustEvaluator = WebDAVServerTrustEvaluator(),
        credential: URLCredential?,
        onNewPin: (@Sendable (String) -> Void)? = nil,
        onTrustError: (@Sendable (WebDAVCertificateError) -> Void)? = nil
    ) {
        self.evaluator = evaluator
        self.credential = credential
        self.onNewPin = onNewPin
        self.onTrustError = onTrustError
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handle(challenge: challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handle(challenge: challenge, completionHandler: completionHandler)
    }

    private func handle(
        challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod
        if method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest {
            if challenge.previousFailureCount == 0, let credential {
                completionHandler(.useCredential, credential)
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
            return
        }

        if method == NSURLAuthenticationMethodServerTrust,
           let serverTrust = challenge.protectionSpace.serverTrust {
            let decision = evaluator.evaluateConnectionTrust(
                serverTrust,
                host: challenge.protectionSpace.host,
                port: challenge.protectionSpace.port,
                onNewPin: onNewPin
            )
            if let error = decision.error {
                onTrustError?(error)
            }
            let trustCred = decision.useServerTrustCredential ? URLCredential(trust: serverTrust) : nil
            completionHandler(decision.disposition, trustCred)
            return
        }

        completionHandler(.performDefaultHandling, nil)
    }
}
