import Foundation

nonisolated struct S3ObjectSummary: Sendable, Equatable {
    let key: String
    let size: Int64
    let lastModified: Date?
    let eTag: String?
}

nonisolated struct S3ListObjectsV2Response: Sendable, Equatable {
    let contents: [S3ObjectSummary]
    let commonPrefixes: [String]
    let isTruncated: Bool
    let nextContinuationToken: String?
}

nonisolated struct S3ErrorResponse: Sendable, Equatable {
    let code: String
    let message: String
}

nonisolated enum S3XMLParser {
    static func parseListObjectsV2(_ data: Data) throws -> S3ListObjectsV2Response {
        let delegate = ListObjectsDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse() else {
            throw parser.parserError ?? NSError(
                domain: "S3XMLParser",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid S3 ListObjectsV2 XML response."]
            )
        }
        return S3ListObjectsV2Response(
            contents: delegate.contents,
            commonPrefixes: delegate.commonPrefixes,
            isTruncated: delegate.isTruncated,
            nextContinuationToken: delegate.nextContinuationToken
        )
    }

    static func parseError(_ data: Data) -> S3ErrorResponse? {
        guard !data.isEmpty else { return nil }
        let delegate = ErrorDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), (!delegate.code.isEmpty || !delegate.message.isEmpty) else {
            return nil
        }
        return S3ErrorResponse(code: delegate.code, message: delegate.message)
    }

    fileprivate static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }
}

nonisolated private final class ListObjectsDelegate: NSObject, XMLParserDelegate {
    var contents: [S3ObjectSummary] = []
    var commonPrefixes: [String] = []
    var isTruncated = false
    var nextContinuationToken: String?

    private var elementStack: [String] = []
    private var currentText = ""

    // Current <Contents> fields
    private var currentKey = ""
    private var currentSize: Int64 = 0
    private var currentLastModified: Date?
    private var currentETag: String?

    // Current <CommonPrefixes> field
    private var currentCommonPrefix = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let localName = elementName.split(separator: ":").last.map(String.init) ?? elementName
        elementStack.append(localName)
        currentText = ""

        if localName == "Contents" {
            currentKey = ""
            currentSize = 0
            currentLastModified = nil
            currentETag = nil
        } else if localName == "CommonPrefixes" {
            currentCommonPrefix = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let localName = elementName.split(separator: ":").last.map(String.init) ?? elementName
        let parent = elementStack.count >= 2 ? elementStack[elementStack.count - 2] : ""
        let value = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if parent == "Contents" {
            switch localName {
            case "Key":
                currentKey = currentText.trimmingCharacters(in: .newlines)
            case "Size":
                currentSize = Int64(value) ?? 0
            case "LastModified":
                currentLastModified = S3XMLParser.parseISO8601Date(value)
            case "ETag":
                currentETag = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            default:
                break
            }
        } else if parent == "CommonPrefixes" && localName == "Prefix" {
            currentCommonPrefix = currentText.trimmingCharacters(in: .newlines)
        } else if parent == "ListBucketResult" {
            switch localName {
            case "IsTruncated":
                isTruncated = (value.lowercased() == "true")
            case "NextContinuationToken":
                if !value.isEmpty {
                    nextContinuationToken = value
                }
            default:
                break
            }
        }

        if localName == "Contents" && !currentKey.isEmpty {
            contents.append(
                S3ObjectSummary(
                    key: currentKey,
                    size: max(0, currentSize),
                    lastModified: currentLastModified,
                    eTag: currentETag
                )
            )
        } else if localName == "CommonPrefixes" && !currentCommonPrefix.isEmpty {
            commonPrefixes.append(currentCommonPrefix)
        }

        if !elementStack.isEmpty {
            elementStack.removeLast()
        }
        currentText = ""
    }
}

nonisolated private final class ErrorDelegate: NSObject, XMLParserDelegate {
    var code = ""
    var message = ""
    private var currentText = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let localName = elementName.split(separator: ":").last.map(String.init) ?? elementName
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if localName == "Code" && code.isEmpty {
            code = trimmed
        } else if localName == "Message" && message.isEmpty {
            message = trimmed
        }
        currentText = ""
    }
}
