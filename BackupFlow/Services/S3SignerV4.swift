import Crypto
import Foundation

nonisolated struct S3EndpointConfiguration: Sendable, Equatable {
    let scheme: String
    let host: String
    let port: Int
    let basePath: String
    let bucket: String
    let region: String
    let accessKeyID: String
    let secretAccessKey: String
    let usePathStyle: Bool

    init(
        rawEndpoint: String,
        portOverride: Int? = nil,
        bucket: String,
        region: String?,
        accessKeyID: String,
        secretAccessKey: String,
        forcePathStyle: Bool? = nil
    ) throws {
        let trimmedEndpoint = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let trimmedAccessKey = accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecretKey = secretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedEndpoint.isEmpty, !trimmedBucket.isEmpty else {
            throw NSError(
                domain: "S3Error",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "backup.s3_credentials_required".localized]
            )
        }

        let lower = trimmedEndpoint.lowercased()
        let hasScheme = lower.hasPrefix("http://") || lower.hasPrefix("https://")
        let inferredScheme: String = {
            if let portOverride, (portOverride == 80 || portOverride == 9000) {
                return "http"
            }
            return "https"
        }()
        let withScheme = hasScheme ? trimmedEndpoint : "\(inferredScheme)://\(trimmedEndpoint)"

        guard let components = URLComponents(string: withScheme),
              let parsedHost = components.host, !parsedHost.isEmpty else {
            throw NSError(
                domain: "S3Error",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "error.s3.invalid_endpoint".localized]
            )
        }

        let resolvedScheme = (components.scheme ?? inferredScheme).lowercased()
        let defaultPortForScheme = (resolvedScheme == "http") ? 80 : 443
        let resolvedPort: Int = {
            if let urlPort = components.port {
                return urlPort
            }
            if let portOverride, portOverride > 0 {
                return portOverride
            }
            return defaultPortForScheme
        }()

        let rawPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanedRegion: String = {
            let r = (region ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !r.isEmpty { return r }
            // Infer AWS region from s3.<region>.amazonaws.com if omitted
            let hostParts = parsedHost.lowercased().split(separator: ".")
            if hostParts.count >= 4, hostParts[0] == "s3", hostParts.suffix(2) == ["amazonaws", "com"] {
                return String(hostParts[1])
            }
            return "auto"
        }()

        let shouldUsePathStyle: Bool = {
            if let forcePathStyle { return forcePathStyle }
            let lowerHost = parsedHost.lowercased()
            let isAWSStandard = lowerHost == "s3.amazonaws.com"
                || (lowerHost.hasPrefix("s3.") && lowerHost.hasSuffix(".amazonaws.com"))
                || (lowerHost.hasPrefix("s3-") && lowerHost.hasSuffix(".amazonaws.com"))
            // AWS virtual-hosted style requires a DNS-compatible bucket without dots (TLS wildcard matching)
            if isAWSStandard && !trimmedBucket.contains(".") && rawPath.isEmpty {
                return false
            }
            return true
        }()

        // If the user pasted an AWS virtual-hosted endpoint that already starts with `<bucket>.s3...`, strip duplicate prefix
        var effectiveHost = parsedHost
        if !shouldUsePathStyle && effectiveHost.lowercased().hasPrefix("\(trimmedBucket.lowercased()).") {
            effectiveHost = String(effectiveHost.dropFirst(trimmedBucket.count + 1))
        }

        self.scheme = resolvedScheme
        self.host = effectiveHost
        self.port = resolvedPort
        self.basePath = rawPath
        self.bucket = trimmedBucket
        self.region = cleanedRegion
        self.accessKeyID = trimmedAccessKey
        self.secretAccessKey = trimmedSecretKey
        self.usePathStyle = shouldUsePathStyle
    }

    var effectiveHostHeaderHost: String {
        usePathStyle ? host : "\(bucket).\(host)"
    }

    var isDefaultPort: Bool {
        (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
    }

    var hostHeaderValue: String {
        isDefaultPort ? effectiveHostHeaderHost : "\(effectiveHostHeaderHost):\(port)"
    }

    func makeURL(objectKey: String? = nil, queryItems: [(String, String)] = []) throws -> URL {
        var pathSegments: [String] = []
        if !basePath.isEmpty {
            for seg in basePath.split(separator: "/") {
                pathSegments.append(S3SignerV4.uriEncode(String(seg), encodeSlash: true))
            }
        }
        if usePathStyle {
            pathSegments.append(S3SignerV4.uriEncode(bucket, encodeSlash: true))
        }

        var hasTrailingSlash = false
        if let objectKey, !objectKey.isEmpty {
            var trimmedKey = objectKey
            while trimmedKey.hasPrefix("/") {
                trimmedKey.removeFirst()
            }
            hasTrailingSlash = trimmedKey.hasSuffix("/")
            for seg in trimmedKey.split(separator: "/", omittingEmptySubsequences: false) {
                let str = String(seg)
                if str.isEmpty { continue }
                pathSegments.append(S3SignerV4.uriEncode(str, encodeSlash: true))
            }
        }

        var encodedPath = "/" + pathSegments.joined(separator: "/")
        if hasTrailingSlash && !encodedPath.hasSuffix("/") {
            encodedPath += "/"
        }

        let authority = hostHeaderValue
        var urlString = "\(scheme)://\(authority)\(encodedPath)"
        if !queryItems.isEmpty {
            let encodedQuery = S3SignerV4.canonicalQueryString(from: queryItems)
            urlString += "?\(encodedQuery)"
        }

        guard let url = URL(string: urlString) else {
            throw NSError(
                domain: "S3Error",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "error.s3.invalid_endpoint".localized]
            )
        }
        return url
    }
}

