import Foundation
import OSMatesDomain

// The Proxy-Status field (RFC 9209): the proxy's own answers name an error type, and a forwarded response whose request
// carried a placeholder outside its place says where.
public enum ProxyStatus {
    public static let name = "osmates"

    public enum ErrorType: String, Sendable {
        case requestError = "http_request_error"
        case requestDenied = "http_request_denied"
        case destinationUnavailable = "destination_unavailable"
        case destinationIPProhibited = "destination_ip_prohibited"
        case connectionRefused = "connection_refused"
        case connectionTimeout = "connection_timeout"
        case tlsCertificateError = "tls_certificate_error"
        case tlsProtocolError = "tls_protocol_error"
        case protocolError = "http_protocol_error"
        case contentCoding = "http_response_content_coding"
        case transferCoding = "http_response_transfer_coding"
        case upgradeFailed = "http_upgrade_failed"
        case responseIncomplete = "http_response_incomplete"
    }

    public static func error(_ type: ErrorType, details: String) -> String {
        "\(name); error=\(type.rawValue); details=\(string(details))"
    }

    // Each place once, in the order of the request.
    public static func misplaced(_ misplacements: [CredentialSubstitution.Misplacement]) -> String? {
        var seen: Set<String> = []
        let places = misplacements.map(\.location.description).filter { seen.insert($0).inserted }
        guard !places.isEmpty else { return nil }
        return "\(name); details=\(string("placeholder outside its place: " + places.joined(separator: ", ")))"
    }

    public static func refusal(_ refusal: CredentialSubstitution.Refusal) -> String {
        error(refusal.status == 400 ? .requestError : .requestDenied, details: refusal.reason.sentence)
    }

    // An sf-string: printable ASCII, with backslash and quote escaped (RFC 8941 3.3.3).
    static func string(_ text: String) -> String {
        var escaped = "\""
        for scalar in text.unicodeScalars where (0x20...0x7E).contains(scalar.value) {
            if scalar == "\\" || scalar == "\"" { escaped.append("\\") }
            escaped.unicodeScalars.append(scalar)
        }
        return escaped + "\""
    }
}
