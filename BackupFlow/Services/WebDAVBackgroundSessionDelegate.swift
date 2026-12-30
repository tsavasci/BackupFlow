import Foundation
import OSLog
import CryptoKit

final class WebDAVBackgroundSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    private let logger: Logger
    private let onFinishEvents: () -> Void
    private let onTaskProgress: ((URLSessionTask, Int64, Int64) -> Void)?
    private let onTaskComplete: ((URLSessionTask, Error?) -> Void)?
    var allowSelfSigned: Bool
    var credential: URLCredential?
    var pinnedCertHashes: [String]?
    var onNewCertificatePinned: (@Sendable (String) -> Void)?
    var onCertificateTrustError: (@Sendable (WebDAVCertificateError) -> Void)?
    private let trustEvaluator = WebDAVServerTrustEvaluator()

    init(
        logger: Logger,
        allowSelfSigned: Bool = true,
        credential: URLCredential? = nil,
        pinnedCertHashes: [String]? = nil,
        onNewCertificatePinned: (@Sendable (String) -> Void)? = nil,
        onCertificateTrustError: (@Sendable (WebDAVCertificateError) -> Void)? = nil,
        onTaskProgress: ((URLSessionTask, Int64, Int64) -> Void)? = nil,
        onTaskComplete: ((URLSessionTask, Error?) -> Void)? = nil,
        onFinishEvents: @escaping () -> Void
    ) {
        self.logger = logger
        self.allowSelfSigned = allowSelfSigned
        self.credential = credential
        self.pinnedCertHashes = pinnedCertHashes
        self.onNewCertificatePinned = onNewCertificatePinned
        self.onCertificateTrustError = onCertificateTrustError
        self.onTaskProgress = onTaskProgress
        self.onTaskComplete = onTaskComplete
        self.onFinishEvents = onFinishEvents
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        DispatchQueue.main.async { [onTaskComplete] in
            onTaskComplete?(task, error)
        }

        if let error = error {
            logger.error("🌐 Background URLSession task failed: \(error.localizedDescription)")
        } else {
            logger.info("🌐 Background URLSession task completed successfully")
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        DispatchQueue.main.async { [onTaskProgress] in
            onTaskProgress?(task, totalBytesSent, totalBytesExpectedToSend)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { [onFinishEvents] in
            self.logger.info("🌐 All background URLSession events done, calling completion handler")
            onFinishEvents()
        }
    }

    private func leafCertificateSHA256Base64(from trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { return nil }
        let data = SecCertificateCopyData(leaf) as Data
        let hash = SHA256.hash(data: data)
        return Data(hash).base64EncodedString()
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

    func handle(
        challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Handle Basic or Digest auth using stored credential if present
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPBasic ||
            challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPDigest {
            if challenge.previousFailureCount == 0, let cred = self.credential {
                completionHandler(.useCredential, cred)
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
            return
        }
        // Handle TLS server trust via TOFU SHA-256 evaluator
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let serverTrust = challenge.protectionSpace.serverTrust {
            let host = challenge.protectionSpace.host
            let port = challenge.protectionSpace.port
            let pinSet = pinnedCertHashes.map(Set.init)
            let decision = trustEvaluator.evaluateConnectionTrust(
                serverTrust,
                host: host,
                port: port,
                pinnedHashes: pinSet,
                allowTOFUForSelfSigned: allowSelfSigned,
                onNewPin: onNewCertificatePinned
            )
            if decision.isNewTOFUPin {
                self.logger.info("🔒 Stored new self-signed certificate fingerprint for \(host):\(port)")
            } else if let error = decision.error {
                self.logger.error("🔒 TLS certificate verification failed for \(host):\(port): \(error.localizedDescription)")
                onCertificateTrustError?(error)
            }
            let trustCred = decision.useServerTrustCredential ? URLCredential(trust: serverTrust) : nil
            completionHandler(decision.disposition, trustCred)
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

