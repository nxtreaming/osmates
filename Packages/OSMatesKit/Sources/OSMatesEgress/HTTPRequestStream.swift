import Foundation
import OSMatesDomain

// Requests on one HTTP/1.1 connection as a guest sends them, fed in pieces: each head's origin, from the absolute
// target's authority or else Host (RFC 9112 3.2, 3.2.2), and the body framed by Content-Length or chunked coding with
// its trailers (RFC 9112 6, 7.1), up to the next head. What a relay cannot check, or a server could read another way,
// is refused: both framings at once (RFC 9112 6.3), a bare CR, LF or NUL in the head (RFC 9112 2.2), a target that is
// neither origin-form nor absolute.
struct HTTPRequestStream: Sendable {
    static let headLimit = 8 * 1024

    enum Refusal: Error, Hashable, Sendable, CustomStringConvertible {
        case twoHosts, hostDiffersFromTarget, noHost, connect, upgrade, http2
        case coding(String)
        case lengthAndCoding
        case headTooLarge, malformed

        var description: String {
            switch self {
            case .twoHosts: "two Host fields"
            case .hostDiffersFromTarget: "a Host that differs from the absolute target"
            case .noHost: "no Host"
            case .connect: "CONNECT"
            case .upgrade: "an Upgrade"
            case .http2: "HTTP/2 without TLS"
            case .coding(let coding): "the transfer coding \(coding)"
            case .lengthAndCoding: "both Content-Length and Transfer-Encoding"
            case .headTooLarge: "a head over 8 KiB"
            case .malformed: "a malformed request"
            }
        }
    }

    // A request's head with the bytes it takes on the wire; the body follows in `.body` pieces.
    enum Event: Hashable, Sendable {
        case request(origin: String, method: String)
        case bytes([UInt8])
    }

    private enum Body: Hashable, Sendable {
        case none
        case length(Int)
        case chunkSize
        case chunkData(Int)
        case chunkDataEnd
        case trailers
    }

    private var buffer: [UInt8] = []
    private var body = Body.none

