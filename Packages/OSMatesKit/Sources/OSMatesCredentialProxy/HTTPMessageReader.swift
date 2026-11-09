import Foundation
import OSMatesDomain

// A response's head as the proxy read it from the service (RFC 9112 4).
public struct ProxyResponseHead: Hashable, Sendable {
    public var version: String
    public var status: Int
    public var reason: String
    public var fields: [ProxyField]

    public init(version: String = "HTTP/1.1", status: Int, reason: String, fields: [ProxyField]) {
        self.version = version
        self.status = status
        self.reason = reason
        self.fields = fields
    }

    public func values(of name: String) -> [[UInt8]] {
        fields.filter { $0.isNamed(name) }.map(\.value)
    }
}

// How a message's body ends (RFC 9112 6.3).
public enum BodyFraming: Hashable, Sendable {
    case none
    case length(UInt64)
    case chunked
    // A response that runs until the service closes.
    case close
}

// Why the proxy refuses what it read: the status it answers the guest with, or, for the service's answers, 502.
public struct HTTPRefusal: Error, Hashable, Sendable, CustomStringConvertible {
    public enum Kind: Hashable, Sendable {
        case malformed
        case headTooLarge
        case versionNotSupported
        case http2Preface
        case unsupportedCoding
    }

    public var kind: Kind
    public var detail: String

    public init(_ kind: Kind, _ detail: String) {
        self.kind = kind
        self.detail = detail
    }

    public var status: Int {
        switch kind {
        case .malformed: 400
        case .headTooLarge: 431
        case .versionNotSupported: 505
        case .http2Preface: 400
        case .unsupportedCoding: 501
        }
    }

    public var description: String { detail }
}

// Strict reading of HTTP/1.1 heads and bodies (RFC 9112): every line ends in CRLF, a bare CR or LF, a NUL, obs-fold,
// whitespace before a colon, a repeated or malformed length, a transfer coding other than chunked, and a length beside
// a coding are refused, so that the proxy and the service never read a message two ways.
public enum HTTPMessageReader {
    public static let maximumHead = 64 * 1024
    public static let maximumFields = 100
    public static let maximumTrailers = 16 * 1024

    // Nil while the head is not whole. `consumed` counts the head's bytes, its blank line included.
    public static func requestHead(_ bytes: ArraySlice<UInt8>) throws(HTTPRefusal)
        -> (head: ProxyRequestHead, framing: BodyFraming, consumed: Int)?
    {
        // One empty line before a request line is ignored (RFC 9112 2.2).
        var start = bytes.startIndex
        if bytes.count >= 2, bytes[start] == cr, bytes[start + 1] == lf {
            start += 2
        }
        guard let (lines, end) = try headLines(bytes[start...], limit: maximumHead) else { return nil }
        let requestLine = try requestLine(lines[0])
        let fields = try fieldLines(lines.dropFirst())
        let head = ProxyRequestHead(
            method: requestLine.method, target: requestLine.target, version: requestLine.version, fields: fields)
        let framing = try requestFraming(head)
        return (head, framing, end - bytes.startIndex)
    }

    public static func responseHead(_ bytes: ArraySlice<UInt8>, method: String) throws(HTTPRefusal)
        -> (head: ProxyResponseHead, framing: BodyFraming, consumed: Int)?
    {
        guard let (lines, end) = try headLines(bytes, limit: maximumHead) else { return nil }
        let (version, status, reason) = try statusLine(lines[0])
        let fields = try fieldLines(lines.dropFirst())
        let head = ProxyResponseHead(version: version, status: status, reason: reason, fields: fields)
        return (head, try responseFraming(head, method: method), end - bytes.startIndex)
    }

    // MARK: - Lines

    static let cr = UInt8(ascii: "\r")
    static let lf = UInt8(ascii: "\n")
    static let space = UInt8(ascii: " ")
    static let tab = UInt8(ascii: "\t")

