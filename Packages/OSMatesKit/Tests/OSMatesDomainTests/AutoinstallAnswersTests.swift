import Foundation
import Testing

@testable import OSMatesDomain

// The answer disc Ubuntu Server's ISO installs from with no question asked but the installer's one confirmation, made
// from the machine's seed (ADR-0173).
@Suite struct AutoinstallAnswersTests {
    static let seed = CloudInitSeed(
        instanceID: "4f0c", hostname: "srv", user: "dat", uid: 501, authorizedKeys: ["ssh-ed25519 AAAA dat@mac"],
        macAddress: MACAddress("02:05:a7:de:00:01")!, nameservers: [IPv4Address("192.168.50.1")!],
        locale: LinuxLocale(locale: "de_DE.UTF-8", timeZone: "Europe/Berlin", keyboards: ["us", "de(nodeadkeys)"]))
    let answers = AutoinstallAnswers(seed: Self.seed)

    static func quoted(_ text: String) -> String {
        YAML.render(.string(text)).trimmingCharacters(in: .newlines)
    }

    @Test func namesTheNoCloudFilesTheAgentAndTheSetUp() {
        #expect(Set(answers.files.keys) == ["user-data", "meta-data", "osmates-setup", "osmates-install"])
        #expect(answers.files["meta-data"] == "instance-id: \"4f0c\"\n")
        #expect(answers.files["osmates-install"] == CloudInitSeed.installScript(user: "dat"))
        #expect(answers.files["osmates-setup"] == AutoinstallAnswers.setUpScript)
        #expect(InstallerAnswers.subiquity(answers).installer == .ubuntuServer)
        #expect(InstallerAnswers.subiquity(answers).hostname == "srv")
        #expect(InstallerAnswers.subiquity(answers).files == answers.files)
    }

