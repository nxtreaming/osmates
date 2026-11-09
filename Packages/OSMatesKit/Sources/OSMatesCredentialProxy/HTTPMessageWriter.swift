import Foundation
import OSMatesDomain

// Heads and bodies as the proxy writes them on (RFC 9112): the connection's own fields dropped (RFC 9110 7.6.1), the
// framing the proxy's own, requests in origin form with identity encoding asked, and response bodies chunked.
public enum HTTPMessageWriter {
    // RFC 9110 7.6.1, with the framing fields the proxy writes itself.
    static let connectionFields: Set<String> = [
        "connection", "proxy-connection", "keep-alive", "te", "transfer-encoding", "upgrade", "content-length",
    ]

    // The request the service gets: the substitution's head without the guest's connection fields, its Host the
    // connection's, identity encoding, and the body's framing as it was read.
    public static func upstreamRequest(
        _ head: ProxyRequestHead, host: CredentialHost, framing: BodyFraming, upgradesToWebSocket: Bool
    ) -> [UInt8] {
        var fields = withoutConnectionFields(head.fields).filter {
            !$0.isNamed("Host") && !$0.isNamed("Accept-Encoding")
                && !(upgradesToWebSocket && $0.isNamed("Sec-WebSocket-Extensions"))
        }
        fields.insert(ProxyField("Host", host.port == CredentialHost.defaultPort ? host.name : host.description), at: 0)
        if !upgradesToWebSocket {
            fields.append(ProxyField("Accept-Encoding", "identity"))
        }
        switch framing {
        case .length(let length): fields.append(ProxyField("Content-Length", String(length)))
        case .chunked: fields.append(ProxyField("Transfer-Encoding", "chunked"))
        case .none, .close: break
        }
        if upgradesToWebSocket {
            fields.append(ProxyField("Connection", "Upgrade"))
            fields.append(ProxyField("Upgrade", "websocket"))
        }
        var bytes = Array("\(head.method) \(head.target) HTTP/1.1\r\n".utf8)
        append(fields, to: &bytes)
        return bytes
    }

    // The guest's response head: the status's own reason, the service's fields as scanned without its connection
    // fields and Alt-Svc, and the body chunked to an HTTP/1.1 guest or up to the close to an HTTP/1.0 one. An empty
    // body that a status could have carries a length of 0, or a client reads up to the close (RFC 9112 6.3).
    public static func guestResponse(
        _ head: ProxyResponseHead, fields scanned: [ProxyField], guestVersion: String, method: String, hasBody: Bool,
        closes: Bool, proxyStatus: String?
    ) -> [UInt8] {
        var fields = withoutConnectionFields(scanned).filter { !$0.isNamed("Alt-Svc") }
        if let proxyStatus {
            fields.append(ProxyField("Proxy-Status", proxyStatus))
        }
        if head.status == 101 {
            fields.append(ProxyField("Connection", "Upgrade"))
            fields.append(ProxyField("Upgrade", "websocket"))
        } else if hasBody {
            if guestVersion == "HTTP/1.1" {
                fields.append(ProxyField("Transfer-Encoding", "chunked"))
            }
        } else if head.status >= 200, head.status != 204, head.status != 304 {
            if method != "HEAD" {
                fields.append(ProxyField("Content-Length", "0"))
            } else if let length = scanned.first(where: { $0.isNamed("Content-Length") }),
                HTTPMessageReader.contentLength(length.value) != nil
            {
                fields.append(ProxyField(name: "Content-Length", value: length.value))
            }
        }
        if closes, head.status >= 200 {
            fields.append(ProxyField("Connection", "close"))
        }
        var bytes = Array("\(guestVersion) \(head.status) \(reasonPhrase(head.status))\r\n".utf8)
        append(fields, to: &bytes)
        return bytes
    }

    // An answer of the proxy's own: Proxy-Status (RFC 9209) and a reason in plain text, then the connection closes.
    public static func refusal(status: Int, proxyStatus: String, reason: String, version: String) -> [UInt8] {
        let body = Array("OSMates: \(reason)\n".utf8)
        let fields = [
            ProxyField("Content-Type", "text/plain; charset=utf-8"),
            ProxyField("Content-Length", String(body.count)),
            ProxyField("Proxy-Status", proxyStatus),
            ProxyField("Cache-Control", "no-store"),
            ProxyField("Connection", "close"),
        ]
        var bytes = Array("\(version == "HTTP/1.0" ? version : "HTTP/1.1") \(status) \(reasonPhrase(status))\r\n".utf8)
        append(fields, to: &bytes)
        return bytes + body
    }

    public static func chunk(_ data: [UInt8]) -> [UInt8] {
        guard !data.isEmpty else { return [] }
        return Array(String(data.count, radix: 16).utf8) + [13, 10] + data + [13, 10]
    }

    public static func lastChunk(trailers: [ProxyField]) -> [UInt8] {
        var bytes = Array("0\r\n".utf8)
        append(withoutConnectionFields(trailers).filter { !$0.isNamed("Host") }, to: &bytes)
        return bytes
    }

    // The fields with the connection's own and every field the Connection field names, which concern this hop only.
    static func withoutConnectionFields(_ fields: [ProxyField]) -> [ProxyField] {
        var named = connectionFields
        for field in fields where field.isNamed("Connection") {
            for option in String(decoding: field.value, as: UTF8.self).split(separator: ",") {
                named.insert(option.trimmingCharacters(in: .whitespaces).lowercased())
            }
        }
        return fields.filter { !named.contains($0.name.lowercased()) }
    }

    static func append(_ fields: [ProxyField], to bytes: inout [UInt8]) {
        for field in fields {
            bytes += Array(field.name.utf8) + Array(": ".utf8) + field.value + [13, 10]
        }
        bytes += [13, 10]
    }

    // RFC 9110 15 and RFC 6585; a status without one gets an empty reason, which RFC 9112 4 allows. The service's own
    // reason never reaches the guest, as it could carry what the request sent.
    static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 100: "Continue"
        case 101: "Switching Protocols"
        case 103: "Early Hints"
        case 200: "OK"
        case 201: "Created"
        case 202: "Accepted"
        case 203: "Non-Authoritative Information"
        case 204: "No Content"
        case 205: "Reset Content"
        case 206: "Partial Content"
        case 300: "Multiple Choices"
        case 301: "Moved Permanently"
        case 302: "Found"
        case 303: "See Other"
        case 304: "Not Modified"
        case 305: "Use Proxy"
        case 307: "Temporary Redirect"
        case 308: "Permanent Redirect"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 402: "Payment Required"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 406: "Not Acceptable"
        case 407: "Proxy Authentication Required"
        case 408: "Request Timeout"
        case 409: "Conflict"
        case 410: "Gone"
        case 411: "Length Required"
        case 412: "Precondition Failed"
        case 413: "Content Too Large"
        case 414: "URI Too Long"
        case 415: "Unsupported Media Type"
        case 416: "Range Not Satisfiable"
        case 417: "Expectation Failed"
        case 421: "Misdirected Request"
        case 422: "Unprocessable Content"
        case 426: "Upgrade Required"
        case 428: "Precondition Required"
        case 429: "Too Many Requests"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        case 502: "Bad Gateway"
        case 503: "Service Unavailable"
        case 504: "Gateway Timeout"
        case 505: "HTTP Version Not Supported"
        case 511: "Network Authentication Required"
        default: ""
        }
    }
}
