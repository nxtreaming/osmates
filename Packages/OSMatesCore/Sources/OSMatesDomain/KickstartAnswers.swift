import Foundation

// The answer disc of an ISO Anaconda installs from: a kickstart made from the seed, and OSMates' %post (ADR-0173,
// ADR-0204).
public struct KickstartAnswers: Hashable, Sendable {
    // The host name, account, keys, network and locale every Linux machine's seed carries.
    public var seed: CloudInitSeed
    public var product: Product
    // The root disk's name, the machine's only disk; the ISO and the answer disc are USB drives.
    public var disk: String
    // The installed kernel's console, which serial.log keeps.
    public var console: LinuxConsole

    public init(
        seed: CloudInitSeed, product: Product = .fedoraServer,
        disk: String = LinuxRootDisk(engine: .virtualization).name,
        console: LinuxConsole = .virtio
    ) {
        self.seed = seed
        self.product = product
        self.disk = disk
        self.console = console
    }

    // What an ISO's Anaconda installs: Fedora Server from its DVD, Fedora Workstation and CentOS Stream from their
    // mirrors through a network install ISO.
    public enum Product: Hashable, Sendable {
        case fedoraServer
        case fedoraWorkstation
        case centOSStream

        // The comps environment, from the distribution's own groups.
        var environment: String {
            self == .fedoraWorkstation ? "workstation-product-environment" : "server-product-environment"
        }

        // No source command installs from the ISO itself; a network install ISO names the distribution's metalinks,
        // as its own repo files do, since a metalink carries repomd.xml's digests and Anaconda checks no package's key.
        var sources: [String] {
            switch self {
            case .fedoraServer:
                []
            case .fedoraWorkstation:
                [
                    "url --metalink="
                        + KickstartAnswers.word(
                            "https://mirrors.fedoraproject.org/metalink?repo=fedora-44&arch=aarch64"),
                    "repo --name='updates' --metalink="
                        + KickstartAnswers.word(
                            "https://mirrors.fedoraproject.org/metalink?repo=updates-released-f44&arch=aarch64"),
                ]
            case .centOSStream:
                [
                    "url --metalink="
                        + KickstartAnswers.word(
                            "https://mirrors.centos.org/metalink?repo=centos-baseos-10-stream&arch=aarch64"
                                + "&protocol=https,http"),
                    "repo --name='AppStream' --metalink="
                        + KickstartAnswers.word(
                            "https://mirrors.centos.org/metalink?repo=centos-appstream-10-stream&arch=aarch64"
                                + "&protocol=https,http"),
                ]
            }
        }

        // GNOME's first-login set-up would ask the person for what the seed already set.
        var excludedPackages: [String] {
            self == .fedoraWorkstation ? ["gnome-initial-setup"] : []
        }

        var isDesktop: Bool {
            self == .fedoraWorkstation
        }
    }

    // Without inst.ks on the kernel's command line, Anaconda's initramfs reads /ks.cfg from a volume of this label.
    public static let volumeName = "OEMDRV"
    public static let kickstartName = "ks.cfg"
    static let sudoersPath = "/etc/sudoers.d/90-osmates"
    // A seed without a locale gets Anaconda's language and keyboard, and UTC.
    static let defaultLocale = "en_US.UTF-8"
    static let defaultTimeZone = "Etc/UTC"
    // The kernel's messages reach serial.log from the first boot, and tty0 stays /dev/console (ADR-0073).
    var kernelConsoles: String {
        console.kernelArguments
    }

    public var files: [String: String] {
        [
            Self.kickstartName: kickstart,
            InstallerAnswers.setUpScriptName: setUpScript,
            CloudInitSeed.installScriptName: CloudInitSeed.installScript(user: seed.user),
        ]
    }

    // `--non-interactive` fails the installation where Anaconda would wait for a person.
    var kickstart: String {
        (commands + [""] + sections).map { $0 + "\n" }.joined()
    }

