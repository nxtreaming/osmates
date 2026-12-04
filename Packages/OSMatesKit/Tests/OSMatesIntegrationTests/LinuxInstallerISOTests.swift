import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

// Fedora Workstation and CentOS Stream from their network install ISOs through a kickstart, and openSUSE Leap from
// its offline ISO through an Agama profile, with no question to the person; the installed system's agent ends its
// first boot, and the machine keeps the creation's account, locale and zone through a clean restart (ADR-0204).
extension IntegrationTests.LinuxInstaller {
    static func newName() -> String {
        "it-iso-\(UUID().uuidString.prefix(6).lowercased())"
    }

    func create(
        _ name: String, image: String, _ extra: [String], display: DisplaySpec?, label: String,
        in environment: IntegrationEnvironment
    ) async throws {
        let template = try #require(MachineTemplate.named(image))
        let created = try await IntegrationTests.LinuxDesktop().create(
            [
                "--image", image, "--user", Self.account, "--language", "de", "--region", "DE", "--time-zone",
                "Europe/Berlin", "--keyboard", "de",
            ] + extra, name: name,
            password: template.needsPassword ? IntegrationTests.LinuxDesktop.password : nil, timeout: .seconds(5400),
            in: environment)
        print("Linux installer \(label) creation: \(created.seconds) s, steps \(created.steps.map(\.description))")
        let installer = try #require(MachineTemplate.named(image)?.installer)
        #expect(created.machine.source?.image == image)
        #expect(created.machine.display == display)
        #expect(created.windows == 0, "the install worker opens no window")
        #expect(created.steps.contains(.installingLinux(installer: installer)), "\(created.steps)")
        #expect(created.steps.contains(.finishing), "\(created.steps)")
        #expect(try environment.info(of: name).status.state == .stopped)
        let console = try environment.run(
            environment.cli, "vm", "logs", name, "--source", "console", "--bytes",
            "\(VirtualMachineSupervisor.maximumLog)")
        let prefix = OSMatesDomain.LinuxDesktop.consolePrefix
        #expect(console.contains("\(prefix)progress 80"), "the installer read its answers and ran OSMates' set-up")
        #expect(console.contains("\(prefix)progress 90"), "the agent went into the installed system")
        #expect(console.contains("\(prefix)installed"), "the agent ended the first boot")
        #expect(!console.contains("\(prefix)failed"))
        let started = ContinuousClock.now
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(300))
        print("Linux installer \(label) start to agent: \((ContinuousClock.now - started).components.seconds) s")
    }

    func restart(_ name: String, label: String, in environment: IntegrationEnvironment) async throws {
        try environment.run(environment.cli, "vm", "stop", name)
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                try environment.info(of: name).status.state == .stopped
            })
        let again = ContinuousClock.now
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(300))
        print("Linux installer \(label) restart to agent: \((ContinuousClock.now - again).components.seconds) s")
        #expect(try guest(name, Self.systemState, in: environment) == "running")
        #expect(try guest(name, "systemctl --failed --no-legend --plain", in: environment) == "")
        #expect(try guest(name, "grep -o 'console=hvc0' /proc/cmdline", in: environment) == "console=hvc0")
        #expect(try guest(name, "getenforce", in: environment) == "Enforcing")
    }

    // GNOME signs the account in at its screen, with no lock, idle or sleep, and GNOME's first-login set-up gone. The
    // machine has 3D from its creation (ADR-0204 point 2).
    @Test(.timeLimit(.minutes(120))) func fedoraWorkstation() async throws {
        let environment = try #require(environment)
        let name = Self.newName()
        defer { environment.remove(name) }
        try await create(
            name, image: MachineTemplate.fedoraWorkstationISOID, ["--memory", "4G", "--disk", "20G"],
            display: DisplaySpec(width: 1280, height: 800), label: "Fedora Workstation", in: environment)
        #expect(try environment.stored(name).acceleratedGraphics == true)
        let features = try guest(name, "dmesg | grep -F '[drm] features'", in: environment)
        #expect(features.contains("+virgl"), "\(features)")
        try checkTheInstalledFedora(name, password: true, in: environment)
        #expect(try guest(name, "systemctl get-default", in: environment) == "graphical.target")
        #expect(try guest(name, "rpm -q gnome-initial-setup > /dev/null || echo none", in: environment) == "none")
        let settings =
            "dconf read /org/gnome/desktop/screensaver/lock-enabled; dconf read /org/gnome/desktop/session/idle-delay"
        #expect(try guest(name, settings, in: environment) == "false\nuint32 0")
        #expect(try guest(name, "systemctl is-enabled sleep.target || true", in: environment) == "masked")
        let session = "loginctl list-sessions --no-legend | awk -v u=\(Self.account) '$3 == u { print $1; exit }'"
        #expect(
            try await environment.eventually(timeout: .seconds(120)) {
                try !guest(name, session, in: environment).isEmpty
            }, "GDM signed the account in")
        try await restart(name, label: "Fedora Workstation", in: environment)
    }

    @Test(.timeLimit(.minutes(120))) func centOSStream() async throws {
        let environment = try #require(environment)
        let name = Self.newName()
        defer { environment.remove(name) }
        try await create(
            name, image: MachineTemplate.centOSStreamISOID, ["--memory", "2G", "--disk", "10G"], display: nil,
            label: "CentOS Stream", in: environment)
        #expect(try guest(name, ". /etc/os-release && echo $ID $VERSION_ID", in: environment) == "centos 10")
        try checkTheInstalledFedora(name, in: environment)
        try await restart(name, label: "CentOS Stream", in: environment)
    }

    // Agama's system: Btrfs with snapshots on the whole disk and no swap, the account with the Mac's ID, the keys and
    // sudo, SELinux's labels, sshd and the agent on, and the creation's language, zone and console keymap.
    @Test(.timeLimit(.minutes(90))) func openSUSELeap() async throws {
        let environment = try #require(environment)
        let name = Self.newName()
        defer { environment.remove(name) }
        try await create(
            name, image: MachineTemplate.openSUSELeapISOID, ["--memory", "2G", "--disk", "16G"], display: nil,
            label: "openSUSE Leap", in: environment)
        #expect(try guest(name, ". /etc/os-release && echo $ID $VERSION_ID", in: environment) == "opensuse-leap 16.0")
        let locked = "case $(getent shadow \"$0\" | cut -d: -f2) in '!'* | '*'*) echo locked ;; esac"
        #expect(try environment.guestOutput(name, "sh", "-c", locked, Self.account) == "locked")
        #expect(try environment.guestOutput(name, "sh", "-c", locked, "root") == "locked")
        #expect(try guest(name, "systemctl is-active sshd", in: environment) == "active")
        #expect(try guest(name, "systemctl is-enabled osmates-agent", in: environment) == "enabled")
        #expect(try guest(name, "swapon --noheadings", in: environment) == "")
        #expect(try guest(name, "findmnt -n -o FSTYPE /", in: environment) == "btrfs")
        #expect(try guest(name, "snapper list --columns number | tail -n +3 | wc -l", in: environment) != "0")
        #expect(try guest(name, "ls -Z /usr/local/bin/osmates-agent", in: environment).contains(":bin_t:"))
        #expect(try guest(name, "stat -c %a /etc/sudoers.d/90-osmates", in: environment) == "440")
        #expect(try guest(name, "hostname", in: environment) == name)
        #expect(try guest(name, "id -u \(Self.account)", in: environment) == String(getuid()), "the Mac's ID")
        #expect(
            try guest(name, "runuser -u \(Self.account) -- sudo -n true && echo sudo", in: environment) == "sudo")
        let localectl = try environment.guestOutput(name, "localectl", "status")
        #expect(localectl.contains("LANG=de_DE.UTF-8") && localectl.contains(/VC Keymap: de\b/), "\(localectl)")
        let zone = try environment.guestOutput(name, "timedatectl", "show", "--property", "Timezone", "--value")
        #expect(zone == "Europe/Berlin")
        try checkTheSSHConnection(to: name, in: environment)
        try await restart(name, label: "openSUSE Leap", in: environment)
    }
}