    // The head's lines without their CRLF, up to the blank line; nil while the blank line has not come.
    static func headLines(_ bytes: ArraySlice<UInt8>, limit: Int) throws(HTTPRefusal)
        -> (lines: [ArraySlice<UInt8>], end: Int)?
    {
        var lines: [ArraySlice<UInt8>] = []
        var lineStart = bytes.startIndex
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let byte = bytes[index]
            if index - bytes.startIndex >= limit {
                throw HTTPRefusal(.headTooLarge, "The head is longer than \(limit) bytes.")
            }
            switch byte {
            case 0:
                throw HTTPRefusal(.malformed, "The head carries a NUL.")
            case lf:
                throw HTTPRefusal(.malformed, "A line of the head ends without CR.")
            case cr:
                guard index + 1 < bytes.endIndex else { return nil }
                guard bytes[index + 1] == lf else { throw HTTPRefusal(.malformed, "The head carries a bare CR.") }
                let line = bytes[lineStart..<index]
                index += 2
                if line.isEmpty {
                    guard !lines.isEmpty else { throw HTTPRefusal(.malformed, "The head is empty.") }
                    return (lines, index)
                }
                lines.append(line)
                if lines.count > maximumFields + 1 {
                    throw HTTPRefusal(.headTooLarge, "The head has more than \(maximumFields) fields.")
                }
                lineStart = index
                continue
            default:
                break
            }
            index += 1
        }
        if bytes.count >= limit { throw HTTPRefusal(.headTooLarge, "The head is longer than \(limit) bytes.") }
        return nil
    }

    static func requestLine(_ line: ArraySlice<UInt8>) throws(HTTPRefusal)
        -> (method: String, target: String, version: String)
    {
        // The start of HTTP/2's connection preface (RFC 9113 3.4).
        if line.elementsEqual("PRI * HTTP/2.0".utf8) {
            throw HTTPRefusal(.http2Preface, "HTTP/2 is not served on a granted host.")
        }
        let parts = line.split(separator: space, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, parts[0].allSatisfy(isTokenCharacter), !parts[1].isEmpty,
            parts[1].allSatisfy({ (0x21...0x7E).contains($0) })
        else { throw HTTPRefusal(.malformed, "The request line is not a method, a target and a version.") }
        let version = String(decoding: parts[2], as: UTF8.self)
        try checkVersion(version)
        return (String(decoding: parts[0], as: UTF8.self), String(decoding: parts[1], as: UTF8.self), version)
    }

    static func checkVersion(_ version: String) throws(HTTPRefusal) {
        guard version != "HTTP/1.1", version != "HTTP/1.0" else { return }
        let digits = Array(version.utf8)
        if digits.count == 8, version.hasPrefix("HTTP/"), digits[6] == UInt8(ascii: "."),
            [digits[5], digits[7]].allSatisfy({ (0x30...0x39).contains($0) })
        {
            throw HTTPRefusal(.versionNotSupported, "\(version) is not served on a granted host.")
        }
        throw HTTPRefusal(.malformed, "The version is not HTTP/1.1.")
    }

    // `HTTP-version SP 3DIGIT SP [reason]`; a service that leaves out the space before an empty reason is read too.
    static func statusLine(_ line: ArraySlice<UInt8>) throws(HTTPRefusal)
        -> (version: String, status: Int, reason: String)
    {
        let bytes = Array(line)
        guard bytes.count >= 12, bytes[8] == space, bytes[9...11].allSatisfy({ (0x30...0x39).contains($0) }),
            bytes.count == 12 || bytes[12] == space
        else { throw HTTPRefusal(.malformed, "The status line is not a version, a status and a reason.") }
        let version = String(decoding: bytes[0..<8], as: UTF8.self)
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
            throw HTTPRefusal(.malformed, "The service answered in a version other than HTTP/1.1 and HTTP/1.0.")
        }
        let status = Int(String(decoding: bytes[9...11], as: UTF8.self)) ?? 0
        guard status >= 100 else { throw HTTPRefusal(.malformed, "The status is not one.") }
        let reason = bytes.count > 13 ? Array(bytes[13...]) : []
        guard reason.allSatisfy(isFieldValueByte) else {
            throw HTTPRefusal(.malformed, "The reason carries a control character.")
        }
        return (version, status, String(decoding: reason, as: UTF8.self))
    }

    static func fieldLines(_ lines: ArraySlice<ArraySlice<UInt8>>) throws(HTTPRefusal) -> [ProxyField] {
        var fields: [ProxyField] = []
        for line in lines {
            guard let first = line.first, first != space, first != tab else {
                throw HTTPRefusal(.malformed, "A field line is folded.")
            }
            guard let colon = line.firstIndex(of: UInt8(ascii: ":")) else {
                throw HTTPRefusal(.malformed, "A field line has no colon.")
            }
            let name = line[line.startIndex..<colon]
            guard !name.isEmpty, name.allSatisfy(isTokenCharacter) else {
                throw HTTPRefusal(.malformed, "A field's name is not a token, or has whitespace before its colon.")
            }
            var value = line[(colon + 1)...]
            while let byte = value.first, byte == space || byte == tab { value = value.dropFirst() }
            while let byte = value.last, byte == space || byte == tab { value = value.dropLast() }
            guard value.allSatisfy(isFieldValueByte) else {
                throw HTTPRefusal(.malformed, "A field's value carries a control character.")
            }
            fields.append(ProxyField(name: String(decoding: name, as: UTF8.self), value: Array(value)))
        }
        guard fields.count <= maximumFields else {
            throw HTTPRefusal(.headTooLarge, "The head has more than \(maximumFields) fields.")
        }
        return fields
    }

    // RFC 9110 5.6.2.
    static func isTokenCharacter(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"):
            true
        default:
            "!#$%&'*+-.^_`|~".utf8.contains(byte)
        }
    }

    // VCHAR, obs-text, SP and HTAB (RFC 9110 5.5).
    static func isFieldValueByte(_ byte: UInt8) -> Bool {
        byte == space || byte == tab || (0x21...0x7E).contains(byte) || byte >= 0x80
    }

    // MARK: - Framing

    static func requestFraming(_ head: ProxyRequestHead) throws(HTTPRefusal) -> BodyFraming {
        let codings = head.fields.filter { $0.isNamed("Transfer-Encoding") }
        let lengths = head.fields.filter { $0.isNamed("Content-Length") }
        if !codings.isEmpty, !lengths.isEmpty {
            throw HTTPRefusal(.malformed, "The request has both Content-Length and Transfer-Encoding.")
        }
        if let coding = codings.first {
            guard head.version == "HTTP/1.1" else {
                throw HTTPRefusal(.malformed, "An HTTP/1.0 request has Transfer-Encoding.")
            }
            guard codings.count == 1 else { throw HTTPRefusal(.malformed, "Transfer-Encoding is repeated.") }
            guard isChunked(coding.value) else {
                throw HTTPRefusal(.unsupportedCoding, "The request's transfer coding is not chunked alone.")
            }
            return .chunked
        }
        guard let length = lengths.first else { return .none }
        guard lengths.count == 1 else { throw HTTPRefusal(.malformed, "Content-Length is repeated.") }
        guard let value = contentLength(length.value) else {
            throw HTTPRefusal(.malformed, "Content-Length is not a length.")
        }
        return value == 0 ? .none : .length(value)
    }

    // A service's answer is refused the same ways, so its framing is never guessed (RFC 9112 6.3).
    static func responseFraming(_ head: ProxyResponseHead, method: String) throws(HTTPRefusal) -> BodyFraming {
        let codings = head.fields.filter { $0.isNamed("Transfer-Encoding") }
        let lengths = head.fields.filter { $0.isNamed("Content-Length") }
        if !codings.isEmpty, !lengths.isEmpty {
            throw HTTPRefusal(.malformed, "The response has both Content-Length and Transfer-Encoding.")
        }
        if codings.count > 1 { throw HTTPRefusal(.malformed, "The response's Transfer-Encoding is repeated.") }
        if lengths.count > 1 { throw HTTPRefusal(.malformed, "The response's Content-Length is repeated.") }
        if let length = lengths.first, contentLength(length.value) == nil {
            throw HTTPRefusal(.malformed, "The response's Content-Length is not a length.")
        }
        if method == "HEAD" || (100..<200).contains(head.status) || head.status == 204 || head.status == 304 {
            return .none
        }
        if let coding = codings.first {
            guard isChunked(coding.value) else {
                throw HTTPRefusal(.unsupportedCoding, "The response's transfer coding is not chunked alone.")
            }
            return .chunked
        }
        if let length = lengths.first.flatMap({ contentLength($0.value) }) {
            return length == 0 ? .none : .length(length)
        }
        return .close
    }

    static func isChunked(_ value: [UInt8]) -> Bool {
        String(decoding: value, as: UTF8.self).lowercased() == "chunked"
    }

    // 1*DIGIT, at most 18 of them.
    static func contentLength(_ value: [UInt8]) -> UInt64? {
        guard !value.isEmpty, value.count <= 18, value.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return UInt64(String(decoding: value, as: UTF8.self))
    }
}

