import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

// Ubuntu Server and Fedora Server from their official arm64 ISOs, by their own installers, with no question to the
// person: the worker answers Ubuntu's one confirmation on the console, Anaconda reads its kickstart from the answer
// disc, the installed system's agent ends its first boot, and the machine keeps the locale, zone and keyboard of its
// creation through a clean restart (ADR-0173).
extension IntegrationTests {
    @Suite(.serialized) struct LinuxInstaller {
        let environment = IntegrationEnvironment.current

        static let account = "osmates"
        // The agent answers while the boot still starts units, such as a display manager.
        static let systemState = "timeout 300 systemctl is-system-running --wait || true"

        func guest(_ name: String, _ script: String, in environment: IntegrationEnvironment) throws -> String {
            try environment.guestOutput(name, "sh", "-c", script)
        }

        @Test(.timeLimit(.minutes(90))) func ubuntuServer() async throws {
            let environment = try #require(environment)
            let name = "it-iso-\(UUID().uuidString.prefix(6).lowercased())"
            defer { environment.remove(name) }
            let created = try await IntegrationTests.LinuxDesktop().create(
                [
                    "--image", MachineTemplate.ubuntuServerISOID, "--user", Self.account, "--memory", "2G", "--disk",
                    "8G", "--language", "de", "--region", "DE", "--time-zone", "Europe/Berlin", "--keyboard", "de",
                ], name: name, password: IntegrationTests.LinuxDesktop.password, timeout: .seconds(3600),
                in: environment)
            print(
                "Linux installer Ubuntu Server creation: \(created.seconds) s, "
                    + "steps \(created.steps.map(\.description))")
            let machine = created.machine
            #expect(machine.source?.image == MachineTemplate.ubuntuServerISOID)
            #expect(machine.source?.linuxLocale?.locale == "de_DE.UTF-8")
            #expect(machine.display == nil, "headless")
            #expect(created.windows == 0, "the install worker opens no window")
            #expect(created.steps.contains(.installingLinux(installer: .ubuntuServer)), "\(created.steps)")
            #expect(created.steps.contains(.finishing), "\(created.steps)")
            #expect(try environment.info(of: name).status.state == .stopped)

            let console = try environment.run(
                environment.cli, "vm", "logs", name, "--source", "console", "--bytes",
                "\(VirtualMachineSupervisor.maximumLog)")
            #expect(
                console.components(separatedBy: AutoinstallAnswers.confirmation.prompt).count == 2,
                "the installer asked once, and the worker answered it")
            let prefix = OSMatesDomain.LinuxDesktop.consolePrefix
            #expect(console.contains("\(prefix)progress 90"), "the late command ran")
            #expect(console.contains("\(prefix)installed"), "the agent ended the first boot")
            #expect(!console.contains("\(prefix)failed") && !console.contains("An error occurred"))

