import Foundation
import OSMatesDomain
import OSMatesPresentation

// What Network Activity says: its rows' results and reasons, its empty states and the rule its Allow sheet adds
// (ADR-0086 decision 15).
public enum NetworkActivityWords {
    public static func title(machine: String) -> String {
        String(localized: "\(machine) Network Activity", bundle: .module)
    }

    public static func result(_ result: NetworkActivityModel.Result) -> String {
        switch result {
        case .allowed: String(localized: "Allowed", bundle: .module)
        case .refused: String(localized: "Refused", bundle: .module)
        case .unknown: String(localized: "Unknown", bundle: .module)
        }
    }

    public static func symbol(_ result: NetworkActivityModel.Result) -> String {
        switch result {
        case .allowed: "checkmark.circle"
        case .refused: "xmark.circle"
        case .unknown: "questionmark.circle"
        }
    }

    // Why the filter decided so, as a sentence.
    public static func reason(_ reason: EgressReason) -> String {
        switch reason {
        case .open: String(localized: "Network access is open", bundle: .module)
        case .rule: String(localized: "A rule allows it", bundle: .module)
        case .noRule: String(localized: "No rule allows it", bundle: .module)
        case .unresolved: String(localized: "OSMates did not resolve the name to that address", bundle: .module)
        case .nameMismatch:
            String(localized: "The name it sent is not allowed or not at that address", bundle: .module)
        case .addressMismatch: String(localized: "The address is not the name’s", bundle: .module)
        case .noServerName: String(localized: "The connection names no server", bundle: .module)
        case .notInspectable: String(localized: "OSMates cannot read where the connection goes", bundle: .module)
        case .rebinding: String(localized: "The answer named an address on a private network", bundle: .module)
        case .blockedMode: String(localized: "The machine’s network access is blocked", bundle: .module)
        case .policyChanged: String(localized: "Its network access changed", bundle: .module)
        case .localName: String(localized: "The name is answered on the machine’s network", bundle: .module)
        case .spoofed: String(localized: "The machine sent from an address that is not its own", bundle: .module)
        case .limit: String(localized: "A limit was reached", bundle: .module)
        case .link: String(localized: "The frame failed a link-layer check", bundle: .module)
        case .detached: String(localized: "The network is off", bundle: .module)
        case .loopback: String(localized: "This Mac’s loopback is never reached", bundle: .module)
        case .host: String(localized: "This Mac is reached only through rules for it", bundle: .module)
        case .credential: String(localized: "A credential is granted for the host", bundle: .module)
        case .grantEnded: String(localized: "The credential’s grant to the machine ended", bundle: .module)
        case .refusedRequest:
            String(localized: "The request is ambiguous or names another host", bundle: .module)
        case .upstream: String(localized: "The service could not be reached safely", bundle: .module)
        }
    }

    public static let noTraffic = String(localized: "No Traffic Yet", bundle: .module)
    public static let noTrafficDetail = String(
        localized: "What the machine reaches for shows here as it happens.", bundle: .module)
    public static let noRefusals = String(localized: "Nothing Refused", bundle: .module)
    public static let noRefusalsDetail = String(
        localized: "No refusals are recorded in the machine’s recent traffic.", bundle: .module)
    public static let notShown = String(localized: "Traffic Not Shown", bundle: .module)
    public static let notLimited = String(
        localized: "OSMates sees this machine’s traffic only while its network access is limited.", bundle: .module)

    // "Allow TCP 443 to api.example.com?": what the rule lets through, in words, before it is added.
    public static func allowQuestion(_ rule: EgressRule) -> String {
        let destination =
            switch rule.destination {
            case .name(let pattern): pattern.description
            case .addresses(let range): range.description
            case .host: String(localized: "this Mac", bundle: .module)
            case .preset(let preset): preset.rawValue
            }
        guard let through = through(rule) else {
            return String(localized: "Allow every port of \(destination)?", bundle: .module)
        }
        return String(localized: "Allow \(through) to \(destination)?", bundle: .module)
    }

    // A name without ports is TCP 80 and 443; a range without ports is every port (ADR-0086).
    static func through(_ rule: EgressRule) -> String? {
        let ports: [PortRange]
        if let given = rule.ports {
            ports = given
        } else if case .name = rule.destination, let web = PortRange(80), let secure = PortRange(443) {
            ports = [web, secure]
        } else {
            return nil
        }
        let list = ports.map(\.description).formatted(.list(type: .and))
        switch rule.transport {
        case .udp?: return String(localized: "UDP \(list)", bundle: .module)
        case .tcp?, nil: return String(localized: "TCP \(list)", bundle: .module)
        }
    }

    public static func allowMessage(machine: String) -> String {
        String(
            localized:
                "OSMates adds this rule to the allowed destinations of “\(machine)”, which Machine Settings lists. It applies while Network Access is Allowed Destinations Only.",
            bundle: .module)
    }
}
