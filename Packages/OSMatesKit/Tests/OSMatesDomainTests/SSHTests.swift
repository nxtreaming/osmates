import Foundation
import OSMatesDomain
import Testing

// Lines ssh-keygen wrote, with its comment.
enum SSHKeyLines {
    static let ed25519 =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKx486SkxSYQRKNGegDs5OqhOs+OOcmWmQpF7H7BG5ql root@fixture"
    static let ecdsa =
        "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBDXdCjEgLyQUVJ9ESBnUuxq6fsvw6eGQKrOF+EDa"
        + "bGvCqiN4Ke8044E7hk9INBzWurQoouQaIJ1PRNKGTVa8s3g= root@fixture"
    static let rsa =
        "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQCa6lBkxgOck4Fw5WOdY55H1XMtFRzZPp2sFAORtb3uKcn93rS+SXo9f+khsxn9X41BzTqb3d"
        + "ep0bui8J0Ck0Sj1MTjHqqUTnyrgljA13Tb+vI3ND4AUH03uoyNQmTWcBZjjB9OzMn3GnOw5Vc5XRLZl6675dPu7YsVIcaYCBRP+xekrZvqw"
        + "tv+UH+RE6XLJkKvYlefForOogjiUCpf4CgjfbZ50vBiiwDushl1InWCIbfa0G2j1lyyLsLt61cqRRcPaaVOIuXLUSYe/GpoyFK+zMzQzVQAB"
        + "nYSFs8J/rBoeLsB47NtpTM9eDzDRIA5FZ0dnkSwvxl0Lugxwxi3bzrR root@fixture"

    // A blob of `type` whose key part has `size` bytes, after the type's own string.
    static func line(type: String, named name: String? = nil, keyBytes size: Int, fill: UInt8 = 7) -> String {
        let name = Array((name ?? type).utf8)
        var blob = Data([0, 0, 0, UInt8(name.count)] + name)
        blob.append(contentsOf: [
            UInt8(size >> 24 & 0xFF), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF),
        ])
        blob.append(Data(repeating: fill, count: size))
        return "\(type) \(blob.base64EncodedString())"
    }
}

@Suite struct SSHPublicKeyTests {
    @Test(arguments: [SSHKeyLines.ed25519, SSHKeyLines.ecdsa, SSHKeyLines.rsa])
    func parsesWhatSSHKeygenWrites(_ line: String) throws {
        let key = try SSHPublicKey(line: line + "\n")
        let fields = line.split(separator: " ")
        #expect(key.type == String(fields[0]))
        #expect(key.line == fields.prefix(2).joined(separator: " "), "the comment is dropped")
        #expect(try SSHPublicKey(line: key.line) == key)
        #expect(try SSHPublicKey(Data((line + "\r\n").utf8)) == key)
    }

    @Test func writesAKnownHostsLine() throws {
        let key = try SSHPublicKey(line: SSHKeyLines.ed25519)
        #expect(key.knownHostsLine(alias: "4f2c") == "4f2c \(key.line)")
    }

    @Test func refusesWhatIsNotAKeyLine() throws {
        let ed25519 = try SSHPublicKey(line: SSHKeyLines.ed25519)
        let base64 = ed25519.blob.base64EncodedString()
        let refused: [(String, SSHKeyError)] = [
            ("ssh-dss \(base64)", .unknownType),
            ("@cert-authority ssh-ed25519 \(base64)", .unknownType),
            ("* ssh-ed25519 \(base64)", .unknownType),
            ("ssh-ed25519 !!!!", .malformedKey),
            ("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI Kx486SkxSYQRKNGegDs5OqhOs+OOcmWmQpF7H7BG5ql", .malformedKey),
            ("ssh-ed25519 \(base64.dropLast())", .malformedKey),
            ("ssh-ed25519", .malformed),
            (SSHKeyLines.line(type: "ssh-ed25519", named: "ssh-rsa", keyBytes: 32), .typeMismatch),
            (SSHKeyLines.line(type: "ssh-ed25519", keyBytes: 31), .wrongSize),
            (SSHKeyLines.line(type: "ssh-ed25519", keyBytes: 33), .wrongSize),
            (SSHKeyLines.line(type: "ssh-rsa", keyBytes: 2100), .tooLarge),
            (SSHKeyLines.ed25519 + "\n" + SSHKeyLines.ed25519, .notOneLine),
            ("ssh-ed25519 \(base64) root\u{0}@fixture", .controlCharacter),
            ("ssh-ed25519 \(base64)\tcomment", .controlCharacter),
        ]
        for (line, error) in refused {
            #expect(throws: error, "\(line)") { try SSHPublicKey(line: line) }
            let description = String(describing: error)
            #expect(!description.contains(base64) && !description.contains("fixture"), "no error repeats the line")
        }
        #expect(throws: SSHKeyError.notText) { try SSHPublicKey(Data([0x73, 0x73, 0xFF, 0xFE])) }
    }