            let started = ContinuousClock.now
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(300))
            print(
                "Linux installer Ubuntu Server start to agent: \((ContinuousClock.now - started).components.seconds) s")
            try checkTheInstalledSystem(name, in: environment)

            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.info(of: name).status.state == .stopped
                })
            let again = ContinuousClock.now
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(300))
            print(
                "Linux installer Ubuntu Server restart to agent: \((ContinuousClock.now - again).components.seconds) s")
            #expect(try guest(name, Self.systemState, in: environment) == "running")
            #expect(try guest(name, "systemctl --failed --no-legend --plain", in: environment) == "")
            #expect(try guest(name, "grep -o 'console=hvc0' /proc/cmdline", in: environment) == "console=hvc0")
        }

        // The account, the locale, the zone and the keyboard of the creation; OpenSSH on, no swap, cloud-init off.
        func checkTheInstalledSystem(_ name: String, in environment: IntegrationEnvironment) throws {
            try checkThePassword(name, group: "sudo", in: environment)
            // Ubuntu starts ssh.service from ssh.socket at the first connection.
            let listening = "systemctl is-active --quiet ssh.socket || systemctl is-active --quiet ssh && echo on"
            #expect(try guest(name, listening, in: environment) == "on")
            #expect(try guest(name, "test -e /etc/cloud/cloud-init.disabled && echo off", in: environment) == "off")
            #expect(try guest(name, "swapon --noheadings", in: environment) == "")
            try checkTheAccountAndLocale(name, in: environment)
        }

        @Test(.timeLimit(.minutes(90))) func fedoraServer() async throws {
            let environment = try #require(environment)
            let name = "it-iso-\(UUID().uuidString.prefix(6).lowercased())"
            defer { environment.remove(name) }
            let created = try await IntegrationTests.LinuxDesktop().create(
                [
                    "--image", MachineTemplate.fedoraServerISOID, "--user", Self.account, "--memory", "2G", "--disk",
                    "8G", "--language", "de", "--region", "DE", "--time-zone", "Europe/Berlin", "--keyboard", "de",
                ], name: name, timeout: .seconds(3600), in: environment)
            print(
                "Linux installer Fedora Server creation: \(created.seconds) s, "
                    + "steps \(created.steps.map(\.description))")
            let machine = created.machine
            #expect(machine.source?.image == MachineTemplate.fedoraServerISOID)
            #expect(machine.source?.linuxLocale?.locale == "de_DE.UTF-8")
            #expect(machine.display == nil, "headless")
            #expect(created.windows == 0, "the install worker opens no window")
            #expect(created.steps.contains(.installingLinux(installer: .fedoraServer)), "\(created.steps)")
            #expect(created.steps.contains(.finishing), "\(created.steps)")
            #expect(try environment.info(of: name).status.state == .stopped)

            let console = try environment.run(
                environment.cli, "vm", "logs", name, "--source", "console", "--bytes",
                "\(VirtualMachineSupervisor.maximumLog)")
            let prefix = OSMatesDomain.LinuxDesktop.consolePrefix
            #expect(console.contains("\(prefix)progress 80"), "Anaconda read the kickstart and ran its %post")
            #expect(console.contains("\(prefix)progress 90"), "the agent went into the installed system")
            #expect(console.contains("\(prefix)installed"), "the agent ended the first boot")
            #expect(!console.contains("\(prefix)failed"))

            let started = ContinuousClock.now
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(300))
            print(
                "Linux installer Fedora Server start to agent: \((ContinuousClock.now - started).components.seconds) s")
            try checkTheInstalledFedora(name, in: environment)

            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.info(of: name).status.state == .stopped
                })
            let again = ContinuousClock.now
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(300))
            print(
                "Linux installer Fedora Server restart to agent: \((ContinuousClock.now - again).components.seconds) s")
            #expect(try guest(name, Self.systemState, in: environment) == "running")
            #expect(try guest(name, "systemctl --failed --no-legend --plain", in: environment) == "")
            #expect(try guest(name, "grep -o 'console=hvc0' /proc/cmdline", in: environment) == "console=hvc0")
            #expect(try guest(name, "getenforce", in: environment) == "Enforcing")
        }

        // Anaconda's system: no password for root, and for the account only one the creation gave, OpenSSH on, no
        // swap on the disk (Fedora's zram stays), SELinux's labels on what the %post wrote, and no cloud-init.
        func checkTheInstalledFedora(_ name: String, password: Bool = false, in environment: IntegrationEnvironment)
            throws
        {
            let locked = "case $(getent shadow \"$0\" | cut -d: -f2) in '!'* | '*'*) echo locked ;; esac"
            if password {
                try checkThePassword(name, group: "wheel", in: environment)
                #expect(try guest(name, "ls -Z \(LinuxPassword.sshdSettingsPath)", in: environment).contains(":etc_t:"))
            } else {
                #expect(try environment.guestOutput(name, "sh", "-c", locked, Self.account) == "locked")
            }
            #expect(try environment.guestOutput(name, "sh", "-c", locked, "root") == "locked")
            #expect(try guest(name, "systemctl is-active sshd", in: environment) == "active")
            #expect(try guest(name, "rpm -q cloud-init > /dev/null || echo none", in: environment) == "none")
            let diskSwap = "swapon --noheadings --show=NAME | grep -v '^/dev/zram' || true"
            #expect(try guest(name, diskSwap, in: environment) == "")
            #expect(try guest(name, "ls -Z /usr/local/bin/osmates-agent", in: environment).contains(":bin_t:"))
            #expect(try guest(name, "stat -c %a /etc/sudoers.d/90-osmates", in: environment) == "440")
            #expect(try guest(name, "systemctl is-enabled osmates-agent", in: environment) == "enabled")
            try checkTheAccountAndLocale(name, in: environment)
        }

        // The creation's password, as its SHA-512-crypt hash, makes the account an administrator, and SSH takes it
        // (ADR-0215).
        func checkThePassword(_ name: String, group: String, in environment: IntegrationEnvironment) throws {
            let hash = "getent shadow \(Self.account) | cut -d: -f2 | cut -d'$' -f1-3"
            #expect(try guest(name, hash, in: environment) == "$6$rounds=\(LinuxPassword.rounds)")
            #expect(try guest(name, "passwd -S \(Self.account) | cut -d' ' -f2", in: environment) == "P")
            #expect(
                try guest(name, "id -nG \(Self.account)", in: environment).split(separator: " ").contains("\(group)"))
            let ssh = "sshd -T 2> /dev/null | grep '^passwordauthentication '"
            #expect(
                try guest(name, ssh, in: environment) == "passwordauthentication yes")
        }

        // What both installers take from the creation: the host name, the Mac's ID and sudo, an ext4 root, the
        // locale, zone and keyboard, and the SSH key.
        func checkTheAccountAndLocale(_ name: String, in environment: IntegrationEnvironment) throws {
            #expect(try guest(name, "hostname", in: environment) == name)
            #expect(try guest(name, "id -u \(Self.account)", in: environment) == String(getuid()), "the Mac's ID")
            #expect(
                try guest(name, "runuser -u \(Self.account) -- sudo -n true && echo sudo", in: environment) == "sudo")
            #expect(try guest(name, "findmnt -n -o FSTYPE /", in: environment) == "ext4")
            let localectl = try environment.guestOutput(name, "localectl", "status")
            #expect(localectl.contains("LANG=de_DE.UTF-8"), "\(localectl)")
            #expect(localectl.contains(/X11 Layout: de\b/), "\(localectl)")
            let zone = try environment.guestOutput(name, "timedatectl", "show", "--property", "Timezone", "--value")
            #expect(zone == "Europe/Berlin")
            let info = try environment.info(of: name)
            #expect(info.agent?.locale?.locale == "de_DE.UTF-8" && info.agent?.locale?.layout == "de")
            try checkTheSSHConnection(to: name, in: environment)
        }

        // `osmates ssh` runs the system's ssh, whose own reasons go to standard error.
        func checkTheSSHConnection(to name: String, in environment: IntegrationEnvironment) throws {
            let reached = try IntegrationEnvironment.finished(
                environment.cli, ["ssh", name, "--", "-o", "BatchMode=yes", "-n", "echo", "reached"])
            #expect(
                reached.worked && reached.output.trimmingCharacters(in: .whitespacesAndNewlines) == "reached",
                "osmates ssh: exit \(reached.status), output \(reached.output), errors \(reached.errors)")
        }
    }
}