// A chunked body read as it arrives (RFC 9112 7.1): data, then the trailer fields once the last chunk came.
public struct ChunkedDecoder: Sendable {
    public enum Event: Hashable, Sendable {
        case data([UInt8])
        case end(trailers: [ProxyField])
    }

    static let maximumSizeLine = 4096

    private enum Stage: Sendable {
        case size
        case data(remaining: UInt64)
        case dataEnd
        case trailers
        case done
    }

    private var stage = Stage.size
    private var pending: [UInt8] = []

    public init() {}

    public var isDone: Bool {
        if case .done = stage { return true }
        return false
    }

    // What `bytes` completes; what follows the body stays in `rest`.
    public mutating func feed(_ bytes: ArraySlice<UInt8>) throws(HTTPRefusal) -> (
        events: [Event], rest: ArraySlice<UInt8>
    ) {
        var input = bytes
        var events: [Event] = []
        while true {
            switch stage {
            case .done:
                return (events, input)
            case .data(let remaining):
                guard !input.isEmpty else { return (events, input) }
                let taken = input.prefix(Int(min(remaining, UInt64(input.count))))
                input = input.dropFirst(taken.count)
                events.append(.data(Array(taken)))
                let left = remaining - UInt64(taken.count)
                stage = left == 0 ? .dataEnd : .data(remaining: left)
            case .dataEnd:
                while pending.count < 2, let byte = input.first {
                    pending.append(byte)
                    input = input.dropFirst()
                }
                guard pending.count == 2 else { return (events, input) }
                guard pending == [HTTPMessageReader.cr, HTTPMessageReader.lf] else {
                    throw HTTPRefusal(.malformed, "A chunk's data does not end in CRLF.")
                }
                pending = []
                stage = .size
            case .size:
                guard let line = try takeLine(&input, limit: Self.maximumSizeLine) else { return (events, input) }
                let size = try Self.chunkSize(line)
                stage = size == 0 ? .trailers : .data(remaining: size)
            case .trailers:
                pending += input
                input = []
                guard
                    let (lines, end) = try HTTPMessageReader.trailerLines(
                        pending[...], limit: HTTPMessageReader.maximumTrailers)
                else { return (events, input) }
                let fields = try HTTPMessageReader.fieldLines(lines[...])
                input = pending[end...]
                pending = []
                stage = .done
                events.append(.end(trailers: fields))
            }
        }
    }