    @Test func ed25519KeysHaveTheirSizeExactly() throws {
        #expect(throws: Never.self) { try SSHPublicKey(line: SSHKeyLines.line(type: "ssh-ed25519", keyBytes: 32)) }
    }
}

@Suite struct SSHHostKeyPinTests {
    let ed25519: SSHPublicKey
    let ecdsa: SSHPublicKey
    let rsa: SSHPublicKey

    init() throws {
        ed25519 = try SSHPublicKey(line: SSHKeyLines.ed25519)
        ecdsa = try SSHPublicKey(line: SSHKeyLines.ecdsa)
        rsa = try SSHPublicKey(line: SSHKeyLines.rsa)
    }

    @Test func checksTheGuestsKeysAgainstThePin() throws {
        let other = try SSHPublicKey(line: SSHKeyLines.line(type: "ssh-ed25519", keyBytes: 32))
        #expect(SSHHostKeyPin.check(pinned: nil, read: [ed25519]) == .unpinned)
        #expect(SSHHostKeyPin.check(pinned: [ed25519, ecdsa], read: [ecdsa, ed25519]) == .matches)
        #expect(SSHHostKeyPin.check(pinned: [ed25519], read: [ed25519, rsa]) == .matches, "a new type is no change")
        #expect(SSHHostKeyPin.check(pinned: [ed25519, ecdsa], read: [other, ecdsa]) == .changed)
        #expect(SSHHostKeyPin.check(pinned: [ed25519], read: [rsa]) == .changed)
        #expect(SSHHostKeyPin.check(pinned: [ed25519], read: []) == .changed)
    }
}

@Suite struct SSHRouteTests {
    let mac = [IPv4Subnet("192.168.64.0/24")].compactMap(\.self)

    func address(_ text: String) -> IPv4Address? {
        IPv4Address(text)
    }

    @Test func keepsTheGuestsAddressesOnTheMacsNetworks() {
        let guest = [
            GuestAddress(interface: "enp0s1", address: "192.168.64.5"),
            GuestAddress(interface: "docker0", address: "172.17.0.1"),
            GuestAddress(interface: "enp0s1", address: "fd00::5"),
            GuestAddress(interface: "lo", address: "127.0.0.1"),
        ]
        let own = [address("192.168.64.1")].compactMap(\.self)
        #expect(SSHRoute.candidates(guest, subnets: mac, macAddresses: own) == [address("192.168.64.5")])
    }

    @Test func dropsTheMacsOwnAndSpecialAddresses() {
        let refused = ["192.168.64.1", "192.168.64.0", "192.168.64.255", "169.254.3.4", "224.0.0.251"]
            .compactMap(address)
        let own = [address("192.168.64.1")].compactMap(\.self)
        let wide = mac + [IPv4Subnet("169.254.0.0/16"), IPv4Subnet("224.0.0.0/4")].compactMap(\.self)
        #expect(SSHRoute.candidates(refused, subnets: wide, macAddresses: own).isEmpty)
    }

    @Test func keepsTheAgentsOrderAcrossTheMacsNetworks() {
        let subnets = mac + [IPv4Subnet("10.0.2.0/24")].compactMap(\.self)
        let guest = ["10.0.2.15", "192.168.64.7", "10.0.2.15"].compactMap(address)
        #expect(
            SSHRoute.candidates(guest, subnets: subnets, macAddresses: [])
                == ["10.0.2.15", "192.168.64.7"].compactMap(address))
        #expect(SSHRoute.candidates(guest, subnets: [], macAddresses: []).isEmpty)
    }
}

