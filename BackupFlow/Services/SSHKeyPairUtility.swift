import Crypto
import Foundation

nonisolated struct GeneratedSSHKeyPair: Sendable, Equatable {
    let privateKeyPEM: String
    let publicKeyAuthorizedKeys: String
    let fingerprintSHA256: String
    let algorithmName: String
    let suggestedFileName: String
}

nonisolated struct SSHKeyInspection: Sendable, Equatable {
    let algorithmName: String
    let isEncrypted: Bool
    let publicKeyAuthorizedKeys: String?
    let fingerprintSHA256: String?
}

nonisolated enum SSHKeyInspectionError: LocalizedError, Equatable, Sendable {
    case emptyInput
    case publicKeyProvidedInsteadOfPrivate
    case unsupportedEncryptedPKCS8OrLegacyPEM
    case invalidOrUnsupportedPrivateKey

    var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "backup.sftp_key_error_invalid".localized
        case .publicKeyProvidedInsteadOfPrivate:
            return "backup.sftp_key_error_public_key".localized
        case .unsupportedEncryptedPKCS8OrLegacyPEM:
            return "backup.sftp_key_error_legacy_encrypted".localized
        case .invalidOrUnsupportedPrivateKey:
            return "backup.sftp_key_error_invalid".localized
        }
    }
}