/// Pure Swift 6 / Apple Crypto implementation of AWS Signature Version 4 (`AWS4-HMAC-SHA256`).
nonisolated enum S3SignerV4 {
    static let unsignedPayload = "UNSIGNED-PAYLOAD"
    static let emptyBodySHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    private static let unreservedASCII: Set<UInt8> = {
        var set = Set<UInt8>()
        for b in UInt8(ascii: "A")...UInt8(ascii: "Z") { set.insert(b) }
        for b in UInt8(ascii: "a")...UInt8(ascii: "z") { set.insert(b) }
        for b in UInt8(ascii: "0")...UInt8(ascii: "9") { set.insert(b) }
        set.insert(UInt8(ascii: "-"))
        set.insert(UInt8(ascii: "."))
        set.insert(UInt8(ascii: "_"))
        set.insert(UInt8(ascii: "~"))
        return set
    }()

    /// Strict RFC 3986 percent-encoding required by AWS SigV4.
    static func uriEncode(_ input: String, encodeSlash: Bool) -> String {
        let utf8 = Array(input.utf8)
        var out = String()
        out.reserveCapacity(utf8.count * 2)
        let slashByte = UInt8(ascii: "/")
        for byte in utf8 {
            if unreservedASCII.contains(byte) || (!encodeSlash && byte == slashByte) {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append(String(format: "%%%02X", byte))
            }
        }
        return out
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func formatTimestamps(for date: Date) -> (amzDate: String, dateStamp: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let y = c.year ?? 1970
        let m = c.month ?? 1
        let d = c.day ?? 1
        let hh = c.hour ?? 0
        let mm = c.minute ?? 0
        let ss = c.second ?? 0
        let dateStamp = String(format: "%04d%02d%02d", y, m, d)
        let amzDate = String(format: "%04d%02d%02dT%02d%02d%02dZ", y, m, d, hh, mm, ss)
        return (amzDate, dateStamp)
    }

    static func canonicalQueryString(from items: [(String, String)]) -> String {
        guard !items.isEmpty else { return "" }
        let encodedPairs: [(key: String, value: String)] = items.map { key, value in
            (uriEncode(key, encodeSlash: true), uriEncode(value, encodeSlash: true))
        }
        let sorted = encodedPairs.sorted { lhs, rhs in
            if lhs.key == rhs.key {
                return lhs.value < rhs.value
            }
            return lhs.key < rhs.key
        }
        return sorted.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
    }

    /// Signs a `URLRequest` in-place using `AWS4-HMAC-SHA256`.
    static func signRequest(
        _ request: inout URLRequest,
        config: S3EndpointConfiguration,
        queryItems: [(String, String)] = [],
        payloadSHA256Hex: String = unsignedPayload,
        date: Date = Date()
    ) {
        guard let url = request.url else { return }
        let method = (request.httpMethod ?? "GET").uppercased()
        let (amzDate, dateStamp) = formatTimestamps(for: date)

        request.setValue(config.hostHeaderValue, forHTTPHeaderField: "Host")
        request.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        request.setValue(payloadSHA256Hex, forHTTPHeaderField: "x-amz-content-sha256")

        // Collect all headers to sign: host + content-type (if set) + all x-amz-* headers
        var headersToSign: [String: String] = [
            "host": config.hostHeaderValue,
            "x-amz-content-sha256": payloadSHA256Hex,
            "x-amz-date": amzDate
        ]
        if let allHeaders = request.allHTTPHeaderFields {
            for (rawKey, rawVal) in allHeaders {
                let lowerKey = rawKey.lowercased().trimmingCharacters(in: .whitespaces)
                if lowerKey.hasPrefix("x-amz-") || lowerKey == "content-type" || lowerKey == "content-md5" {
                    let trimmedVal = rawVal
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .split(whereSeparator: { $0.isWhitespace })
                        .joined(separator: " ")
                    headersToSign[lowerKey] = trimmedVal
                }
            }
        }

        let sortedHeaderKeys = headersToSign.keys.sorted()
        let canonicalHeaders = sortedHeaderKeys
            .map { "\($0):\(headersToSign[$0] ?? "")\n" }
            .joined()
        let signedHeaders = sortedHeaderKeys.joined(separator: ";")

        // Extract exact already-percent-encoded path from URL string so double-encoding never happens
        let canonicalURI = extractEncodedPath(from: url)
        let canonicalQuery: String
        if !queryItems.isEmpty {
            canonicalQuery = canonicalQueryString(from: queryItems)
        } else if let rawQuery = url.query, !rawQuery.isEmpty {
            let parsedPairs: [(String, String)] = rawQuery.split(separator: "&").map { part in
                let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let k = String(kv.first ?? "").removingPercentEncoding ?? String(kv.first ?? "")
                let v = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
                return (k, v)
            }
            canonicalQuery = canonicalQueryString(from: parsedPairs)
        } else {
            canonicalQuery = ""
        }

        let canonicalRequest = [
            method,
            canonicalURI,
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            payloadSHA256Hex
        ].joined(separator: "\n")

        let credentialScope = "\(dateStamp)/\(config.region)/s3/aws4_request"
        let canonicalRequestHash = sha256Hex(Data(canonicalRequest.utf8))
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            canonicalRequestHash
        ].joined(separator: "\n")

        let signingKey = deriveSigningKey(
            secretAccessKey: config.secretAccessKey,
            dateStamp: dateStamp,
            region: config.region,
            service: "s3"
        )
        let signature = hmacSHA256(key: signingKey, message: stringToSign)
            .map { String(format: "%02x", $0) }
            .joined()

        let authorization = "AWS4-HMAC-SHA256 Credential=\(config.accessKeyID)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
    }

    static func deriveSigningKey(
        secretAccessKey: String,
        dateStamp: String,
        region: String,
        service: String = "s3"
    ) -> Data {
        let kSecret = Data("AWS4\(secretAccessKey)".utf8)
        let kDate = hmacSHA256(key: kSecret, message: dateStamp)
        let kRegion = hmacSHA256(key: kDate, message: region)
        let kService = hmacSHA256(key: kRegion, message: service)
        return hmacSHA256(key: kService, message: "aws4_request")
    }

    private static func hmacSHA256(key: Data, message: String) -> Data {
        let symKey = SymmetricKey(data: key)
        let auth = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: symKey)
        return Data(auth)
    }

    private static func extractEncodedPath(from url: URL) -> String {
        let abs = url.absoluteString
        guard let schemeRange = abs.range(of: "://") else { return "/" }
        let afterScheme = abs[schemeRange.upperBound...]
        guard let firstSlash = afterScheme.firstIndex(of: "/") else { return "/" }
        let pathAndRest = afterScheme[firstSlash...]
        if let qIdx = pathAndRest.firstIndex(of: "?") {
            let p = String(pathAndRest[..<qIdx])
            return p.isEmpty ? "/" : p
        }
        if let fIdx = pathAndRest.firstIndex(of: "#") {
            let p = String(pathAndRest[..<fIdx])
            return p.isEmpty ? "/" : p
        }
        let p = String(pathAndRest)
        return p.isEmpty ? "/" : p
    }
}
