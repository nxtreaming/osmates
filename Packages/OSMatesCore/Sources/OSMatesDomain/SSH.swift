import Foundation

// One line of an OpenSSH public key; an error never repeats a guest's line (ADR-0056).
public struct SSHPublicKey: Hashable, Sendable {
    public static let types: Set<String> = [
        "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa",
    ]
    public static let maximumBlobSize = 2048
    // RFC 8709: the type and a 32-byte key, each after its 4-byte length.
    static let ed25519BlobSize = 4 + 11 + 4 + 32

    public let type: String
    public let blob: Data

    public init(_ data: Data) throws(SSHKeyError) {
        guard let text = String(validating: data, as: UTF8.self) else { throw .notText }
        try self.init(line: text)
    }

    public init(line text: String) throws(SSHKeyError) {
        var bytes = Array(text.utf8)
        if bytes.last == 0x0A { bytes.removeLast() }
        if bytes.last == 0x0D { bytes.removeLast() }
        guard !bytes.contains(0x0A) else { throw .notOneLine }
        guard !bytes.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { throw .controlCharacter }
        let fields = bytes.split(separator: 0x20, maxSplits: 2)
        guard fields.count >= 2 else { throw .malformed }
        let type = String(decoding: fields[0], as: UTF8.self)
        guard Self.types.contains(type) else { throw .unknownType }
        let encoded = String(decoding: fields[1], as: UTF8.self)
        guard let blob = Data(base64Encoded: encoded), !blob.isEmpty, blob.base64EncodedString() == encoded else {
            throw .malformedKey
        }
        guard blob.count <= Self.maximumBlobSize else { throw .tooLarge }
        let name = Array(type.utf8)
        guard blob.count >= 4 + name.count, Self.length(in: blob, at: 0) == name.count,
            Array(blob[blob.startIndex + 4..<blob.startIndex + 4 + name.count]) == name
        else { throw .typeMismatch }
        if type == "ssh-ed25519" {
            guard blob.count == Self.ed25519BlobSize, Self.length(in: blob, at: 15) == 32 else { throw .wrongSize }
        }
        self.type = type
        self.blob = blob
    }

    private static func length(in blob: Data, at offset: Int) -> Int {
        blob.dropFirst(offset).prefix(4).reduce(0) { $0 << 8 | Int($1) }
    }

    // The comment is left out: a host key's names the guest, and the machine key's is ours.
    public var line: String {
        "\(type) \(blob.base64EncodedString())"
    }

    // A line of a known_hosts file, sshd(8) "SSH_KNOWN_HOSTS FILE FORMAT", without a marker.
    public func knownHostsLine(alias: String) -> String {
        "\(alias) \(line)"
    }
}

public enum SSHKeyError: Error, Equatable, Sendable {
    case notText, notOneLine, controlCharacter, malformed, unknownType, malformedKey, tooLarge, typeMismatch
    case wrongSize
}

extension SSHKeyError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .notText: "The key is not UTF-8 text."
        case .notOneLine: "The key is more than one line."
        case .controlCharacter: "The key holds a control character."
        case .malformed: "The key is not a type and a key in base64."
        case .unknownType: "The key's type is not one OSMates accepts."
        case .malformedKey: "The key's base64 does not decode."
        case .tooLarge: "The key is longer than \(SSHPublicKey.maximumBlobSize) bytes."
        case .typeMismatch: "The key's data names another type."
        case .wrongSize: "The key's data has the wrong size for its type."
        }
    }
}

// Where sshd keeps its host keys' public halves, which the guest agent reads (ADR-0056).
public enum SSHHostKeys {
    public static let maximumFileSize = 16 * 1024
    static let names = ["ssh_host_ed25519_key.pub", "ssh_host_ecdsa_key.pub", "ssh_host_rsa_key.pub"]

    public static func paths(for system: GuestOperatingSystem) -> [String] {
        switch system {
        case .linux, .macOS, .freeBSD: names.map { "/etc/ssh/\($0)" }
        case .windows: names.map { #"C:\ProgramData\ssh\"# + $0 }
        }
    }
}

// Adding OpenSSH Server opens port 22 to private networks only and Windows counts OSMates' network as public, so the
// lines give OpenSSH-Server-In-TCP every profile (ADR-0056).
public enum WindowsOpenSSH {
    public static let firewallRule = "OpenSSH-Server-In-TCP"
    static let startScript = "Set-Service sshd -StartupType Automatic; Start-Service sshd"
    static let firewallScript = "Set-NetFirewallRule -Name \(firewallRule) -Profile Any"

