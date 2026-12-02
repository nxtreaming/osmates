import Foundation

// Ubuntu Server's answer disc: autoinstall in NoCloud user-data from the seed, and OSMates' late command (ADR-0173).
public struct AutoinstallAnswers: Hashable, Sendable {
    // The host name, account, keys, network and locale every Linux machine's seed carries.
    public var seed: CloudInitSeed
    // The root disk, the machine's first virtio disk.
    public var disk: String

    public init(seed: CloudInitSeed, disk: String = "/dev/vda") {
        self.seed = seed
        self.disk = disk
    }

    // The installed system keeps this netplan with cloud-init off, so a clone's new MAC address must match it too.
    static let interfaceDriver = "virtio_net"

    public static let userDataName = "user-data"
    public static let metaDataName = "meta-data"

    // The installer asks this before it writes a disk, unless the kernel's command line has `autoinstall`.
    public static let confirmation = ConsoleAnswer(prompt: "Continue with autoinstall? (yes|no)", reply: "yes")

    public var files: [String: String] {
        [
            Self.userDataName: userData,
            Self.metaDataName: metaData,
            InstallerAnswers.setUpScriptName: Self.setUpScript,
            CloudInitSeed.installScriptName: CloudInitSeed.installScript(user: seed.user),
        ]
    }

    var metaData: String {
        YAML.render(.map([("instance-id", .string(seed.instanceID))]))
    }

    // `autoinstall` alone, so the live system's cloud-init sets nothing.
    var userData: String {
        "#cloud-config\n" + YAML.render(.map([("autoinstall", .map(autoinstall))]))
    }

    var autoinstall: [(String, YAML)] {
        var config: [(String, YAML)] = [("version", .integer(1))]
        if let locale = seed.locale {
            if let name = locale.locale {
                config.append(("locale", .string(name)))
            }
            config.append(
                ("keyboard", .map(LinuxKeyboards.autoinstall(locale.keyboards).map { ($0.0, YAML.string($0.1)) })))
            config.append(("timezone", .string(locale.timeZone)))
        }
        return config + [
            ("network", seed.network(matching: [("driver", .string(Self.interfaceDriver))])),
            (
                "storage",
                .map([
                    ("layout", .map([("name", .string("direct")), ("match", .map([("path", .string(disk))]))])),
                    // A cloud image has no swap either: the machine's memory is the Mac's to give.
                    ("swap", .map([("size", .integer(0))])),
                ])
            ),
            ("ssh", .map([("install-server", .bool(true)), ("allow-pw", .bool(seed.password != nil))])),
            ("user-data", .map(installedSystem)),
            ("late-commands", .list([.string(InstallerAnswers.setUpCommand)])),
            ("error-commands", .list([.string(InstallerAnswers.errorCommand)])),
        ]
    }

    // Subiquity merges this into its own user-data, so it needs no identity section.
    var installedSystem: [(String, YAML)] {
        [
            ("hostname", .string(seed.hostname)),
            ("users", .list([.map(seed.account)])),
            (
                "write_files",
                .list([
                    .map([
                        ("path", .string(CloudInitSeed.consoleScriptPath)),
                        ("permissions", .string("0755")),
                        ("content", .string(CloudInitSeed.consoleScript)),
                    ])
                ])
            ),
        ]
    }

    // In the target, through curtin, systemctl enables the agent's units without starting them.
    static let setUpScript = #"""
        #!/bin/sh
        set -u
        console=/dev/hvc0
        here=$(dirname "$0")
        target=${TARGET_MOUNT_POINT:-/target}
        staged=/var/lib/osmates/install
        agent=\#(CloudInitSeed.agentFileName)
        installer=\#(CloudInitSeed.installScriptName)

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
        curtin in-target -t "$target" -- sh "$staged/$installer" > "$console" 2>&1 || fail agent $?
        rm -rf "$target$staged"
        [ -x "$target\#(CloudInitSeed.agentPath)" ] || fail agent 1
        say "progress 90"

        """#

    // cloud-init's status exits 2 for a recoverable error, which leaves the machine set up.
    public static let finishScript = #"""
        cloud-init status --wait > /dev/null 2>&1
        code=$?
        if [ "$code" != 0 ] && [ "$code" != 2 ]; then
            printf '\n\#(LinuxDesktop.consolePrefix)failed cloud-init: exit %s\n' "$code" > /dev/hvc0
            exit "$code"
        fi
        printf '\n\#(LinuxDesktop.consolePrefix)progress 100\n\n\#(LinuxDesktop.consolePrefix)installed\n' > /dev/hvc0
        systemctl --no-block poweroff

        """#
}
