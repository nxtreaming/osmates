import Foundation

// The template a throwaway run, an agent sandbox and `osmates code` clone when no machine is named: the newest
// library template that the creation of the catalog's `agent-linux` made, never a clone of it, which may hold what a
// person or a coding agent put there (ADR-0162).
public enum AgentTemplate {
    public static let image = MachineTemplate.agentLinuxID
    // How a request that names no machine names its source.
    public static let spoken = "the template for agents"

    public static func newest<Machine: ConfiguredMachine>(in machines: [Machine]) -> Machine? {
        machines.filter { $0.templateSince != nil && $0.origin == nil && $0.source?.image == image }
            .max { ($0.templateSince ?? .distantPast, $0.name) < ($1.templateSince ?? .distantPast, $1.name) }
    }

    public static func isMaking(_ creation: MachineCreation) -> Bool {
        creation.request.image == image
    }

    // `agent-linux` as name and host name, or numbered past the names machines and creations hold (ADR-0235).
    public static func name(avoiding taken: MachineNameIndex) -> String {
        HostName.numbered(image) { taken.isTaken($0) }
    }
}

// The set-up boot's last step, which cloud-init runs once the guest agent is installed: each machine made from the
// template takes a systemd machine ID and a random seed of its own (systemd's machine-id(5) and its image guidance),
// and cloud-init gives each its SSH host keys as a new instance. Then cloud-init's power_state turns it off
// (ADR-0162).
public enum TemplateSeal {
    public static let consolePrefix = "OSMATES-TEMPLATE "
    static let scriptPath = "/usr/local/lib/osmates/template-seal"

    // A clone's Ethernet link skips duplicate address detection (RFC 4862 section 5.4, accept_dad in the kernel's
    // ip-sysctl): each clone has a MAC address of its own, so its link-local address is too, and networkd holds the
    // link unconfigured until that address leaves DAD, a second or two after the DHCP answer. cloud-init's network
    // stage, sysinit.target and the agent wait for that.
    static let sysctlPath = "/etc/sysctl.d/60-osmates-template.conf"
    static let sysctl = "net.ipv6.conf.en*.accept_dad = 0\n"

    // The serial getty's prompt and systemd's terminal resets end without a newline, so each line starts on its own.
    static func script(user: String) -> String {
        """
        #!/bin/sh
        set -u
        console=/dev/hvc0

        say() {
            printf '\\n\(consolePrefix)%s\\n' "$*" > "$console"
        }

        fail() {
            say "failed $1: exit $2"
            exit "$2"
        }

        systemctl is-enabled osmates-agent.service > /dev/null 2>&1 || fail agent $?
        [ -x \(CloudInitSeed.agentPath) ] || fail agent 1
        id -u \(ShellWords.quoted(user)) > /dev/null 2>&1 || fail account $?
        # systemd commits the ID it made at the first boot early in that boot; one still mounted over the file was not.
        if mountpoint -q /etc/machine-id; then
            umount /etc/machine-id || fail machine-id $?
        fi
        truncate -s 0 /etc/machine-id || fail machine-id $?
        if [ -e /var/lib/dbus/machine-id ] && [ ! -L /var/lib/dbus/machine-id ]; then
            rm -f /var/lib/dbus/machine-id || fail machine-id $?
        fi
        rm -f /var/lib/systemd/random-seed /var/lib/systemd/credential.secret || fail random-seed $?
        fstrim / > "$console" 2>&1
        rm -f "$0"
        say sealed

        """
    }
}

// What the set-up boot wrote on the guest's console, where anything in the guest may write: only whole lines that
// begin `OSMATES-TEMPLATE `, and the last of each kind (ADR-0162).
public struct TemplateSealReport: ConsoleReport, Hashable, Sendable {
    public var sealed: Bool
    // The guest's words, printable ASCII and at most `DesktopSetUpReport.failureLimit` characters.
    public var failure: String?

    public init() {
        self.init(sealed: false)
    }

    public init(sealed: Bool = false, failure: String? = nil) {
        self.sealed = sealed
        self.failure = failure
    }

    public mutating func read(line: Substring) {
        guard line.hasPrefix(TemplateSeal.consolePrefix) else { return }
        let rest = line.dropFirst(TemplateSeal.consolePrefix.count)
        if rest == "sealed" {
            sealed = true
        } else if rest == "failed" {
            failure = ""
        } else if rest.hasPrefix("failed "),
            rest.dropFirst("failed ".count).unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) })
        {
            failure = String(rest.dropFirst("failed ".count).prefix(DesktopSetUpReport.failureLimit))
        }
    }
}
