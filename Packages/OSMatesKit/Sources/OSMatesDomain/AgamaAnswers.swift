import Foundation

// openSUSE Leap's answer disc: an Agama profile made from the seed, and OSMates' post-installation script
// (ADR-0204).
public struct AgamaAnswers: Hashable, Sendable {
    // The host name, account, keys, network and locale every Linux machine's seed carries.
    public var seed: CloudInitSeed
    // The root disk, the machine's only virtio disk; the ISO and the answer disc are USB drives.
    public var disk: String

    public init(seed: CloudInitSeed, disk: String = "/dev/vda") {
        self.seed = seed
        self.disk = disk
    }

    // Without inst.auto on the kernel's command line, Agama reads autoinst.json from the root of a volume of this
    // label and starts the installation.
    public static let volumeName = "OEMDRV"
    public static let profileName = "autoinst.json"
    // Leap's product in Agama's list on the ISO.
    static let product = "openSUSE_Leap"
    static let watchName = "osmates-profile-watch"
    static let sudoersPath = "/etc/sudoers.d/90-osmates"
    // Agama writes the account's password as given: the person's hash, or `!`, shadow's locked one, as Agama gives root
    // without a password (ADR-0215).
    static let lockedPassword = "!"
    // The kernel's messages reach serial.log from the first boot, and tty0 stays /dev/console (ADR-0073).
    static let kernelConsoles = LinuxConsole.virtio.kernelArguments

    // Layouts from xkeyboard-config with no console keymap of the same name in Agama 17's list, which takes US.
    static let keymapsAgamaLacks: Set<String> = [
        "af(ps)", "am(phonetic)", "am(western)", "ara(azerty)", "bg", "bg(phonetic)", "bt", "bw", "cn(tib)", "cn(ug)",
        "gn", "gr(polytonic)", "in", "in(ben)", "in(ben_inscript)", "in(bolnagri)", "in(guj)", "in(guru)", "in(kan)",
        "in(mal)", "in(marathi)", "in(ori)", "in(tamilnet)", "in(tel)", "kg", "kh", "kz", "la", "lk", "ma(tifinagh)",
        "mn", "mv", "np", "pk", "rs", "ru(bak)", "ru(phonetic)", "ru(sah)", "ru(tt)", "sn", "sy(syc)",
        "sy(syc_phonetic)", "th", "th(pat)", "tj", "ua(winkeys)", "us(chr)", "uz",
    ]

    public var files: [String: String] {
        [
            Self.profileName: profile,
            InstallerAnswers.setUpScriptName: setUpScript,
            CloudInitSeed.installScriptName: CloudInitSeed.installScript(user: seed.user),
        ]
    }

    // Every string goes through JSONEncoder, so no value changes the profile's structure.
    var profile: String {
        var profile: [String: InstallerJSON] = [
            "product": .object(["id": .string(Self.product)]),
            "hostname": .object(["static": .string(seed.hostname)]),
            "user": .object([
                "fullName": .string(seed.user), "userName": .string(seed.user),
                "password": .string(seed.password?.cryptHash ?? Self.lockedPassword), "hashedPassword": .bool(true),
            ]),
            "network": .object(["connections": .list([connection])]),
            "storage": storage,
            "bootloader": .object(["extraKernelParams": .string(Self.kernelConsoles)]),
            "scripts": .object([
                "pre": .list([
                    .object([
                        "name": .string(Self.watchName), "content": .string(Self.profileWatchStart),
                    ])
                ]),
                "post": .list([
                    .object([
                        "name": .string(InstallerAnswers.setUpScriptName), "chroot": .bool(false),
                        "content": .string("#!/bin/sh\n" + Self.setUpCommand + "\n"),
                    ])
                ]),
            ]),
        ]
        if let localization {
            profile["localization"] = localization
        }
        return InstallerJSON.object(profile).rendered
    }

    // One profile for any Ethernet device, so a clone's new MAC address keeps the network: DHCP, and the Mac's DNS
    // servers beside the gateway's.
    var connection: InstallerJSON {
        var connection: [String: InstallerJSON] = [
            "id": .string("osmates"), "method4": .string("auto"), "method6": .string("auto"),
            "autoconnect": .bool(true),
        ]
        if !seed.nameservers.isEmpty {
            connection["nameservers"] = .list(seed.nameservers.map { .string($0.description) })
        }
        return .object(connection)
    }

    // The EFI system partition Agama adds for booting, then the product's root, Btrfs with snapshots, on the rest of
    // the disk; no swap, as a cloud image has none.
    var storage: InstallerJSON {
        .object([
            "drives": .list([
                .object([
                    "search": .string(disk),
                    "partitions": .list([
                        .object([
                            "filesystem": .object(["path": .string("/")]),
                            "size": .object(["min": .string("5 GiB")]),
                        ])
                    ]),
                ])
            ])
        ])
    }

    // Agama takes one keymap, the first layout, in the console's form.
    var localization: InstallerJSON? {
        guard let locale = seed.locale else { return nil }
        var values: [String: InstallerJSON] = ["timezone": .string(locale.timeZone)]
        if let name = locale.locale {
            values["language"] = .string(name)
        }
        values["keyboard"] = .string(Self.keymap(locale.keyboards))
        return .object(values)
    }