    public static func installLine(for machine: String) -> String {
        line(
            for: machine,
            "Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0; \(startScript); \(firewallScript)")
    }

    public static func startLine(for machine: String) -> String {
        line(for: machine, "\(startScript); \(firewallScript)")
    }

    public static func firewallLine(for machine: String) -> String {
        line(for: machine, firewallScript)
    }

    public static func restartLine(for machine: String) -> String {
        line(for: machine, "Restart-Service sshd")
    }

    // Guest commands, which the reader runs in the guest as they like.
    private static func line(for machine: String, _ script: String) -> String {
        "in an administrator PowerShell in \(machine), run: \(script)"
    }
}

// The host keys pinned at a machine's first connection against what its guest reports now (ADR-0056).
public enum SSHHostKeyPin {
    public enum Outcome: Hashable, Sendable {
        case unpinned, matches, changed
    }

    // A key of a pinned type that differs, or none of the pinned keys, is a change; a new type is not.
    public static func check(pinned: [SSHPublicKey]?, read: [SSHPublicKey]) -> Outcome {
        guard let pinned, !pinned.isEmpty else { return .unpinned }
        let kept = Set(pinned)
        let types = Set(pinned.map(\.type))
        guard read.contains(where: kept.contains),
            !read.contains(where: { types.contains($0.type) && !kept.contains($0) })
        else { return .changed }
        return .matches
    }
}

// The pinned host key is the boundary; this only narrows the addresses ssh may dial (ADR-0056).
public enum SSHRoute {
    public static let maximumAttempts = 4
    public static let budget = Duration.seconds(15)

    public static func ipv4(_ addresses: [GuestAddress]) -> [IPv4Address] {
        var seen = Set<IPv4Address>()
        return addresses.compactMap { IPv4Address($0.address) }.filter { seen.insert($0).inserted }
    }

    public static func candidates(_ guest: [GuestAddress], subnets: [IPv4Subnet], macAddresses: [IPv4Address])
        -> [IPv4Address]
    {
        candidates(ipv4(guest), subnets: subnets, macAddresses: macAddresses)
    }

    public static func candidates(_ addresses: [IPv4Address], subnets: [IPv4Subnet], macAddresses: [IPv4Address])
        -> [IPv4Address]
    {
        let own = Set(macAddresses)
        var seen = Set<IPv4Address>()
        return addresses.filter { address in
            guard !own.contains(address), !isSpecial(address), seen.insert(address).inserted else { return false }
            return subnets.contains { subnet in
                guard subnet.contains(address) else { return false }
                guard subnet.prefixLength <= 30 else { return true }
                let broadcast = subnet.address.value | ~subnet.mask.value
                return address != subnet.address && address.value != broadcast
            }
        }
    }

    // This network, loopback, link-local, multicast and the limited broadcast.
    private static func isSpecial(_ address: IPv4Address) -> Bool {
        let first = address.value >> 24
        return first == 0 || first == 127 || address.value >> 16 == 0xA9FE || first >> 4 == 0xE
            || address.value == .max
    }
}

// `<host name>.osmates` always; `<host name>` unless the person's ssh configuration, this Mac or localhost has it
// (ADR-0056, ADR-0235).
public enum SSHHostNames {
    public static let domain = "osmates"

    public struct Scan: Equatable, Sendable {
        // The patterns of `Host` lines and of `Match host` and `Match originalhost`, without negations or a lone `*`.
        public var patterns: [String] = []
        public var includes: [String] = []

        public init(patterns: [String] = [], includes: [String] = []) {
            self.patterns = patterns
            self.includes = includes
        }
    }

    public enum Conflict: Codable, Hashable, Sendable {
        case pattern(String)
        case reserved
        // An agent named it, so it gets no bare name that ssh would take for the person's (ADR-0077).
        case madeByAgent
    }

    public static func qualified(_ name: String) -> String {
        "\(name).\(domain)"
    }

    public static func reserved(macName: String) -> Set<String> {
        let label = macName.split(separator: ".").first.map { $0.lowercased() } ?? ""
        return label.isEmpty ? ["localhost"] : ["localhost", label]
    }

    public static func scan(_ text: String) -> Scan {
        var scan = Scan()
        for line in text.split(whereSeparator: \.isNewline) {
            guard let directive = Self.directive(line) else { continue }
            switch directive.keyword {
            case "host":
                scan.patterns += directive.arguments.filter(counts)
            case "match":
                scan.patterns += matchPatterns(directive.arguments)
            case "include":
                scan.includes += directive.arguments
            default:
                break
            }
        }
        return scan
    }

