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
    // The person's part, which cloud-init applies before OSMates' (ADR-0090).
    public var personsUserData: GuestUserData?
    // Installed by a unit OSMates' part writes, after the person's part has run (ADR-0136).
    public var desktop: LinuxDesktop?
    // A template's set-up boot, the creation's only: sealed once cloud-init has set the guest up, then turned off
    // (ADR-0162).
    public var sealsTemplate: Bool
    // Set by cloud-init's locale, timezone and keyboard modules once per instance; nil leaves the image's (ADR-0165).
    public var locale: LinuxLocale?
    // The image generates locales with locale-gen, as Debian and Ubuntu do; Fedora's come in packages.
    public var generatesLocale: Bool
    // The serial console of the machine's engine, where the kernel writes from the second boot (ADR-0187).
    public var console: LinuxConsole
    // The account's password, with which it joins `adminGroup` (ADR-0215).
    public var password: LinuxPassword?
    // The group polkit and sudo take an administrator from, where the image's system is known.
    public var adminGroup: String?
    // A disk image's sshd may take passwords: with a password, the seed sets cloud-init's ssh_pwauth off (ADR-0215).
    public var refusesSSHPasswords: Bool

    public init(
        instanceID: String,
        hostname: String,
        user: String,
        uid: UInt32? = nil,
        authorizedKeys: [String] = [],
        macAddress: MACAddress,
        nameservers: [IPv4Address] = [],
        personsUserData: GuestUserData? = nil,
        desktop: LinuxDesktop? = nil,
        sealsTemplate: Bool = false,
        locale: LinuxLocale? = nil,
        generatesLocale: Bool = true,
        console: LinuxConsole = .virtio,
        password: LinuxPassword? = nil,
        adminGroup: String? = nil,
        refusesSSHPasswords: Bool = false
    ) {
        self.password = password
        self.adminGroup = adminGroup
        self.refusesSSHPasswords = refusesSSHPasswords
        self.locale = locale
        self.generatesLocale = generatesLocale
        self.console = console
        self.desktop = desktop
        self.sealsTemplate = sealsTemplate
        self.instanceID = instanceID
        self.hostname = hostname
        self.user = user
        self.uid = uid
        self.authorizedKeys = authorizedKeys
        self.macAddress = macAddress
        self.nameservers = nameservers
        self.personsUserData = personsUserData
    }

    public var files: [String: String] {
        [
            "meta-data": metaData, "user-data": userData, "network-config": networkConfig,
            Self.installScriptName: Self.installScript(user: user),
        ]
    }

    var metaData: String {
        YAML.render(.map([("instance-id", .string(instanceID)), ("local-hostname", .string(hostname))]))
    }

    // cloud-init merges each cloud-config part into the parts before it by its own merge_how, so OSMates' part comes
    // last and joins lists without replacing what the person set. The locale goes in a part before the person's, whose
    // default dict(replace) then replaces each of its keys the person sets, the keyboard map whole (ADR-0165).
    var userData: String {
        guard let personsUserData else {
            return "#cloud-config\n" + YAML.render(.map(localeConfig + osmatesConfig(merging: false)))
        }
        var boundary = "==osmates-\(instanceID)=="
        var counter = 0
        while personsUserData.contains(boundary) {
            counter += 1
            boundary = "==osmates-\(instanceID)-\(counter)=="
        }
        let locale = localeConfig.isEmpty ? "" : "--\(boundary)\n" + Self.part(.map(localeConfig))
        return """
            MIME-Version: 1.0
            Content-Type: multipart/mixed; boundary="\(boundary)"

            \(locale)--\(boundary)
            \(personsUserData.part())--\(boundary)
            \(Self.part(.map(osmatesConfig(merging: true))))--\(boundary)--

            """
    }

    private static func part(_ config: YAML) -> String {
        let content = Data(("#cloud-config\n" + YAML.render(config)).utf8)
        return """
            Content-Type: text/cloud-config; charset="utf-8"
            MIME-Version: 1.0
            Content-Transfer-Encoding: base64

            \(content.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed]))

            """
    }

    // Values the host checked: glibc's locale, a zone the Mac knows and layouts from OSMates' table.
    private var localeConfig: [(String, YAML)] {
        guard let locale else { return [] }
        return (locale.locale.map { [("locale", YAML.string($0))] } ?? []) + [
            ("timezone", .string(locale.timeZone)),
            ("keyboard", .map(LinuxKeyboards.cloudConfig(locale.keyboards).map { ($0.0, YAML.string($0.1)) })),
        ]
    }

    // OSMates' account on every Linux machine of a seed, an installer's included (ADR-0173). cloud-init sets
    // `hashed_passwd` on an account that exists too, and with `lock_passwd` false leaves the password a clone's disk
    // holds as it is (ADR-0215).
    var account: [(String, YAML)] {
        var account: [(String, YAML)] = [
            ("name", .string(user)),
            ("shell", .string("/bin/bash")),
            ("sudo", .string("ALL=(ALL) NOPASSWD:ALL")),
            ("lock_passwd", .bool(password == nil)),
        ]
        if let hash = password?.cryptHash {
            account.append(("hashed_passwd", .string(hash)))
        }
        if password != nil, let adminGroup {
            account.append(("groups", .list([.string(adminGroup)])))
        }
        // cloud-init's schema takes the ID as an integer; a string is deprecated.
        if let uid {
            account.append(("uid", .integer(Int(uid))))
        }
        if !authorizedKeys.isEmpty {
            account.append(("ssh_authorized_keys", .list(authorizedKeys.map(YAML.string))))
        }
        return account
    }

    private func osmatesConfig(merging: Bool) -> [(String, YAML)] {
        let files: [(path: String, permissions: String, content: String)] =
            [
                (Self.agentInstallScriptPath, "0755", Self.installScript(user: user)),
                (Self.consoleScriptPath, "0755", Self.consoleScript(for: console)),
                (Self.seedRulePath, "0644", Self.seedRule),
            ] + (desktop?.files(user: user) ?? [])
            + (sealsTemplate
                ? [
                    (TemplateSeal.sysctlPath, "0644", TemplateSeal.sysctl),
                    (TemplateSeal.scriptPath, "0755", TemplateSeal.script(user: user)),
                ] : [])
        let merge: [(String, YAML)] =
            merging
            ? [
                (
                    "merge_how",
                    .list([
                        .map([("name", .string("list")), ("settings", .list([.string("append")]))]),
                        .map([
                            ("name", .string("dict")),
                            ("settings", .list([.string("no_replace"), .string("recurse_list")])),
                        ]),
                    ])
                )
            ] : []
        return merge + [
            ("users", .list([.map(account)])),
            (
                "write_files",
                .list(
                    files.map { file -> YAML in
                        .map([
                            ("path", .string(file.path)),
                            ("permissions", .string(file.permissions)),
                            ("content", .string(file.content)),
                        ])
                    } + localeToGenerate)
            ),
        ] + sshPasswords + (sealsTemplate ? Self.sealing : [])
    }

    private var sshPasswords: [(String, YAML)] {
        refusesSSHPasswords && password != nil ? [("ssh_pwauth", .bool(false))] : []
    }

    // Debian's locale-gen ignores the locale Debian 13's cloud-init names and builds the ones /etc/locale.gen lists.
    private var localeToGenerate: [YAML] {
        guard generatesLocale, let locale = locale?.locale else { return [] }
        return [
            .map([
                ("path", .string(Self.localeGenPath)), ("content", .string("\(locale) UTF-8\n")),
                ("append", .bool(true)),
            ])
        ]
    }

    static let localeGenPath = "/etc/locale.gen"

    // runcmd runs in cloud-final after the per-boot scripts, the agent's installer among them, and power_state turns
    // the guest off once cloud-init has ended, whatever the seal said.
    private static let sealing: [(String, YAML)] = [
        ("runcmd", .list([.list([.string(TemplateSeal.scriptPath)])])),
        ("power_state", .map([("mode", .string("poweroff")), ("condition", .bool(true))])),
    ]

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

    // Registers Rosetta at each boot of a systemd guest from the one after the per-boot script enables it, before the
    // guest's services and their containers start, and after systemd-binfmt, which drops every entry it did not
    // register. Without the share it does nothing; an error exit goes to the journal, a timeout fails only the unit,
    // and the boot goes on (ADR-0134).
    static let rosettaUnitPath = "/etc/systemd/system/osmates-rosetta.service"

    static let rosettaUnit = """
        [Unit]
        Description=OSMates Rosetta for x86_64 programs
        DefaultDependencies=no
        After=local-fs.target systemd-binfmt.service
        Before=sysinit.target shutdown.target
        Conflicts=shutdown.target

        [Service]
        Type=oneshot
        RemainAfterExit=yes
        ExecStart=-\(agentPath) rosetta
        TimeoutStartSec=10s

        [Install]
        WantedBy=sysinit.target

        """

    // cloud-init runs per-boot scripts on every boot, including the first. The same script is on the seed as
    // `osmates-install`, which a person runs in a guest without cloud-init (ADR-0090).
    static let agentInstallScriptPath = "/var/lib/cloud/scripts/per-boot/osmates-agent"
    public static let installScriptName = "osmates-install"

    // What a Linux machine whose agent never answered shows, to run as root in the guest.
    public static let manualInstallCommand =
        "d=$(findfs LABEL=cidata || findfs LABEL=CIDATA) && mount -o ro \"$d\" /mnt && sh /mnt/\(installScriptName); umount /mnt"

    public static let neverAnsweredHint =
        "Its guest agent has never answered: the image may lack cloud-init, or systemd and OpenRC. As root in the "
        + "guest: \(manualInstallCommand)"

    // The account comes first: useradd only warns about a missing shell, which sshd then refuses (ADR-0090). Without
    // a user, as on the OSMATES disc of an imported machine, no account is touched (ADR-0147 point 3). The files are
    // beside the script when it runs as osmates-install from a disc, else on the OSMATES disc, else on the seed; the
    // per-boot copy is named after the agent, so it always mounts.
    public static func installScript(user: String?) -> String {
        """
        #!/bin/sh
        set -eu
        agent=\(agentPath)
        here=$(dirname "$0")
        mounted=
        if [ "$(basename "$0")" = \(installScriptName) ] && [ -f "$here/\(agentFileName)" ]; then
            source=$here
        else
            volume=$(blkid -L \(AgentDisc.volumeName) 2> /dev/null || findfs LABEL=\(AgentDisc.volumeName) 2> /dev/null \\
                || blkid -L cidata 2> /dev/null || blkid -L CIDATA 2> /dev/null || findfs LABEL=cidata 2> /dev/null \\
                || findfs LABEL=CIDATA 2> /dev/null || true)
            [ -n "$volume" ] || exit 0
            source=$(mktemp -d)
            mount -o ro "$volume" "$source"
            mounted=1
        fi
        \(user.map(accountBlock) ?? "")status=unchanged
        new="$source/\(agentFileName)"
        if [ -f "$new" ] && { [ ! -f "$agent" ] || [ "$(sha256sum < "$new")" != "$(sha256sum < "$agent")" ]; }; then
            install -m 0755 "$new" "$agent.new"
            mv "$agent.new" "$agent"
            status=changed
        fi
        if [ -n "$mounted" ]; then
            umount "$source"
            rmdir "$source"
        fi
        [ -f "$agent" ] || exit 0
        if [ -d /run/systemd/system ]; then
            # A boot that finds the units as they are reloads nothing: a reload holds systemd's other requests, the
            # agent's among them.
            units=
            write_unit() {
                cat > "$1.new"
                if cmp -s "$1.new" "$1"; then
                    rm -f "$1.new"
                else
                    mv "$1.new" "$1"
                    units=changed
                fi
            }
            write_unit \(agentUnitPath) << 'EOF'
        \(agentUnit)EOF
            write_unit \(rosettaUnitPath) << 'EOF'
        \(rosettaUnit)EOF
            # Changed units get their links afresh, so a changed [Install] section takes.
            if [ -n "$units" ]; then
                systemctl reenable --no-reload osmates-agent.service osmates-rosetta.service
                systemctl daemon-reload
            else
                for unit in osmates-agent.service osmates-rosetta.service; do
                    systemctl is-enabled -q "$unit" || systemctl enable --no-reload "$unit"
                done
            fi
            # cloud-init's timezone module links /etc/localtime behind systemd-timedated, which keeps the zone it read
            # at its start while asked within 30 s, as the agent is (ADR-0165).
            systemctl try-restart systemd-timedated.service 2> /dev/null || true
            if [ "$status" = changed ]; then
                systemctl restart osmates-agent.service
            else
                systemctl start osmates-agent.service
            fi
        elif command -v openrc-run > /dev/null; then
            cat > \(openRCScriptPath) << 'EOF'
        \(openRCScript)EOF
            chmod 0755 \(openRCScriptPath)
            rc-update add osmates-agent default > /dev/null
            if rc-service osmates-agent status > /dev/null 2>&1; then
                [ "$status" = unchanged ] || rc-service osmates-agent restart
            else
                rc-service osmates-agent start
            fi
        else
            echo "osmates: the guest agent needs systemd or OpenRC" > /dev/console
            exit 1
        fi

        """
    }

    // The account's shell, password lock and doas rule, when the seed names its user.
    static func accountBlock(_ user: String) -> String {
        """
        user=\(ShellWords.quoted(user))
        if id "$user" > /dev/null 2>&1; then
            shell=$(getent passwd "$user" | cut -d: -f7)
            if [ ! -x "$shell" ] && command -v usermod > /dev/null; then
                usermod -s /bin/sh "$user"
            fi
            # sshd without PAM refuses a key for an account whose password is locked with "!", as Alpine's does.
            case $(getent shadow "$user" | cut -d: -f2) in
            '!' | '!!' | '!*')
                if command -v usermod > /dev/null; then usermod -p '*' "$user"; fi
                ;;
            esac
            if command -v doas > /dev/null; then
                rule="permit nopass $user"
                if [ -d /etc/doas.d ]; then
                    if [ ! -f /etc/doas.d/osmates.conf ]; then
                        printf '%s\\n' "$rule" > /etc/doas.d/osmates.conf
                        chmod 0400 /etc/doas.d/osmates.conf
                    fi
                elif ! grep -qxF "$rule" /etc/doas.conf 2> /dev/null; then
                    printf '%s\\n' "$rule" >> /etc/doas.conf
                fi
            fi
        fi

        """
    }

    static let openRCScriptPath = "/etc/init.d/osmates-agent"

    // supervise-daemon starts it again after any exit, as many times as it takes (respawn_max 0), as systemd's unit
    // does; vsock is a module on Alpine's kernel.
    static let openRCScript = """
        #!/sbin/openrc-run
        description="OSMates guest agent"
        command=\(agentPath)
        supervisor=supervise-daemon
        respawn_delay=2
        respawn_max=0

        depend() {
            need localmount
        }

        start_pre() {
            modprobe -q vmw_vsock_virtio_transport || true
        }

        """

    // MARK: - The seed's disk

    // NoCloud's label, which cloud-init looks for at every boot.
    public static let volumeName = "cidata"

    // The seed stays attached, so a desktop would show its drive and offer to mount it. UDISKS_IGNORE is udisks' hint to
    // hide a device from the person (udisks(8)); the label is blkid's, from 60-persistent-storage.rules, and the hint
    // holds from the boot after cloud-init writes the rule.
    static let seedRulePath = "/etc/udev/rules.d/61-osmates-seed.rules"
    static let seedRule = """
        SUBSYSTEM=="block", ENV{ID_FS_LABEL}=="\(volumeName)", ENV{UDISKS_IGNORE}="1"

        """

    // MARK: - Kernel console (ADR-0073)

    // cloud-init runs per-instance scripts once, at the first boot: the kernel's messages reach serial.log from the
    // second. Every way takes the image's console= arguments out, as Ubuntu's console=tty1 would take the VT from tty0,
    // which stays /dev/console. GRUB reads the disk without replaying its journal, so the new menu is frozen into
    // place: a snapshot's disk taken minutes later, or a power cut, otherwise leaves GRUB at its prompt (ADR-0079).
    static let consoleScriptPath = "/var/lib/cloud/scripts/per-instance/osmates-console"

    static let consoleScript = consoleScript(for: .virtio)

    static func consoleScript(for console: LinuxConsole) -> String {
        let options = console.sizes.map { "--add-option \($0)" }.joined(separator: " ")
        let sized = console.sizes.map { String($0.prefix { $0 != "=" }) }
        let keys = ["console", "BOOT_IMAGE", "initrd", "systemd.machine_id"] + sized
        let replaced = keys.map { $0.replacingOccurrences(of: ".", with: "\\.") }.joined(separator: "|")
        return """
            #!/bin/sh
            set -eu
            set --
            defaults=/etc/default/grub
            settings=$defaults.d/90-osmates-console.cfg
            if command -v grubby > /dev/null; then
                grubby --update-kernel=ALL --args="\(console.kernelArguments)"
            elif command -v update-grub > /dev/null; then
                menu=/boot/grub/grub.cfg
                set -- update-grub
            elif command -v pbl > /dev/null; then
                # pbl keeps one value for each key, so both consoles go in as one option.
                pbl --del-option console --add-option "\(console.consoles.joined(separator: " "))" \(options) --config
            elif command -v kernel-install > /dev/null && bootctl is-installed > /dev/null 2>&1; then
                for cmdline in /etc/kernel/cmdline /usr/lib/kernel/cmdline /proc/cmdline; do
                    if [ -f "$cmdline" ]; then
                        break
                    fi
                done
                arguments=$(sed -E -e 's/(^| )(\(replaced))=[^ ]*//g' -e 's/^ +//' -e 's/ +$//' "$cmdline")
                arguments="${arguments:+$arguments }\(console.kernelArguments)"
                # A clone is a new instance of a disk whose boot entries have the arguments already.
                if [ "$(cat /etc/kernel/cmdline 2> /dev/null)" = "$arguments" ]; then
                    exit 0
                fi
                mkdir -p /etc/kernel
                printf '%s\\n' "$arguments" > /etc/kernel/cmdline
                kernel-install add-all
            elif mkconfig=$(command -v grub-mkconfig || command -v grub2-mkconfig); then
                tool=${mkconfig##*/}
                menu=/boot/${tool%-mkconfig}/grub.cfg
                if [ ! -f "$menu" ]; then
                    exit 0
                fi
                # Only Debian's grub-mkconfig reads grub.d.
                line="[ ! -f $settings ] || . $settings"
                if ! grep -qxF "$line" "$defaults" 2> /dev/null; then
                    printf '\\n%s\\n' "$line" >> "$defaults"
                fi
                set -- "$mkconfig" -o "$menu"
            else
                exit 0
            fi
            if [ $# -gt 0 ]; then
                mkdir -p "$defaults.d"
                cat > "$settings.new" << 'EOF'
            \(consoleGrubSettings(for: console))EOF
                # A clone is a new instance of a disk whose menu has the settings already.
                if cmp -s "$settings.new" "$settings" && [ "$menu" -nt "$settings" ] && [ "$menu" -nt "$defaults" ]; then
                    rm -f "$settings.new"
                    exit 0
                fi
                mv "$settings.new" "$settings"
                "$@"
            fi
            boot=$(findmnt -n -o TARGET -T /boot)
            if fsfreeze --freeze "$boot"; then
                fsfreeze --unfreeze "$boot"
            fi

            """
    }

    static let consoleGrubSettings = consoleGrubSettings(for: .virtio)

    // grub-mkconfig sources this with sh after the image's settings.
    static func consoleGrubSettings(for console: LinuxConsole) -> String {
        """
        GRUB_CMDLINE_LINUX="$(printf %s "${GRUB_CMDLINE_LINUX-}" | sed -E 's/(^| )console=[^ ]*//g')"
        GRUB_CMDLINE_LINUX_DEFAULT="$(printf %s "${GRUB_CMDLINE_LINUX_DEFAULT-}" | sed -E 's/(^| )console=[^ ]*//g')"
        GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT \(console.kernelArguments)"

        """
    }

    var networkConfig: String {
        YAML.render(network(matching: [("macaddress", .string(macAddress.description))]))
    }

    // Netplan's version 2, which cloud-init and Ubuntu's installer both take (ADR-0173).
    func network(matching match: [(String, YAML)]) -> YAML {
        var device: [(String, YAML)] = [
            ("match", .map(match)),
            ("dhcp4", .bool(true)),
            // A clone keeps the systemd machine ID that networkd derives its client ID from by default.
            ("dhcp-identifier", .string("mac")),
        ]
        if !nameservers.isEmpty {
            device.append(("nameservers", .map([("addresses", .list(nameservers.map { .string($0.description) }))])))
        }
        return .map([("version", .integer(2)), ("ethernets", .map([("primary", .map(device))]))])
    }
}

// The console a Linux guest's kernel writes to, which the machine's serial.log keeps (ADR-0073, ADR-0187).
public enum LinuxConsole: String, Codable, Hashable, Sendable, CaseIterable {
    case virtio = "hvc0"
    case pl011 = "ttyAMA0"

    public init(engine: VirtualMachineEngineKind) {
        self = engine == .hypervisor ? .pl011 : .virtio
    }

    // With a size given, systemd does not ask a console for one, which nothing would answer (ADR-0073). On the engine
    // the kernel writes the PL011, and hvc0 has a getty of its own (ADR-0223).
    public var kernelArguments: String {
        (consoles + sizes).joined(separator: " ")
    }

    // The last console= is /dev/console, so tty0 keeps the boot messages and emergency shells.
    var consoles: [String] {
        ["console=\(rawValue)", "console=tty0"]
    }

    var sizes: [String] {
        (self == .pl011 ? [self, .virtio] : [self])
            .flatMap { ["systemd.tty.rows.\($0.rawValue)=24", "systemd.tty.columns.\($0.rawValue)=80"] }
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