    static func keymap(_ layouts: [String]) -> String {
        guard let first = layouts.first, !keymapsAgamaLacks.contains(first) else { return LinuxKeyboards.us }
        let parts = LinuxKeyboards.parts(of: first)
        return parts.variant.isEmpty ? parts.layout : "\(parts.layout)-\(parts.variant)"
    }

    // Agama sits at its login prompt when it refuses the profile, so a unit that outlives the pre-script says why.
    static let profileWatchStart = #"""
        #!/bin/sh
        cat > /run/osmates-profile-watch << 'WATCH'
        \#(profileWatch)WATCH
        systemd-run --unit=\#(watchName) --collect sh /run/osmates-profile-watch > /dev/null 2>&1
        exit 0

        """#

    // Agama's reason is in its web server's journal, and the failure line ends the creation at once.
    static let profileWatch = #"""
        #!/bin/sh
        console=/dev/hvc0
        while systemctl -q is-active agama-autoinstall.service; do
            sleep 2
        done
        skipped=$(journalctl -u agama-autoinstall.service -o cat --no-pager \
            | grep -F 'Skipping the auto-installation' | tail -n 1)
        [ -n "$skipped" ] || exit 0
        why=$(journalctl -u agama-web-server.service -o cat --no-pager \
            | sed -n 's/^Server return error //p' | tail -n 1)
        [ -n "$why" ] || why=$skipped
        why=$(printf '%s' "$why" | tr -cd ' -~' | cut -c 1-150)
        printf '\n\#(LinuxDesktop.consolePrefix)failed Agama did not take the profile: %s\n' "$why" > "$console"

        """#

    // The post-installation script's one line, in the installer's system: the disc Agama read the profile from holds
    // the rest.
    static let setUpCommand = InstallerAnswers.setUpCommand(finding: "findfs LABEL=\(volumeName)")

    // Agama runs it in the live system with the installed one at /mnt, and goes on whatever it exits with, so a
    // failure line is the only report. Agama's account gets the Mac user's ID, the keys, sudo without a password and
    // SSH, which takes a password the account has beside the keys; the installed system enforces SELinux.
    var setUpScript: String {
        let uid = seed.uid.map(String.init) ?? ""
        let keys = seed.authorizedKeys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.map { $0 + "\n" }.joined()
        return #"""
            #!/bin/sh
            set -u
            console=/dev/hvc0
            here=$(dirname "$0")
            target=/mnt
            staged=/var/lib/osmates/install
            agent=\#(CloudInitSeed.agentFileName)
            installer=\#(CloudInitSeed.installScriptName)
            user=\#(ShellWords.quoted(seed.user))
            uid=\#(ShellWords.quoted(uid))
            keys=\#(ShellWords.quoted(keys))
            sudoers=\#(Self.sudoersPath)

            say() {
                printf '\n\#(LinuxDesktop.consolePrefix)%s\n' "$*" > "$console"
            }

            fail() {
                say "failed $1: exit $2"
                exit "$2"
            }

            [ -d "$target/etc" ] || fail target 1
            say "progress 80"
            if [ -n "$uid" ]; then
                chroot "$target" usermod -u "$uid" "$user" > "$console" 2>&1 || fail account $?
            fi
            home=$(chroot "$target" sh -c 'getent passwd "$1" | cut -d: -f6' sh "$user")
            [ -n "$home" ] || fail account 1
            if [ -n "$keys" ]; then
                { mkdir -p "$target$home/.ssh" && printf '%s' "$keys" > "$target$home/.ssh/authorized_keys" \
                    && chmod 0700 "$target$home/.ssh" && chmod 0600 "$target$home/.ssh/authorized_keys" \
                    && chroot "$target" chown -R "$user:" "$home/.ssh"; } || fail keys $?
            fi
            mkdir -p "$target$staged" || fail copy $?
            cp "$here/$agent" "$here/$installer" "$target$staged/" || fail copy $?
            chroot "$target" sh "$staged/$installer" > "$console" 2>&1 || fail agent $?
            rm -rf "$target$staged"
            [ -x "$target\#(CloudInitSeed.agentPath)" ] || fail agent 1
            { printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$user" > "$target$sudoers" && chmod 0440 "$target$sudoers"; } \
                || fail sudo $?
            chroot "$target" systemctl enable sshd.service > "$console" 2>&1 || fail ssh $?
            \#(seed.password == nil ? "" : InstallerAnswers.sshdSetUp)if [ -e "$target/etc/selinux/config" ]; then
                chroot "$target" restorecon -F \#(CloudInitSeed.agentPath) \#(CloudInitSeed.agentUnitPath) \
                    \#(CloudInitSeed.rosettaUnitPath) "$sudoers" > "$console" 2>&1 || fail selinux $?
                if [ -n "${sshd_settings:-}" ]; then
                    chroot "$target" restorecon -F "$sshd_settings" > "$console" 2>&1 || fail selinux $?
                fi
                if [ -n "$keys" ]; then
                    chroot "$target" restorecon -RF "$home/.ssh" > "$console" 2>&1 || fail selinux $?
                fi
            fi
            say "progress 90"

            """#
    }

    // Agama set the system up, so its first boot ends as Anaconda's does.
    public static let finishScript = KickstartAnswers.finishScript
}