nonisolated enum SSHKeyPairUtility {
    private static let ed25519OID: [UInt8] = [0x2B, 0x65, 0x70] // 1.3.101.112
    private static let rsaOID: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01] // 1.2.840.113549.1.1.1

    /// Generates a new on-device Ed25519 SSH keypair serialized in standard RFC/OpenSSH format.
    static func generateEd25519KeyPair(comment: String = "BackupFlow@iOS") -> GeneratedSSHKeyPair {
        let privateKey = Curve25519.Signing.PrivateKey()
        let seed = privateKey.rawRepresentation // 32 bytes
        let publicBytes = privateKey.publicKey.rawRepresentation // 32 bytes
        let trimmedComment = comment.trimmingCharacters(in: .whitespacesAndNewlines)

        var pubBlob = Data()
        appendSSHString("ssh-ed25519", to: &pubBlob)
        appendSSHString(publicBytes, to: &pubBlob)

        var privBlob = Data()
        let check = UInt32.random(in: 1...UInt32.max)
        appendUInt32(check, to: &privBlob)
        appendUInt32(check, to: &privBlob)
        appendSSHString("ssh-ed25519", to: &privBlob)
        appendSSHString(publicBytes, to: &privBlob)
        var combinedSecret = Data()
        combinedSecret.append(seed)
        combinedSecret.append(publicBytes) // 64 bytes (seed || public)
        appendSSHString(combinedSecret, to: &privBlob)
        appendSSHString(trimmedComment, to: &privBlob)

        let padCount = (8 - (privBlob.count % 8)) % 8
        if padCount > 0 {
            for i in 1...padCount {
                privBlob.append(UInt8(i))
            }
        }

        var outerBlob = Data("openssh-key-v1".utf8)
        outerBlob.append(0x00)
        appendSSHString("none", to: &outerBlob) // ciphername
        appendSSHString("none", to: &outerBlob) // kdfname
        appendSSHString(Data(), to: &outerBlob) // kdfoptions
        appendUInt32(1, to: &outerBlob)         // number of keys
        appendSSHString(pubBlob, to: &outerBlob)
        appendSSHString(privBlob, to: &outerBlob)

        let wrappedBase64 = wrapBase64(outerBlob.base64EncodedString(), lineLength: 64)
        let privatePEM = "-----BEGIN OPENSSH PRIVATE KEY-----\n\(wrappedBase64)\n-----END OPENSSH PRIVATE KEY-----"
        let authorizedLine = formatAuthorizedKeyLine(keyType: "ssh-ed25519", pubBlob: pubBlob, comment: trimmedComment)
        let fingerprint = sha256Fingerprint(of: pubBlob)

        return GeneratedSSHKeyPair(
            privateKeyPEM: privatePEM,
            publicKeyAuthorizedKeys: authorizedLine,
            fingerprintSHA256: fingerprint,
            algorithmName: "Ed25519",
            suggestedFileName: "id_ed25519_backupflow"
        )
    }

    /// Validates an imported/pasted SSH key string, rejects `.pub` public keys early,
    /// and extracts algorithm, encryption flag, `authorized_keys` line, and SHA-256 fingerprint.
    static func inspectPrivateKey(
        _ rawInput: String,
        defaultComment: String = "BackupFlow@iOS"
    ) -> Result<SSHKeyInspection, SSHKeyInspectionError> {
        let normalized = rawInput
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !normalized.isEmpty else {
            return .failure(.emptyInput)
        }

        // Detect accidental public key (.pub) upload/paste
        let publicPrefixes = [
            "ssh-ed25519 ",
            "ssh-rsa ",
            "ecdsa-sha2-nistp256 ",
            "ecdsa-sha2-nistp384 ",
            "ecdsa-sha2-nistp521 ",
            "sk-ssh-ed25519@openssh.com ",
            "sk-ecdsa-sha2-nistp256@openssh.com ",
            "---- BEGIN SSH2 PUBLIC KEY ----",
            "-----BEGIN PUBLIC KEY-----",
            "-----BEGIN RSA PUBLIC KEY-----"
        ]
        if publicPrefixes.contains(where: { normalized.hasPrefix($0) }) {
            return .failure(.publicKeyProvidedInsteadOfPrivate)
        }

        if normalized.contains("-----BEGIN ENCRYPTED PRIVATE KEY-----") {
            return .failure(.unsupportedEncryptedPKCS8OrLegacyPEM)
        }

        // 1. OpenSSH private key (supports inspecting public key header even when encrypted)
        if let openSSHBody = decodePEMBody(
            from: normalized,
            begin: "-----BEGIN OPENSSH PRIVATE KEY-----",
            end: "-----END OPENSSH PRIVATE KEY-----"
        ) {
            guard let inspection = inspectOpenSSHBlob(openSSHBody, defaultComment: defaultComment) else {
                return .failure(.invalidOrUnsupportedPrivateKey)
            }
            return .success(inspection)
        }

        // 2. PKCS#8 unencrypted PEM
        if let cleanPKCS8 = extractCleanPEM(
            from: normalized,
            begin: "-----BEGIN PRIVATE KEY-----",
            end: "-----END PRIVATE KEY-----"
        ), let der = decodePEMBody(
            from: cleanPKCS8,
            begin: "-----BEGIN PRIVATE KEY-----",
            end: "-----END PRIVATE KEY-----"
        ) {
            if let ecdsaInspection = inspectECDSAPEM(cleanPKCS8, defaultComment: defaultComment) {
                return .success(ecdsaInspection)
            }
            if let pkcs8Inspection = inspectPKCS8DER(der, defaultComment: defaultComment) {
                return .success(pkcs8Inspection)
            }
            return .failure(.invalidOrUnsupportedPrivateKey)
        }

        // 3. Classic PKCS#1 RSA PEM
        if let cleanRSA = extractCleanPEM(
            from: normalized,
            begin: "-----BEGIN RSA PRIVATE KEY-----",
            end: "-----END RSA PRIVATE KEY-----"
        ) {
            if normalized.contains("ENCRYPTED") || normalized.contains("DEK-Info:") {
                return .failure(.unsupportedEncryptedPKCS8OrLegacyPEM)
            }
            if let der = decodePEMBody(
                from: cleanRSA,
                begin: "-----BEGIN RSA PRIVATE KEY-----",
                end: "-----END RSA PRIVATE KEY-----"
            ), let rsaInspection = inspectPKCS1RSADER(der, defaultComment: defaultComment) {
                return .success(rsaInspection)
            }
            return .failure(.invalidOrUnsupportedPrivateKey)
        }

        // 4. Classic SEC1 EC PEM
        if let cleanEC = extractCleanPEM(
            from: normalized,
            begin: "-----BEGIN EC PRIVATE KEY-----",
            end: "-----END EC PRIVATE KEY-----"
        ) {
            if normalized.contains("ENCRYPTED") || normalized.contains("DEK-Info:") {
                return .failure(.unsupportedEncryptedPKCS8OrLegacyPEM)
            }
            if let ecdsaInspection = inspectECDSAPEM(cleanEC, defaultComment: defaultComment) {
                return .success(ecdsaInspection)
            }
            return .failure(.invalidOrUnsupportedPrivateKey)
        }

        return .failure(.invalidOrUnsupportedPrivateKey)
    }

    // MARK: - Format Inspectors

    private static func inspectOpenSSHBlob(_ data: Data, defaultComment: String) -> SSHKeyInspection? {
        var reader = BinaryReader(data)
        guard reader.readMagic("openssh-key-v1"),
              let cipher = reader.readString(),
              let _ = reader.readString(), // kdf
              let _ = reader.readBytes(),  // kdf options
              let keyCount = reader.readUInt32(), keyCount >= 1,
              let pubBlob = reader.readBytes(),
              let privBlob = reader.readBytes() else {
            return nil
        }

        var pubReader = BinaryReader(pubBlob)
        guard let keyType = pubReader.readString() else { return nil }

        let algorithmName: String
        switch keyType {
        case "ssh-ed25519":
            algorithmName = "Ed25519"
        case "ssh-rsa":
            algorithmName = "RSA"
        case "ecdsa-sha2-nistp256":
            algorithmName = "ECDSA P-256"
        case "ecdsa-sha2-nistp384":
            algorithmName = "ECDSA P-384"
        case "ecdsa-sha2-nistp521":
            algorithmName = "ECDSA P-521"
        default:
            return nil
        }

        let isEncrypted = (cipher != "none")
        var comment = defaultComment
        if !isEncrypted, let extractedComment = extractCommentFromUnencryptedOpenSSHPrivBlob(privBlob, keyType: keyType), !extractedComment.isEmpty {
            comment = extractedComment
        }

        return SSHKeyInspection(
            algorithmName: algorithmName,
            isEncrypted: isEncrypted,
            publicKeyAuthorizedKeys: formatAuthorizedKeyLine(keyType: keyType, pubBlob: pubBlob, comment: comment),
            fingerprintSHA256: sha256Fingerprint(of: pubBlob)
        )
    }

    private static func extractCommentFromUnencryptedOpenSSHPrivBlob(_ privBlob: Data, keyType: String) -> String? {
        var priv = BinaryReader(privBlob)
        guard let c0 = priv.readUInt32(), let c1 = priv.readUInt32(), c0 == c1,
              let privType = priv.readString(), privType == keyType else {
            return nil
        }
        switch keyType {
        case "ssh-ed25519":
            guard priv.readBytes() != nil, priv.readBytes() != nil else { return nil }
            return priv.readString()
        case "ssh-rsa":
            // n, e, d, iqmp, p, q
            for _ in 0..<6 {
                guard priv.readBytes() != nil else { return nil }
            }
            return priv.readString()
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard priv.readString() != nil, priv.readBytes() != nil, priv.readBytes() != nil else { return nil }
            return priv.readString()
        default:
            return nil
        }
    }

    private static func inspectECDSAPEM(_ pem: String, defaultComment: String) -> SSHKeyInspection? {
        if let p256 = try? P256.Signing.PrivateKey(pemRepresentation: pem) {
            return makeECDSAInspection(
                algorithmName: "ECDSA P-256",
                keyType: "ecdsa-sha2-nistp256",
                curveIdentifier: "nistp256",
                x963Public: p256.publicKey.x963Representation,
                comment: defaultComment
            )
        }
        if let p384 = try? P384.Signing.PrivateKey(pemRepresentation: pem) {
            return makeECDSAInspection(
                algorithmName: "ECDSA P-384",
                keyType: "ecdsa-sha2-nistp384",
                curveIdentifier: "nistp384",
                x963Public: p384.publicKey.x963Representation,
                comment: defaultComment
            )
        }
        if let p521 = try? P521.Signing.PrivateKey(pemRepresentation: pem) {
            return makeECDSAInspection(
                algorithmName: "ECDSA P-521",
                keyType: "ecdsa-sha2-nistp521",
                curveIdentifier: "nistp521",
                x963Public: p521.publicKey.x963Representation,
                comment: defaultComment
            )
        }
        return nil
    }

    private static func makeECDSAInspection(
        algorithmName: String,
        keyType: String,
        curveIdentifier: String,
        x963Public: Data,
        comment: String
    ) -> SSHKeyInspection {
        var pubBlob = Data()
        appendSSHString(keyType, to: &pubBlob)
        appendSSHString(curveIdentifier, to: &pubBlob)
        appendSSHString(x963Public, to: &pubBlob)
        return SSHKeyInspection(
            algorithmName: algorithmName,
            isEncrypted: false,
            publicKeyAuthorizedKeys: formatAuthorizedKeyLine(keyType: keyType, pubBlob: pubBlob, comment: comment),
            fingerprintSHA256: sha256Fingerprint(of: pubBlob)
        )
    }

    private static func inspectPKCS8DER(_ der: Data, defaultComment: String) -> SSHKeyInspection? {
        var root = DERReader(der)
        guard var seq = root.readSequence(),
              seq.readInteger() != nil,
              var algSeq = seq.readSequence(),
              let oid = algSeq.readOID(),
              let privateKeyOctets = seq.readOctetString() else {
            return nil
        }

        if oid == ed25519OID {
            let seed: Data
            if privateKeyOctets.count == 32 {
                seed = privateKeyOctets
            } else {
                var inner = DERReader(privateKeyOctets)
                guard let nested = inner.readOctetString(), nested.count == 32 else { return nil }
                seed = nested
            }
            guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return nil }
            var pubBlob = Data()
            appendSSHString("ssh-ed25519", to: &pubBlob)
            appendSSHString(key.publicKey.rawRepresentation, to: &pubBlob)
            return SSHKeyInspection(
                algorithmName: "Ed25519",
                isEncrypted: false,
                publicKeyAuthorizedKeys: formatAuthorizedKeyLine(keyType: "ssh-ed25519", pubBlob: pubBlob, comment: defaultComment),
                fingerprintSHA256: sha256Fingerprint(of: pubBlob)
            )
        }

        if oid == rsaOID {
            return inspectPKCS1RSADER(privateKeyOctets, defaultComment: defaultComment)
        }

        return nil
    }

    private static func inspectPKCS1RSADER(_ der: Data, defaultComment: String) -> SSHKeyInspection? {
        var root = DERReader(der)
        guard var seq = root.readSequence(),
              seq.readInteger() != nil, // version
              let n = seq.readInteger(),
              let e = seq.readInteger(),
              seq.readInteger() != nil, // d
              seq.readInteger() != nil, // p
              seq.readInteger() != nil, // q
              seq.readInteger() != nil, // dmp1
              seq.readInteger() != nil, // dmq1
              seq.readInteger() != nil else {
            return nil
        }

        var pubBlob = Data()
        appendSSHString("ssh-rsa", to: &pubBlob)
        appendSSHString(sshMPInt(e), to: &pubBlob)
        appendSSHString(sshMPInt(n), to: &pubBlob)

        return SSHKeyInspection(
            algorithmName: "RSA",
            isEncrypted: false,
            publicKeyAuthorizedKeys: formatAuthorizedKeyLine(keyType: "ssh-rsa", pubBlob: pubBlob, comment: defaultComment),
            fingerprintSHA256: sha256Fingerprint(of: pubBlob)
        )
    }

    // MARK: - Helpers

    private static func formatAuthorizedKeyLine(keyType: String, pubBlob: Data, comment: String) -> String {
        let base64 = pubBlob.base64EncodedString()
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "\(keyType) \(base64)" : "\(keyType) \(base64) \(trimmed)"
    }

    private static func sha256Fingerprint(of pubBlob: Data) -> String {
        let digest = Data(SHA256.hash(data: pubBlob))
        let base64NoPad = digest.base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return "SHA256:\(base64NoPad)"
    }

    private static func sshMPInt(_ raw: Data) -> Data {
        var bytes = Array(raw)
        while bytes.count > 1 && bytes[0] == 0x00 && (bytes[1] & 0x80) == 0 {
            bytes.removeFirst()
        }
        if let first = bytes.first, (first & 0x80) != 0 {
            bytes.insert(0x00, at: 0)
        }
        return Data(bytes)
    }

    private static func appendUInt32(_ value: UInt32, to out: inout Data) {
        var big = value.bigEndian
        out.append(Data(bytes: &big, count: 4))
    }

    private static func appendSSHString(_ data: Data, to out: inout Data) {
        appendUInt32(UInt32(data.count), to: &out)
        out.append(data)
    }

    private static func appendSSHString(_ text: String, to out: inout Data) {
        appendSSHString(Data(text.utf8), to: &out)
    }

    private static func wrapBase64(_ base64: String, lineLength: Int) -> String {
        var lines: [Substring] = []
        var idx = base64.startIndex
        while idx < base64.endIndex {
            let next = base64.index(idx, offsetBy: lineLength, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(base64[idx..<next])
            idx = next
        }
        return lines.joined(separator: "\n")
    }

    private static func extractCleanPEM(from text: String, begin: String, end: String) -> String? {
        guard let startRange = text.range(of: begin),
              let endRange = text.range(of: end, range: startRange.upperBound..<text.endIndex) else {
            return nil
        }
        let base64 = String(text[startRange.upperBound..<endRange.lowerBound].filter { !$0.isWhitespace })
        guard !base64.isEmpty else { return nil }
        return "\(begin)\n\(wrapBase64(base64, lineLength: 64))\n\(end)"
    }

    private static func decodePEMBody(from text: String, begin: String, end: String) -> Data? {
        guard let startRange = text.range(of: begin),
              let endRange = text.range(of: end, range: startRange.upperBound..<text.endIndex) else {
            return nil
        }
        let base64 = text[startRange.upperBound..<endRange.lowerBound].filter { !$0.isWhitespace }
        guard !base64.isEmpty else { return nil }
        return Data(base64Encoded: String(base64))
    }

    private struct BinaryReader {
        private let bytes: [UInt8]
        private var offset: Int = 0

        init(_ data: Data) {
            self.bytes = Array(data)
        }

        mutating func readMagic(_ magic: String) -> Bool {
            let expected = Array(magic.utf8) + [0x00]
            guard offset + expected.count <= bytes.count else { return false }
            let matched = Array(bytes[offset..<(offset + expected.count)]) == expected
            if matched { offset += expected.count }
            return matched
        }

        mutating func readUInt32() -> UInt32? {
            guard offset + 4 <= bytes.count else { return nil }
            let val = (UInt32(bytes[offset]) << 24)
                | (UInt32(bytes[offset + 1]) << 16)
                | (UInt32(bytes[offset + 2]) << 8)
                | UInt32(bytes[offset + 3])
            offset += 4
            return val
        }

        mutating func readBytes() -> Data? {
            guard let len = readUInt32() else { return nil }
            let count = Int(len)
            guard count >= 0, offset + count <= bytes.count else { return nil }
            let data = Data(bytes[offset..<(offset + count)])
            offset += count
            return data
        }

        mutating func readString() -> String? {
            guard let data = readBytes() else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }

    private struct DERReader {
        private let bytes: [UInt8]
        private var offset: Int = 0

        init(_ data: Data) {
            self.bytes = Array(data)
        }

        private mutating func readTLV() -> (tag: UInt8, content: Data)? {
            guard offset < bytes.count else { return nil }
            let tag = bytes[offset]
            offset += 1
            guard offset < bytes.count else { return nil }
            let firstLen = bytes[offset]
            offset += 1

            let length: Int
            if firstLen < 0x80 {
                length = Int(firstLen)
            } else {
                let count = Int(firstLen & 0x7F)
                guard count >= 1, count <= 4, offset + count <= bytes.count else { return nil }
                var value = 0
                for _ in 0..<count {
                    value = (value << 8) | Int(bytes[offset])
                    offset += 1
                }
                length = value
            }

            guard length >= 0, offset + length <= bytes.count else { return nil }
            let slice = Data(bytes[offset..<(offset + length)])
            offset += length
            return (tag, slice)
        }

        mutating func readSequence() -> DERReader? {
            guard let tlv = readTLV(), tlv.tag == 0x30 else { return nil }
            return DERReader(tlv.content)
        }

        mutating func readInteger() -> Data? {
            guard let tlv = readTLV(), tlv.tag == 0x02 else { return nil }
            return tlv.content
        }

        mutating func readOctetString() -> Data? {
            guard let tlv = readTLV(), tlv.tag == 0x04 else { return nil }
            return tlv.content
        }

        mutating func readOID() -> [UInt8]? {
            guard let tlv = readTLV(), tlv.tag == 0x06 else { return nil }
            return Array(tlv.content)
        }
    }
}