    // Every value comes from the seed: the account and its keys as on a cloud image, the seed's DHCP and DNS servers,
    // the creation's locale, zone and keyboards in the installer's own sections, and no identity or password.
    @Test func userDataIsTheInstallersAutoinstallAlone() throws {
        let lines = try #require(answers.files["user-data"]).split(separator: "\n", omittingEmptySubsequences: false)
        #expect(
            lines
                == [
                    "#cloud-config",
                    "autoinstall:",
                    "  version: 1",
                    "  locale: \"de_DE.UTF-8\"",
                    "  keyboard:",
                    "    layout: \"us,de\"",
                    "    variant: \",nodeadkeys\"",
                    "    toggle: \"alt_shift_toggle\"",
                    "  timezone: \"Europe/Berlin\"",
                    "  network:",
                    "    version: 2",
                    "    ethernets:",
                    "      primary:",
                    "        match:",
                    "          driver: \"virtio_net\"",
                    "        dhcp4: true",
                    "        dhcp-identifier: \"mac\"",
                    "        nameservers:",
                    "          addresses: [\"192.168.50.1\"]",
                    "  storage:",
                    "    layout:",
                    "      name: \"direct\"",
                    "      match:",
                    "        path: \"/dev/vda\"",
                    "    swap:",
                    "      size: 0",
                    "  ssh:",
                    "    install-server: true",
                    "    allow-pw: false",
                    "  user-data:",
                    "    hostname: \"srv\"",
                    "    users:",
                    "      - name: \"dat\"",
                    "        shell: \"/bin/bash\"",
                    "        sudo: \"ALL=(ALL) NOPASSWD:ALL\"",
                    "        lock_passwd: true",
                    "        uid: 501",
                    "        ssh_authorized_keys: [\"ssh-ed25519 AAAA dat@mac\"]",
                    "    write_files:",
                    "      - path: \"/var/lib/cloud/scripts/per-instance/osmates-console\"",
                    "        permissions: \"0755\"",
                    "        content: \(Self.quoted(CloudInitSeed.consoleScript))",
                    "  late-commands: [\(Self.quoted(InstallerAnswers.setUpCommand))]",
                    "  error-commands: [\(Self.quoted(InstallerAnswers.errorCommand))]",
                    "",
                ].map { Substring($0) })
        #expect(!lines.contains { $0.contains("identity") || $0.contains("password:") })
    }

    // The account is the seed's, which every Linux machine of OSMates gets.
    @Test func theInstalledSystemsAccountIsTheSeeds() {
        #expect(answers.installedSystem.first { $0.0 == "users" }?.1 == .list([.map(Self.seed.account)]))
    }

    // The installed system keeps the installer's netplan with cloud-init off, so a clone's new MAC address matches it.
    @Test func theNetworkIsTheSeedsForAnyMACAddress() throws {
        let network = YAML.render(try #require(answers.autoinstall.first { $0.0 == "network" }).1)
        let byMAC = #"macaddress: "02:05:a7:de:00:01""#
        #expect(Self.seed.networkConfig.contains(byMAC))
        #expect(network == Self.seed.networkConfig.replacingOccurrences(of: byMAC, with: #"driver: "virtio_net""#))

        var clone = Self.seed
        clone.macAddress = MACAddress("02:05:a7:de:00:02")!
        let cloned = try #require(AutoinstallAnswers(seed: clone).autoinstall.first { $0.0 == "network" })
        #expect(YAML.render(cloned.1) == network)
    }

    // Without a locale the installer keeps its own, en_US.UTF-8, UTC and US; one layout takes no switch.
    @Test func leavesTheLocaleOutWithoutOneAndTheSwitchWithOneLayout() throws {
        var bare = Self.seed
        bare.locale = nil
        let keys = AutoinstallAnswers(seed: bare).autoinstall.map(\.0)
        #expect(!keys.contains("locale") && !keys.contains("keyboard") && !keys.contains("timezone"))
        #expect(keys.first == "version")

        var french = Self.seed
        french.locale = LinuxLocale(locale: nil, timeZone: "Europe/Paris", keyboards: ["fr"])
        let config = AutoinstallAnswers(seed: french).autoinstall
        #expect(!config.map(\.0).contains("locale"), "a locale glibc lacks leaves the installer's")
        #expect(YAML.render(try #require(config.first { $0.0 == "keyboard" }).1) == "layout: \"fr\"\n")
        #expect(LinuxKeyboards.autoinstall(["us", "tr(f)"]).map(\.1) == ["us,tr", ",f", "alt_shift_toggle"])
    }

    @Test func noValueChangesTheDocumentsStructure() throws {
        var odd = Self.seed
        odd.hostname = "a\"\nautoinstall: {}"
        let userData = try #require(AutoinstallAnswers(seed: odd).files["user-data"])
        #expect(userData.contains(#"    hostname: "a\"\nautoinstall: {}""#))
        #expect(userData.split(separator: "\n").filter { !$0.hasPrefix(" ") } == ["#cloud-config", "autoinstall:"])
    }

    // Subiquity's client prints this before it writes a disk unless the kernel's command line has `autoinstall`.
    @Test func answersTheInstallersConfirmation() {
        let confirmation = ConsoleAnswer(prompt: "Continue with autoinstall? (yes|no)", reply: "yes")
        #expect(AutoinstallAnswers.confirmation == confirmation)
        #expect(throws: Never.self) { try AutoinstallAnswers.confirmation.validate() }
    }

    // MARK: - The late command and the first boot's end

    @Test(.timeLimit(.minutes(1))) func scriptsAreValidShell() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-autoinstall-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, text) in [
            ("osmates-setup", AutoinstallAnswers.setUpScript), ("finish", AutoinstallAnswers.finishScript),
            ("error", InstallerAnswers.errorCommand), ("late", InstallerAnswers.setUpCommand),
        ] {
            let script = folder.appending(path: name)
            try Data(text.utf8).write(to: script)
            let shell = Process()
            shell.executableURL = URL(filePath: "/bin/sh")
            shell.arguments = ["-n", script.path]
            try shell.run()
            shell.waitUntilExit()
            #expect(shell.terminationStatus == 0, "\(name)")
        }
    }

    // The agent goes into the installed system through OSMates' install script, run there, before the reboot.
    @Test func theLateCommandInstallsTheAgentInTheInstalledSystem() {
        let script = AutoinstallAnswers.setUpScript
        let steps = [
            "target=${TARGET_MOUNT_POINT:-/target}", "[ -d \"$target/etc\" ] || fail target 1", "say \"progress 80\"",
            #"cp "$here/$agent" "$here/$installer" "$target$staged/" || fail copy $?"#,
            #"curtin in-target -t "$target" -- sh "$staged/$installer" > "$console" 2>&1 || fail agent $?"#,
            #"rm -rf "$target$staged""#, #"[ -x "$target/usr/local/bin/osmates-agent" ] || fail agent 1"#,
            "say \"progress 90\"",
        ]
        let positions = steps.map { script.range(of: $0)?.lowerBound }
        #expect(positions.allSatisfy { $0 != nil })
        #expect(positions.compactMap(\.self) == positions.compactMap(\.self).sorted(), "in order")
        #expect(script.contains("agent=osmates-agent\n") && script.contains("installer=osmates-install\n"))
        #expect(script.contains(": > /run/osmates-setup-failed\n"), "the error command then stays quiet")
        #expect(InstallerAnswers.errorCommand.hasPrefix("[ -e /run/osmates-setup-failed ] || printf"))
    }

    // What the scripts print reads as the desktop's set-up lines (ADR-0136): failures with their words, then
    // `installed` from the agent's run alone.
    @Test func theirLinesReadAsTheSetUpsReport() {
        let failed = "\nOSMATES-DESKTOP failed the installer stopped with an error\n"
        #expect(InstallerAnswers.errorCommand.contains(#"printf '\n%s\n' 'OSMATES-DESKTOP failed the installer"#))
        #expect(DesktopSetUpReport.read(failed).failure == "the installer stopped with an error")
        #expect(!AutoinstallAnswers.setUpScript.contains("installed"), "the live system never says it")

        let finish = AutoinstallAnswers.finishScript
        #expect(finish.hasPrefix("cloud-init status --wait > /dev/null 2>&1\ncode=$?\n"))
        #expect(finish.contains(#"if [ "$code" != 0 ] && [ "$code" != 2 ]; then"#))
        #expect(finish.contains(#"printf '\nOSMATES-DESKTOP failed cloud-init: exit %s\n' "$code" > /dev/hvc0"#))
        #expect(finish.contains(#"printf '\nOSMATES-DESKTOP progress 100\n\nOSMATES-DESKTOP installed\n' > /dev/hvc0"#))
        #expect(finish.hasSuffix("systemctl --no-block poweroff\n"))
        let ended = DesktopSetUpReport.read("\nOSMATES-DESKTOP progress 100\n\nOSMATES-DESKTOP installed\n")
        #expect(ended.installed && ended.progress == 100 && ended.failure == nil)
    }
}