@Suite struct SSHHostNamesTests {
    @Test func scansHostAndMatchPatternsAndIncludes() {
        let text = """
            # Host commented
            Host dev web
              User me # trailing comment
            Host dev*\r
            Host=api
            Host *
            Host !prod *.corp
            Match host build,!ci originalhost box
            Match !host skipped
            Match all
            Match host=eq
            Match Host=a,b originalhost=c
            Match final host=d
            Match host=x originalhost after
            Match !host=negated user=me
            Include config.d/* "~/my ssh/extra"
            """
        let scan = SSHHostNames.scan(text)
        #expect(
            scan.patterns == [
                "dev", "web", "dev*", "api", "*.corp", "build", "box", "eq", "a", "b", "c", "d", "x", "after",
            ])
        #expect(scan.includes == ["config.d/*", "~/my ssh/extra"])
    }

    // An agent could name a machine as one of the person's hosts; its machines answer to <name>.osmates only.
    @Test func anAgentsMachineHasNoBareName() {
        var machine = MachineConfiguration(
            name: "github", cpuCount: 1, memorySize: 1 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "me"))
        #expect(SSHHostNames.names(for: machine, taken: [], reserved: []).served == ["github", "github.osmates"])
        machine.creator = "identifier \"codex\""
        let names = SSHHostNames.names(for: machine, taken: [], reserved: [])
        #expect(names.withheld == .madeByAgent && names.served == ["github.osmates"])
    }

    @Test func matchesAsSSHDoes() {
        #expect(SSHHostNames.matches("dev1", pattern: "dev*"))
        #expect(SSHHostNames.matches("dev", pattern: "dev*"))
        #expect(SSHHostNames.matches("dev2", pattern: "dev?"))
        #expect(!SSHHostNames.matches("dev22", pattern: "dev?"))
        #expect(SSHHostNames.matches("my-dev-box", pattern: "*dev*"))
        #expect(!SSHHostNames.matches("web", pattern: "dev*"))
        #expect(SSHHostNames.matches("Dev", pattern: "dev"))
    }

    func machine(_ name: String) -> MachineConfiguration {
        MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 16 << 30, network: nil,
            account: GuestAccount(user: "me"))
    }

    @Test func servesTheBareNameOnlyWhenItIsFree() {
        let reserved = SSHHostNames.reserved(macName: "Dats-MacBook-Pro.local")
        #expect(reserved == ["localhost", "dats-macbook-pro"])
        let free = SSHHostNames.names(for: machine("dev"), taken: ["web"], reserved: reserved)
        #expect(free == SSHNames(hostName: "dev") && free.served == ["dev", "dev.osmates"] && free.dialed == "dev")
        let taken = SSHHostNames.names(for: machine("dev"), taken: ["dev*"], reserved: reserved)
        #expect(taken.withheld == .pattern("dev*") && taken.served == ["dev.osmates"])
        #expect(taken.dialed == "dev.osmates")
        #expect(SSHHostNames.names(for: machine("localhost"), taken: [], reserved: reserved).withheld == .reserved)
        #expect(
            SSHHostNames.names(for: machine("dats-macbook-pro"), taken: [], reserved: reserved).served == [
                "dats-macbook-pro.osmates"
            ])
    }

    @Test func roundTripsTheReasonABareNameIsWithheld() throws {
        for names in [
            SSHNames(hostName: "dev"), SSHNames(hostName: "dev", withheld: .pattern("dev*")),
            SSHNames(hostName: "localhost", withheld: .reserved),
        ] {
            #expect(try JSONDecoder().decode(SSHNames.self, from: JSONEncoder().encode(names)) == names)
        }
    }
}

@Suite struct SSHHostKeysTests {
    @Test func readsWhereEachSystemsSSHDKeepsItsKeys() {
        #expect(
            SSHHostKeys.paths(for: .linux) == [
                "/etc/ssh/ssh_host_ed25519_key.pub", "/etc/ssh/ssh_host_ecdsa_key.pub", "/etc/ssh/ssh_host_rsa_key.pub",
            ])
        #expect(SSHHostKeys.paths(for: .macOS) == SSHHostKeys.paths(for: .linux))
        #expect(
            SSHHostKeys.paths(for: .windows) == [
                #"C:\ProgramData\ssh\ssh_host_ed25519_key.pub"#, #"C:\ProgramData\ssh\ssh_host_ecdsa_key.pub"#,
                #"C:\ProgramData\ssh\ssh_host_rsa_key.pub"#,
            ])
    }
}

@Suite struct WindowsOpenSSHTests {
    // Windows 11 24H2 gave the rule the Private profile and OSMates' network the Public category.
    @Test func everyLineLetsTheFirewallRuleCoverOSMatesNetwork() {
        let firewall = "Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Any"
        #expect(
            WindowsOpenSSH.installLine(for: "win")
                == "in an administrator PowerShell in win, run: Add-WindowsCapability -Online -Name "
                + "OpenSSH.Server~~~~0.0.1.0; Set-Service sshd -StartupType Automatic; Start-Service sshd; "
                + "\(firewall)")
        #expect(
            WindowsOpenSSH.startLine(for: "win")
                == "in an administrator PowerShell in win, run: Set-Service sshd -StartupType Automatic; "
                + "Start-Service sshd; \(firewall)")
        #expect(
            WindowsOpenSSH.firewallLine(for: "win")
                == "in an administrator PowerShell in win, run: \(firewall)")
    }
}

