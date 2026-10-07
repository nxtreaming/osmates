import Foundation

/// The cloud-init NoCloud data source for a machine: the files of its `cidata` volume (ADR-0015).
public struct CloudInitSeed: Hashable, Sendable {
    /// Changes whenever cloud-init should treat the machine as new, for example after a clone.
    public var instanceID: String
    public var hostname: String
    /// The account created for the person and their agents.
    public var user: String
    public var authorizedKeys: [String]
    /// The machine's network device, which the network configuration matches.
    public var macAddress: MACAddress
    /// Name servers the guest uses besides the one DHCP offers. The NAT gateway's DNS proxy does not answer when
    /// another DNS server holds port 53 on the host (ADR-0015).
    public var nameservers: [IPv4Address]

    public init(
        instanceID: String,
        hostname: String,
        user: String,
        authorizedKeys: [String] = [],
        macAddress: MACAddress,
        nameservers: [IPv4Address] = []
    ) {
        self.instanceID = instanceID
        self.hostname = hostname
        self.user = user
        self.authorizedKeys = authorizedKeys
        self.macAddress = macAddress
        self.nameservers = nameservers
    }

    /// The line the guest writes to its virtio console when it has finished booting, followed by its addresses.
    public static let readyMarker = "OSMATES-READY"

    /// The files of the volume, by name.
    public var files: [String: String] {
        ["meta-data": metaData, "user-data": userData, "network-config": networkConfig]
    }

    var metaData: String {
        YAML.render(.map([("instance-id", .string(instanceID)), ("local-hostname", .string(hostname))]))
    }

    var userData: String {
        var account: [(String, YAML)] = [
            ("name", .string(user)),
            ("shell", .string("/bin/bash")),
            ("sudo", .string("ALL=(ALL) NOPASSWD:ALL")),
            ("lock_passwd", .bool(true)),
        ]
        if !authorizedKeys.isEmpty {
            account.append(("ssh_authorized_keys", .list(authorizedKeys.map(YAML.string))))
        }
        let document = YAML.map([
            ("users", .list([.map(account)])),
            (
                "write_files",
                .list([
                    .map([
                        ("path", .string(Self.readyScriptPath)),
                        ("permissions", .string("0755")),
                        ("content", .string(readyScript)),
                    ])
                ])
            ),
        ])
        return "#cloud-config\n" + YAML.render(document)
    }

    /// cloud-init's final stage runs the scripts in this folder on every boot, including the first.
    static let readyScriptPath = "/var/lib/cloud/scripts/per-boot/osmates-ready"

    /// Reports that the machine has booted and cloud-init has finished, with the guest's addresses.
    var readyScript: String {
        """
        #!/bin/sh
        echo "\(Self.readyMarker) $(hostname -I)" > /dev/hvc0

        """
    }

    /// Network configuration version 2: DHCP on the machine's device, plus the extra name servers.
    var networkConfig: String {
        var device: [(String, YAML)] = [
            ("match", .map([("macaddress", .string(macAddress.description))])),
            ("dhcp4", .bool(true)),
        ]
        if !nameservers.isEmpty {
            device.append(("nameservers", .map([("addresses", .list(nameservers.map { .string($0.description) }))])))
        }
        return YAML.render(.map([("version", .integer(2)), ("ethernets", .map([("primary", .map(device))]))]))
    }
}

/// A small YAML writer for the documents above. Every string is a double-quoted scalar with JSON escapes, which
/// YAML 1.1 and 1.2 both read, so no value can change the document's structure.
enum YAML: Hashable, Sendable {
    case string(String)
    case integer(Int)
    case bool(Bool)
    case list([YAML])
    case map([(String, YAML)])

    static func render(_ node: YAML) -> String {
        lines(node, indent: 0).map { $0 + "\n" }.joined()
    }

    private static func lines(_ node: YAML, indent: Int) -> [String] {
        let pad = String(repeating: " ", count: indent)
        switch node {
        case .map(let pairs):
            return pairs.flatMap { key, value -> [String] in
                if let scalar = value.inline {
                    return ["\(pad)\(key): \(scalar)"]
                }
                return ["\(pad)\(key):"] + lines(value, indent: indent + 2)
            }
        case .list(let items):
            return items.flatMap { item -> [String] in
                if let scalar = item.inline {
                    return ["\(pad)- \(scalar)"]
                }
                // A map item starts on the dash's line; its other keys align with the first.
                var nested = lines(item, indent: indent + 2)
                nested[0] = pad + "- " + nested[0].dropFirst(indent + 2)
                return nested
            }
        default:
            return [pad + (node.inline ?? "")]
        }
    }

    /// The node on one line: a scalar, an empty collection, or a list of scalars in flow style.
    private var inline: String? {
        switch self {
        case .string(let text): Self.quoted(text)
        case .integer(let value): String(value)
        case .bool(let value): value ? "true" : "false"
        case .list(let items) where items.isEmpty: "[]"
        case .map(let pairs) where pairs.isEmpty: "{}"
        case .list(let items) where items.allSatisfy(\.isScalar):
            "[" + items.compactMap(\.inline).joined(separator: ", ") + "]"
        default: nil
        }
    }

    private var isScalar: Bool {
        switch self {
        case .string, .integer, .bool: true
        case .list, .map: false
        }
    }

    private static func quoted(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\t": result += "\\t"
            case "\r": result += "\\r"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F:
                result += String(format: "\\u%04X", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }

    static func == (lhs: YAML, rhs: YAML) -> Bool {
        render(lhs) == render(rhs)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(Self.render(self))
    }
}