    // ssh_config(5): a keyword, lower-cased here, then its arguments after whitespace or `=`; quotes group, and a `#`
    // ends a line. Nil for a blank line or a comment.
    public static func directive(_ line: Substring) -> (keyword: String, arguments: [String])? {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        let keyword = trimmed.prefix { $0 != " " && $0 != "\t" && $0 != "=" }
        guard !keyword.isEmpty, !keyword.hasPrefix("#") else { return nil }
        var rest = trimmed.dropFirst(keyword.count).drop { $0 == " " || $0 == "\t" }
        if rest.first == "=" {
            rest = rest.dropFirst().drop { $0 == " " || $0 == "\t" }
        }
        return (keyword.lowercased(), arguments(rest))
    }

    private static func counts(_ pattern: String) -> Bool {
        !pattern.isEmpty && !pattern.hasPrefix("!") && pattern != "*"
    }

    // As OpenSSH's match_cfg_line: a criterion takes its argument after `=` or as the next word.
    private static func matchPatterns(_ arguments: [String]) -> [String] {
        var patterns: [String] = []
        var index = 0
        while index < arguments.count {
            var criterion = Substring(arguments[index])
            index += 1
            let negated = criterion.hasPrefix("!")
            if negated { criterion = criterion.dropFirst() }
            if ["all", "canonical", "final"].contains(criterion.lowercased()) { continue }
            let argument: String?
            if let equals = criterion.firstIndex(of: "=") {
                argument = String(criterion[criterion.index(after: equals)...])
                criterion = criterion[..<equals]
            } else {
                argument = index < arguments.count ? arguments[index] : nil
                index += 1
            }
            if !negated, ["host", "originalhost"].contains(criterion.lowercased()), let argument {
                patterns += argument.split(separator: ",").map(String.init).filter(counts)
            }
        }
        return patterns
    }

    // As OpenSSH's argv_split: whitespace separates, quotes group, a backslash escapes a quote, a backslash or a space,
    // and a `#` that starts an argument ends the line.
    static func arguments(_ text: Substring) -> [String] {
        var arguments: [String] = []
        var current = ""
        var inArgument = false
        var quote: Character?
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if quote == nil, character == " " || character == "\t" {
                if inArgument { arguments.append(current) }
                current = ""
                inArgument = false
            } else if quote == nil, !inArgument, character == "#" {
                break
            } else if character == "\\", next < text.endIndex,
                ["'", "\"", "\\"].contains(text[next]) || (quote == nil && text[next] == " ")
            {
                current.append(text[next])
                inArgument = true
                index = text.index(after: next)
                continue
            } else if quote == nil, character == "\"" || character == "'" {
                quote = character
                inArgument = true
            } else if character == quote {
                quote = nil
            } else {
                current.append(character)
                inArgument = true
            }
            index = next
        }
        if inArgument { arguments.append(current) }
        return arguments
    }

    // ssh's `*` and `?`, without regard to case.
    public static func matches(_ name: String, pattern: String) -> Bool {
        let name = Array(name.lowercased())
        let pattern = Array(pattern.lowercased())
        var (n, p) = (0, 0)
        var backtrack: (pattern: Int, name: Int)?
        while n < name.count {
            if p < pattern.count, pattern[p] == "?" || pattern[p] == name[n] {
                n += 1
                p += 1
            } else if p < pattern.count, pattern[p] == "*" {
                backtrack = (p, n)
                p += 1
            } else if let star = backtrack {
                p = star.pattern + 1
                n = star.name + 1
                backtrack = (star.pattern, star.name + 1)
            } else {
                return false
            }
        }
        while p < pattern.count, pattern[p] == "*" { p += 1 }
        return p == pattern.count
    }

    public static func conflict(of name: String, patterns: [String], reserved: Set<String>) -> Conflict? {
        if reserved.contains(name.lowercased()) { return .reserved }
        return patterns.first { matches(name, pattern: $0) }.map(Conflict.pattern)
    }

    // Only osmatesd applies this, when it writes its file; the app and the CLI show the names it reports. ssh reaches a
    // machine by its host name (ADR-0235).
    public static func names(for machine: MachineConfiguration, taken patterns: [String], reserved: Set<String>)
        -> SSHNames
    {
        SSHNames(
            hostName: machine.hostName,
            withheld: machine.creator != nil
                ? .madeByAgent : conflict(of: machine.hostName, patterns: patterns, reserved: reserved))
    }
}

// A library machine's names in OSMates' ssh_config, and why its bare host name is not one of them (ADR-0056).
public struct SSHNames: Codable, Hashable, Sendable {
    public var hostName: String
    public var withheld: SSHHostNames.Conflict?