@Suite struct SSHConfigurationTests {
    let command = URL(filePath: "/Applications/OSMates.app/Contents/Helpers/osmates")

    func entry(
        _ name: String, withheld: SSHHostNames.Conflict? = nil, home: String = "/Users/me", user: String = "me"
    ) -> SSHHostEntry {
        let id = VirtualMachineID()
        let bundle = MachineBundle(
            library: URL(filePath: "\(home)/Library/Application Support/OSMates/Machines"), id: id)
        return SSHHostEntry(
            names: SSHNames(hostName: name, withheld: withheld), id: id, user: user, identity: bundle.sshIdentity,
            knownHosts: bundle.sshKnownHosts)
    }

    func blocks(_ text: String) -> [String] {
        text.components(separatedBy: "\nHost ").dropFirst().map { "Host " + $0 }
    }

    @Test func rendersABlockForEachMachineSortedByName() throws {
        let web = entry("web")
        let dev = entry("dev")
        let text = SSHConfiguration.text(for: [web, entry("dev-2"), dev], command: command)
        let blocks = blocks(text)
        #expect(
            blocks.map { $0.prefix { $0 != "\n" } } == [
                "Host dev dev.osmates", "Host dev-2 dev-2.osmates", "Host web web.osmates",
            ])
        let first = try #require(blocks.first)
        let identity = dev.identity.path
        let knownHosts = dev.knownHosts.path
        #expect(
            first == """
                Host dev dev.osmates
                  User me
                  Port 22
                  HostKeyAlias \(dev.id.description.lowercased())
                  UserKnownHostsFile "\(knownHosts)"
                  GlobalKnownHostsFile /dev/null
                  StrictHostKeyChecking yes
                  UpdateHostKeys no
                  CheckHostIP no
                  CanonicalizeHostname no
                  IdentityFile "\(identity)"
                  IdentitiesOnly yes
                  PreferredAuthentications publickey
                  AddKeysToAgent no
                  ForwardAgent no
                  ForwardX11 no
                  ForwardX11Trusted no
                  ControlMaster no
                  ControlPath none
                  ProxyCommand '/Applications/OSMates.app/Contents/Helpers/osmates' ssh-proxy -- \(dev.id) %p '%r'
                  ProxyUseFdpass yes

                """)
        #expect(!text.contains("%h") && !text.contains("%n"))
    }

    @Test func rendersATakenNameQualifiedOnly() {
        let text = SSHConfiguration.text(for: [entry("dev", withheld: .pattern("dev"))], command: command)
        #expect(text.contains("\nHost dev.osmates\n"))
    }

    @Test func quotesPathsAndTheCommand() {
        let text = SSHConfiguration.text(
            for: [entry("dev", home: "/Users/d %u \"q\"")], command: URL(filePath: "/A B/O's/osmates"))
        #expect(text.contains(#"IdentityFile "/Users/d %%u \"q\"/Library/Application Support/OSMates/Machines/"#))
        #expect(text.contains(#"ProxyCommand '/A B/O'\''s/osmates' ssh-proxy "#))
        #expect(text.contains("%p '%r'\n"))
    }

    // An imported machine's account is empty until its agent names it, and Windows takes a space or a quote in a name:
    // ssh_config(5) would refuse the whole file, and a quote would reach ProxyCommand's shell (ADR-0117).
    @Test(arguments: ["", "John Smith", "o'neil", "a%u", "x\"y", "back\\slash", "tab\tbed", "dollar$", "hash#"])
    func leavesOutAUserThatIsNotOnePlainToken(_ user: String) {
        let text = SSHConfiguration.text(for: [entry("win", user: user), entry("dev")], command: command)
        let blocks = blocks(text)
        #expect(!blocks[1].contains("User "), "\(user)")
        #expect(blocks[1].hasPrefix("Host win win.osmates\n  Port 22\n"))
        #expect(blocks[0].contains("\n  User me\n"))
    }

    @Test func keepsAWindowsNameThatIsOneToken() {
        let text = SSHConfiguration.text(for: [entry("win", user: "Jane.Doe-2")], command: command)
        #expect(text.contains("\n  User Jane.Doe-2\n"))
    }

    // Past --, ssh-proxy takes a name that starts with - as the account it is.
    @Test func handsAnAccountThatStartsWithADashAsAnArgument() {
        let text = SSHConfiguration.text(for: [entry("win", user: "-h")], command: command)
        #expect(text.contains("\n  User -h\n"))
        #expect(text.contains(" ssh-proxy -- "))
    }

    @Test func rendersAnEmptyLibraryAsItsHeader() {
        #expect(SSHConfiguration.text(for: [], command: command) == SSHConfiguration.header)
    }
}