    var commands: [String] {
        let locale = seed.locale
        return ["text --non-interactive"] + product.sources + [
            "lang " + Self.word(locale?.locale ?? Self.defaultLocale),
            "keyboard " + Self.keyboard(locale?.keyboards ?? [LinuxKeyboards.us]),
            "timezone " + Self.word(locale?.timeZone ?? Self.defaultTimeZone) + " --utc",
            network,
            "ignoredisk --only-use=" + Self.word(disk),
            "zerombr",
            "clearpart --all --initlabel --drives=" + Self.word(disk),
            // The EFI system partition, then an ext4 root on the rest; no swap partition, as a cloud image has none.
            "reqpart",
            "part / --fstype=ext4 --grow --ondisk=" + Self.word(disk),
            "bootloader --append=" + Self.word(kernelConsoles),
            "rootpw --lock",
            account,
        ] + authorizedKeys.map { "sshkey --username=" + Self.word(seed.user) + " " + Self.word($0) } + [
            "services --enabled=sshd",
            "firstboot --disable",
            "reboot",
        ]
    }

    // Anaconda binds the installed system's profile to the interface's name, which a clone keeps.
    var network: String {
        var options = ["--device=" + Self.word(seed.macAddress.description), "--bootproto=dhcp", "--activate"]
        if !seed.nameservers.isEmpty {
            options.append("--nameserver=" + Self.word(seed.nameservers.map(\.description).joined(separator: ",")))
        }
        return "network " + (options + ["--hostname=" + Self.word(seed.hostname)]).joined(separator: " ")
    }

    // The seed's account, with the person's password as its hash and the admin group, or locked without one
    // (ADR-0215).
    var account: String {
        var options = ["--name=" + Self.word(seed.user)]
        if let uid = seed.uid {
            options.append("--uid=\(uid)")
        }
        options.append("--shell=/bin/bash")
        guard let hash = seed.password?.cryptHash else {
            return "user " + (options + ["--lock"]).joined(separator: " ")
        }
        if let group = seed.adminGroup {
            options.append("--groups=" + Self.word(group))
        }
        return "user " + (options + ["--iscrypted", "--password=" + Self.word(hash)]).joined(separator: " ")
    }

    // One `sshkey` for each line of the keys; pykickstart warns at a user's second, and Anaconda installs each.
    var authorizedKeys: [String] {
        seed.authorizedKeys.flatMap { $0.unicodeScalars.split(whereSeparator: Self.breaksLine) }
            .map { String(String.UnicodeScalarView($0)).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var sections: [String] {
        [
            "%packages", "@^" + product.environment,
        ] + product.excludedPackages.map { "-" + $0 } + [
            "%end",
            "",
            "%post --nochroot --erroronfail", Self.setUpCommand, "%end",
            "",
            "%onerror", InstallerAnswers.errorCommand, "%end",
        ]
    }

    // The %post's one line, in the installer's system: the disc Anaconda read the kickstart from holds the rest.
    static let setUpCommand = InstallerAnswers.setUpCommand(finding: "findfs LABEL=\(volumeName)")

    static func keyboard(_ layouts: [String]) -> String {
        let given = "--xlayouts=" + LinuxKeyboards.kickstart(layouts).map(word).joined(separator: ",")
        return layouts.count > 1 ? given + " --switch=" + word(LinuxKeyboards.switchOption) : given
    }

    // pykickstart splits lines as shlex does, and Python's splitlines ends one at many control characters.
    static func word(_ text: String) -> String {
        let scalars = text.unicodeScalars.map { isControl($0) ? " " : $0 }
        return ShellWords.quoted(String(String.UnicodeScalarView(scalars)))
    }

    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) || scalar.value == 0x2028 || scalar.value == 0x2029
    }

    static func breaksLine(_ scalar: Unicode.Scalar) -> Bool {
        [0x0A, 0x0B, 0x0C, 0x0D, 0x1C, 0x1D, 0x1E, 0x85, 0x2028, 0x2029].contains(scalar.value)
    }