    // Every event of the bytes so far, in order: a request's head, then all bytes, the head's included, to pass on.
    mutating func feed(_ data: [UInt8]) throws(Refusal) -> [Event] {
        buffer += data
        var events: [Event] = []
        while !buffer.isEmpty {
            switch body {
            case .none:
                if buffer.starts(with: Array("PRI * HTTP/2.0".utf8).prefix(buffer.count)) {
                    guard buffer.count >= 14 else { return events }
                    throw .http2
                }
                guard let end = headEnd() else {
                    guard buffer.count <= Self.headLimit else { throw .headTooLarge }
                    return events
                }
                guard end <= Self.headLimit else { throw .headTooLarge }
                let head = Array(buffer[..<end])
                let parsed = try Self.parse(head)
                events.append(.request(origin: parsed.origin, method: parsed.method))
                events.append(.bytes(head))
                buffer.removeFirst(end)
                body = parsed.body
            case .length(let remaining):
                let count = min(remaining, buffer.count)
                events.append(.bytes(Array(buffer[..<count])))
                buffer.removeFirst(count)
                body = remaining - count == 0 ? .none : .length(remaining - count)
            case .chunkSize:
                guard let line = lineEnd() else {
                    guard buffer.count <= 1024 else { throw .malformed }
                    return events
                }
                let text = String(decoding: buffer[..<line].prefix { $0 != UInt8(ascii: ";") }, as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
                // 1*HEXDIG (RFC 9112 7.1): Int would take a sign.
                guard text.isASCIIHex(count: 1...16, allowingUppercase: true),
                    let size = Int(text, radix: 16), size >= 0
                else { throw .malformed }
                events.append(.bytes(Array(buffer[..<(line + 2)])))
                buffer.removeFirst(line + 2)
                body = size == 0 ? .trailers : .chunkData(size)
            case .chunkData(let remaining):
                let count = min(remaining, buffer.count)
                events.append(.bytes(Array(buffer[..<count])))
                buffer.removeFirst(count)
                body = remaining - count == 0 ? .chunkDataEnd : .chunkData(remaining - count)
            case .chunkDataEnd:
                guard buffer.count >= 2 else { return events }
                guard buffer[0] == 0x0D, buffer[1] == 0x0A else { throw .malformed }
                events.append(.bytes([0x0D, 0x0A]))
                buffer.removeFirst(2)
                body = .chunkSize
            case .trailers:
                guard let line = lineEnd() else {
                    guard buffer.count <= Self.headLimit else { throw .headTooLarge }
                    return events
                }
                events.append(.bytes(Array(buffer[..<(line + 2)])))
                buffer.removeFirst(line + 2)
                if line == 0 { body = .none }
            }
        }
        return events
    }

    private func headEnd() -> Int? {
        let terminator: [UInt8] = [0x0D, 0x0A, 0x0D, 0x0A]
        guard buffer.count >= 4 else { return nil }
        for index in 0...(buffer.count - 4) where buffer[index..<index + 4].elementsEqual(terminator) {
            return index + 4
        }
        return nil
    }

    private func lineEnd() -> Int? {
        guard buffer.count >= 2 else { return nil }
        for index in 0..<(buffer.count - 1) where buffer[index] == 0x0D && buffer[index + 1] == 0x0A {
            return index
        }
        return nil
    }

    private static func parse(_ head: [UInt8]) throws(Refusal) -> (origin: String, method: String, body: Body) {
        let lineBytes = head.dropLast(4)
        for index in lineBytes.indices {
            switch lineBytes[index] {
            case 0: throw .malformed
            case 0x0D where index + 1 == lineBytes.endIndex || lineBytes[index + 1] != 0x0A: throw .malformed
            case 0x0A where index == lineBytes.startIndex || lineBytes[index - 1] != 0x0D: throw .malformed
            default: break
            }
        }
        let text = String(decoding: lineBytes, as: UTF8.self)
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { throw .malformed }
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else { throw .malformed }
        let method = String(requestLine[0])
        guard !method.isEmpty, method.allSatisfy({ $0.isLetter && $0.isASCII }) else { throw .malformed }
        guard method.uppercased() != "CONNECT" else { throw .connect }
        let target = requestLine[1]
        var hosts: [String] = []
        var length: Int?
        var chunked = false
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { throw .malformed }
            let name = line[..<colon].lowercased()
            guard !name.contains(" "), !name.contains("\t") else { throw .malformed }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch name {
            case "host":
                hosts.append(value)
            case "upgrade":
                throw value.lowercased().contains("h2c") ? .http2 : .upgrade
            case "http2-settings":
                throw .http2
            case "content-length":
                // 1*DIGIT (RFC 9110 8.6): Int would take a sign.
                guard !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(value),
                    length == nil || length == value
                else { throw .malformed }
                length = value
            case "transfer-encoding":
                let codings = value.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard codings == ["chunked"] else { throw .coding(value) }
                chunked = true
            default:
                break
            }
        }
        guard hosts.count <= 1 else { throw .twoHosts }
        guard length == nil || !chunked else { throw .lengthAndCoding }
        var origin: String
        if let authority = try absoluteAuthority(target, method: method) {
            origin = authority
            if let host = hosts.first, Self.hostName(host) != Self.hostName(authority) {
                throw .hostDiffersFromTarget
            }
        } else {
            guard let host = hosts.first, !host.isEmpty else { throw .noHost }
            origin = host
        }
        origin = hostName(origin)
        guard !origin.isEmpty else { throw .noHost }
        // A colon left is an IPv6 literal's, whose brackets went with the port (RFC 3986 3.2.2), or no host at all.
        guard
            !origin.contains(":")
                || (origin.split(separator: ":").allSatisfy { $0.isASCIIHex(count: 0...4, allowingUppercase: true) }
                    && IPv6Address(origin) != nil)
        else { throw .malformed }
        if chunked { return (origin, method, .chunkSize) }
        if let length, length > 0 { return (origin, method, .length(length)) }
        return (origin, method, .none)
    }

    // An absolute target's authority, of any scheme, as a server takes it (RFC 9112 3.2.2); nil for origin-form and
    // OPTIONS' asterisk-form, whose origin is Host. Any other target is refused.
    private static func absoluteAuthority(_ target: Substring, method: String) throws(Refusal) -> String? {
        if target.hasPrefix("/") || (target == "*" && method.uppercased() == "OPTIONS") { return nil }
        guard let separator = target.range(of: "://") else { throw .malformed }
        let scheme = target[..<separator.lowerBound]
        guard let first = scheme.first, first.isASCII, first.isLetter,
            scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) })
        else { throw .malformed }
        let rest = target[separator.upperBound...]
        return String(rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" })
    }

    // The name without a port or userinfo, lowercased, without a trailing dot.
    static func hostName(_ authority: String) -> String {
        var host = Substring(authority)
        if let at = host.lastIndex(of: "@") { host = host[host.index(after: at)...] }
        if host.hasPrefix("[") {
            return String(host.prefix { $0 != "]" }.dropFirst()).lowercased()
        }
        if let colon = host.lastIndex(of: ":") { host = host[..<colon] }
        var name = host.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        return name
    }
}
