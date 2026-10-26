import Foundation

public struct CloudInitSeed: Hashable, Sendable {
    public var instanceID: String
    public var hostname: String
    public var user: String
    // The Mac user's ID, so that the account owns the Mac user's files in a share (ADR-0082). Nil leaves the image's.
    public var uid: UInt32?
    public var authorizedKeys: [String]
    public var macAddress: MACAddress
    // The NAT gateway's DNS proxy fails when another server holds port 53 on the host (ADR-0015).
    public var nameservers: [IPv4Address]

    public init(
        instanceID: String,
        hostname: String,
        user: String,
        uid: UInt32? = nil,
        authorizedKeys: [String] = [],
        macAddress: MACAddress,
        nameservers: [IPv4Address] = []
    ) {
        self.instanceID = instanceID
        self.hostname = hostname
        self.user = user
        self.uid = uid
        self.authorizedKeys = authorizedKeys
        self.macAddress = macAddress
        self.nameservers = nameservers
    }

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
        // cloud-init's schema takes the ID as an integer; a string is deprecated.
        if let uid {
            account.append(("uid", .integer(Int(uid))))
        }
        if !authorizedKeys.isEmpty {
            account.append(("ssh_authorized_keys", .list(authorizedKeys.map(YAML.string))))
        }
        let files: [(path: String, permissions: String, content: String)] = [
            (Self.agentUnitPath, "0644", Self.agentUnit),
            (Self.agentInstallScriptPath, "0755", Self.agentInstallScript),
            (Self.consoleScriptPath, "0755", Self.consoleScript),
        ]
        let document = YAML.map([
            ("users", .list([.map(account)])),
            (
                "write_files",
                .list(
                    files.map { file in
                        .map([
                            ("path", .string(file.path)),
                            ("permissions", .string(file.permissions)),
                            ("content", .string(file.content)),
                        ])
                    })
            ),
        ])
        return "#cloud-config\n" + YAML.render(document)
    }

    // MARK: - Guest agent (ADR-0016)

    public static let agentFileName = "osmates-agent"
    static let agentPath = GuestAgentPackage.program(for: .linux)
    static let agentUnitPath = "/etc/systemd/system/osmates-agent.service"

    static let agentUnit = """
        [Unit]
        Description=OSMates guest agent
        StartLimitIntervalSec=0

        [Service]
        ExecStart=\(agentPath)
        Restart=always
        RestartSec=2

        [Install]
        WantedBy=multi-user.target

        """

    // cloud-init runs per-boot scripts on every boot, including the first.
    static let agentInstallScriptPath = "/var/lib/cloud/scripts/per-boot/osmates-agent"

    static let agentInstallScript = """
        #!/bin/sh
        set -eu
        volume=$(blkid -L cidata || blkid -L CIDATA || true)
        [ -n "$volume" ] || exit 0
        mount_point=$(mktemp -d)
        mount -o ro "$volume" "$mount_point"
        status=unchanged
        new="$mount_point/\(agentFileName)"
        if [ -f "$new" ] && { [ ! -f \(agentPath) ] || [ "$(sha256sum < "$new")" != "$(sha256sum < \(agentPath))" ]; }
        then
            install -m 0755 "$new" \(agentPath).new
            mv \(agentPath).new \(agentPath)
            status=changed
        fi
        umount "$mount_point"
        rmdir "$mount_point"
        [ -f \(agentPath) ] || exit 0
        systemctl enable osmates-agent.service
        if [ "$status" = changed ]; then
            systemctl restart osmates-agent.service
        else
            systemctl start osmates-agent.service
        fi

        """

    // MARK: - Kernel console (ADR-0073)

    // cloud-init runs per-instance scripts once, at the first boot: the kernel's messages reach serial.log from the
    // second. Both ways take the image's console= arguments out, as Ubuntu's console=tty1 would take the VT from tty0,
    // which stays /dev/console. GRUB reads the disk without replaying its journal, so the new menu is frozen into
    // place: a snapshot's disk taken minutes later, or a power cut, otherwise leaves GRUB at its prompt (ADR-0079).
    static let consoleScriptPath = "/var/lib/cloud/scripts/per-instance/osmates-console"

    static let consoleScript = """
        #!/bin/sh
        set -eu
        if command -v grubby > /dev/null; then
            grubby --update-kernel=ALL --args="console=hvc0 console=tty0"
        elif command -v update-grub > /dev/null; then
            mkdir -p /etc/default/grub.d
            cat > /etc/default/grub.d/90-osmates-console.cfg << 'EOF'
        \(consoleGrubSettings)EOF
            update-grub
        fi
        boot=$(findmnt -n -o TARGET -T /boot)
        if fsfreeze --freeze "$boot"; then
            fsfreeze --unfreeze "$boot"
        fi

        """

    // grub-mkconfig sources this with sh after the image's settings.
    static let consoleGrubSettings = """
        GRUB_CMDLINE_LINUX="$(printf %s "${GRUB_CMDLINE_LINUX-}" | sed -E 's/(^| )console=[^ ]*//g')"
        GRUB_CMDLINE_LINUX_DEFAULT="$(printf %s "${GRUB_CMDLINE_LINUX_DEFAULT-}" | sed -E 's/(^| )console=[^ ]*//g')"
        GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT console=hvc0 console=tty0"

        """

    var networkConfig: String {
        var device: [(String, YAML)] = [
            ("match", .map([("macaddress", .string(macAddress.description))])),
            ("dhcp4", .bool(true)),
            // A clone keeps the systemd machine ID that networkd derives its client ID from by default.
            ("dhcp-identifier", .string("mac")),
        ]
        if !nameservers.isEmpty {
            device.append(("nameservers", .map([("addresses", .list(nameservers.map { .string($0.description) }))])))
        }
        return YAML.render(.map([("version", .integer(2)), ("ethernets", .map([("primary", .map(device))]))]))
    }
}

// Every string is a double-quoted scalar, so no value can change the document's structure.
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