    // A line ending in CRLF, buffered across feeds.
    private mutating func takeLine(_ input: inout ArraySlice<UInt8>, limit: Int) throws(HTTPRefusal) -> [UInt8]? {
        while let byte = input.first {
            input = input.dropFirst()
            if byte == HTTPMessageReader.lf {
                guard pending.last == HTTPMessageReader.cr else {
                    throw HTTPRefusal(.malformed, "A chunk line ends without CR.")
                }
                let line = Array(pending.dropLast())
                pending = []
                return line
            }
            if let last = pending.last, last == HTTPMessageReader.cr {
                throw HTTPRefusal(.malformed, "A chunk line carries a bare CR.")
            }
            pending.append(byte)
            guard pending.count <= limit else { throw HTTPRefusal(.malformed, "A chunk line is too long.") }
        }
        return nil
    }

    // `1*HEXDIG [ BWS ";" chunk-ext ]`, at most 2^62 bytes.
    static func chunkSize(_ line: [UInt8]) throws(HTTPRefusal) -> UInt64 {
        let digits = line.prefix { $0.isHexDigit }
        guard !digits.isEmpty else { throw HTTPRefusal(.malformed, "A chunk has no size.") }
        let significant = digits.drop { $0 == UInt8(ascii: "0") }
        guard significant.count <= 15, let size = UInt64(String(decoding: digits, as: UTF8.self), radix: 16) else {
            throw HTTPRefusal(.malformed, "A chunk's size is too large.")
        }
        let rest = line.dropFirst(digits.count).drop { $0 == HTTPMessageReader.space || $0 == HTTPMessageReader.tab }
        if let first = rest.first {
            guard first == UInt8(ascii: ";"), rest.allSatisfy(HTTPMessageReader.isFieldValueByte) else {
                throw HTTPRefusal(.malformed, "A chunk's size is followed by something other than an extension.")
            }
        }
        return size
    }
}

extension HTTPMessageReader {
    // Trailer lines may be none at all: the blank line alone ends them.
    static func trailerLines(_ bytes: ArraySlice<UInt8>, limit: Int) throws(HTTPRefusal)
        -> (lines: [ArraySlice<UInt8>], end: Int)?
    {
        if bytes.count >= 2, bytes[bytes.startIndex] == cr, bytes[bytes.startIndex + 1] == lf {
            return ([], bytes.startIndex + 2)
        }
        return try headLines(bytes, limit: limit)
    }
}

extension UInt8 {
    var isHexDigit: Bool {
        (0x30...0x39).contains(self) || (0x41...0x46).contains(self) || (0x61...0x66).contains(self)
    }
}