    // The installed system enforces SELinux, which the installer's only permits, so what this writes gets its labels.
    // A desktop's GDM, dconf and targets follow the agent.
    var setUpScript: String {
        #"""
        #!/bin/sh
        set -u
        console=/dev/hvc0
        here=$(dirname "$0")
        target=${ANA_INSTALL_PATH:-/mnt/sysimage}
        staged=/var/lib/osmates/install
        agent=\#(CloudInitSeed.agentFileName)
        installer=\#(CloudInitSeed.installScriptName)
        user=\#(ShellWords.quoted(seed.user))
        sudoers=\#(Self.sudoersPath)

        say() {
            printf '\n\#(LinuxDesktop.consolePrefix)%s\n' "$*" > "$console"
        }

        fail() {
            : > \#(InstallerAnswers.failureMark)
            say "failed $1: exit $2"
            exit "$2"
        }

        [ -d "$target/etc" ] || fail target 1
        say "progress 80"
        mkdir -p "$target$staged" || fail copy $?
        cp "$here/$agent" "$here/$installer" "$target$staged/" || fail copy $?
        chroot "$target" sh "$staged/$installer" > "$console" 2>&1 || fail agent $?
        rm -rf "$target$staged"
        [ -x "$target\#(CloudInitSeed.agentPath)" ] || fail agent 1
        { printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$user" > "$target$sudoers" && chmod 0440 "$target$sudoers"; } \
            || fail sudo $?
        chroot "$target" restorecon -F \#(CloudInitSeed.agentPath) \#(CloudInitSeed.agentUnitPath) \
            \#(CloudInitSeed.rosettaUnitPath) "$sudoers" > "$console" 2>&1 || fail selinux $?
        \#(seed.password == nil ? "" : Self.sshdSetUp)\#(product.isDesktop ? Self.desktopSetUp : "")say "progress 90"

        """#
    }

    static let sshdSetUp =
        InstallerAnswers.sshdSetUp
        + #"chroot "$target" restorecon -F "$sshd_settings" > "$console" 2>&1 || fail selinux $?"# + "\n"

    static let gdmPath = "/etc/gdm/custom.conf"
    static let dconfPath = "/etc/dconf/db/local.d/00-osmates"

    // GDM signs the account in by itself, and GNOME locks only when the person locks it, never when idle, and never
    // sleeps; toolkits turn their accessibility on for the agent's element tree, as on the other desktops (ADR-0136,
    // ADR-0215).
    static let dconfSettings = """
        [org/gnome/desktop/screensaver]
        lock-enabled=false

        [org/gnome/desktop/session]
        idle-delay=uint32 0

        [org/gnome/settings-daemon/plugins/power]
        sleep-inactive-ac-type='nothing'
        sleep-inactive-battery-type='nothing'

        [org/gnome/desktop/interface]
        toolkit-accessibility=true

        """

    static let desktopSetUp = #"""
        gdm=\#(gdmPath)
        dconf=\#(dconfPath)
        printf '[daemon]\nAutomaticLoginEnable=True\nAutomaticLogin=%s\n' "$user" > "$target$gdm" || fail autologin $?
        { mkdir -p "$target${dconf%/*}" && cat > "$target$dconf" << 'EOF'
        \#(dconfSettings)EOF
        } || fail settings $?
        profile=$target/etc/dconf/profile/user
        if [ ! -e "$profile" ]; then
            { mkdir -p "${profile%/*}" && printf 'user-db:user\nsystem-db:local\n' > "$profile"; } || fail settings $?
        fi
        chroot "$target" dconf update > "$console" 2>&1 || fail settings $?
        chroot "$target" systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target \
            suspend-then-hibernate.target > "$console" 2>&1 || fail sleep $?
        chroot "$target" systemctl set-default graphical.target > "$console" 2>&1 || fail target $?
        chroot "$target" restorecon -RF "$gdm" /etc/dconf > "$console" 2>&1 || fail selinux $?

        """#

    // Anaconda set the system up, so a unit that failed at this boot leaves it degraded, which the person can fix.
    public static let finishScript = #"""
        state=$(systemctl is-system-running --wait 2> /dev/null)
        case $state in
        running | degraded) ;;
        *)
            printf '\n\#(LinuxDesktop.consolePrefix)failed boot: %s\n' "${state:-unknown}" > /dev/hvc0
            exit 1
            ;;
        esac
        printf '\n\#(LinuxDesktop.consolePrefix)progress 100\n\n\#(LinuxDesktop.consolePrefix)installed\n' > /dev/hvc0
        systemctl --no-block poweroff

        """#
}