    public init(hostName: String, withheld: SSHHostNames.Conflict? = nil) {
        self.hostName = hostName
        self.withheld = withheld
    }

    public var served: [String] {
        let qualified = SSHHostNames.qualified(hostName)
        return withheld == nil ? [hostName, qualified] : [qualified]
    }

    // What a client hands ssh: the bare host name when it is served.
    public var dialed: String { served[0] }
}

// What a client needs for ssh, once osmatesd has authorized the machine's key and pinned its host keys (ADR-0056).
public struct SSHEndpoint: Codable, Hashable, Sendable {
    public var name: String
    public var hostName: String
    public var system: GuestOperatingSystem
    public var home: String
    // The guest's IPv4 addresses as its agent reports them.
    public var addresses: [IPv4Address]
    public var configuration: URL

    public init(
        name: String, hostName: String, system: GuestOperatingSystem, home: String, addresses: [IPv4Address],
        configuration: URL
    ) {
        self.name = name
        self.hostName = hostName
        self.system = system
        self.home = home
        self.addresses = addresses
        self.configuration = configuration
    }
}

public struct SSHHostEntry: Hashable, Sendable {
    public var names: SSHNames
    public var id: VirtualMachineID
    public var user: String
    public var identity: URL
    public var knownHosts: URL

    public init(names: SSHNames, id: VirtualMachineID, user: String, identity: URL, knownHosts: URL) {
        self.names = names
        self.id = id
        self.user = user
        self.identity = identity
        self.knownHosts = knownHosts
    }
}

// OSMates' ssh_config(5) file, a block for each library machine (ADR-0056).
public enum SSHConfiguration {
    public static let header = """
        # OSMates writes this file for ssh: a block for each machine of its library. It changes with the library, so
        # edits here are lost.

        """

    public static func alias(of id: VirtualMachineID) -> String {
        id.description.lowercased()
    }

    public static func text(for entries: [SSHHostEntry], command: URL) -> String {
        // ssh runs ProxyCommand with the person's shell; %r, an account a Windows guest reported, may start with -.
        let proxy = "\(ShellWords.quoted(command.path).replacing("%", with: "%%")) ssh-proxy --"
        let blocks = entries.sorted { $0.names.hostName < $1.names.hostName }.map { entry in
            let user = isPlainUser(entry.user) ? "\n  User \(entry.user)" : ""
            return """

                Host \(entry.names.served.joined(separator: " "))\(user)
                  Port 22
                  HostKeyAlias \(alias(of: entry.id))
                  UserKnownHostsFile \(quoted(entry.knownHosts.path))
                  GlobalKnownHostsFile /dev/null
                  StrictHostKeyChecking yes
                  UpdateHostKeys no
                  CheckHostIP no
                  CanonicalizeHostname no
                  IdentityFile \(quoted(entry.identity.path))
                  IdentitiesOnly yes
                  PreferredAuthentications publickey
                  AddKeysToAgent no
                  ForwardAgent no
                  ForwardX11 no
                  ForwardX11Trusted no
                  ControlMaster no
                  ControlPath none
                  ProxyCommand \(proxy) \(entry.id) %p '%r'
                  ProxyUseFdpass yes

                """
        }
        return header + blocks.joined()
    }

    // An imported machine's name is empty until its agent reports one, and a Windows name may hold a space, which
    // ssh_config(5) refuses for the whole file. A name that is not one plain token gets no User line, and ssh takes
    // the person's; a quote, a `%` or a `$` could also reach ProxyCommand's shell through `%r` (ADR-0117).
    static func isPlainUser(_ user: String) -> Bool {
        !user.isEmpty
            && user.unicodeScalars.allSatisfy { scalar in
                !scalar.properties.isWhitespace && scalar.properties.generalCategory != .control
                    && !"'\"\\%#$`".unicodeScalars.contains(scalar)
            }
    }

    // A double-quoted argument of ssh_config(5), whose tokens start with `%`.
    static func quoted(_ path: String) -> String {
        let escaped = path.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"").replacing("%", with: "%%")
        return "\"\(escaped)\""
    }
}

extension SSHHostNames.Conflict: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case pattern, reserved, madeByAgent
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .pattern: .pattern
        case .reserved: .reserved
        case .madeByAgent: .madeByAgent
        }
    }
}

extension SSHHostNames.Conflict {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .pattern: self = .pattern(try coded.value("pattern"))
        case .reserved: self = .reserved
        case .madeByAgent: self = .madeByAgent
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .reserved, .madeByAgent: try CaseEncoder.name(encodedCase, to: encoder)
        case .pattern(let pattern):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(pattern, "pattern")
        }
    }
}
