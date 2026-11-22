import Foundation
import Testing

@testable import OSMatesDomain

// The answer disc openSUSE Leap's ISO installs from with no question asked: an Agama profile on a volume labeled
// OEMDRV, made from the machine's seed (ADR-0204).
@Suite struct AgamaAnswersTests {
    static let seed = AutoinstallAnswersTests.seed
    let answers = AgamaAnswers(seed: Self.seed)

    func profile(_ answers: AgamaAnswers) throws -> NSDictionary {
        let text = try #require(answers.files["autoinst.json"])
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary)
    }

    @Test func namesTheProfileTheAgentAndTheSetUp() {
        #expect(Set(answers.files.keys) == ["autoinst.json", "osmates-setup", "osmates-install"])
        #expect(answers.files["osmates-install"] == CloudInitSeed.installScript(user: "dat"))
        #expect(answers.files["osmates-setup"] == answers.setUpScript)
        let disc = InstallerAnswers.agama(answers)
        #expect(disc.installer == .openSUSELeap && disc.hostname == "srv" && disc.files == answers.files)
        #expect(disc.volumeName == "OEMDRV", "the label Agama looks for autoinst.json on without inst.auto")
    }

    // Every value comes from the seed: the account without a password, the host name, DHCP with the Mac's DNS servers
    // on any Ethernet device, the whole disk with no swap, the kernel's consoles, and the creation's locale, zone and
    // first keyboard. The post-installation script runs in the installer's system.
    @Test func theProfileIsTheInstallersAlone() throws {
        let expected: NSDictionary = [
            "product": ["id": "openSUSE_Leap"],
            "hostname": ["static": "srv"],
            "user": ["fullName": "dat", "userName": "dat", "password": "!", "hashedPassword": true],
            "network": [
                "connections": [
                    [
                        "id": "osmates", "method4": "auto", "method6": "auto", "autoconnect": true,
                        "nameservers": ["192.168.50.1"],
                    ]
                ]
            ],
            "storage": [
                "drives": [
                    ["search": "/dev/vda", "partitions": [["filesystem": ["path": "/"], "size": ["min": "5 GiB"]]]]
                ]
            ],
            "bootloader": [
                "extraKernelParams":
                    "console=hvc0 console=tty0 systemd.tty.rows.hvc0=24 systemd.tty.columns.hvc0=80"
            ],
            "localization": ["language": "de_DE.UTF-8", "timezone": "Europe/Berlin", "keyboard": "us"],
            "scripts": [
                "pre": [["name": "osmates-profile-watch", "content": AgamaAnswers.profileWatchStart]],
                "post": [
                    [
                        "name": "osmates-setup", "chroot": false,
                        "content": "#!/bin/sh\n" + #"d=$(findfs LABEL=OEMDRV) && mkdir -p /run/osmates && "#
                            + #"mount -o ro "$d" /run/osmates && sh /run/osmates/osmates-setup"# + "\n",
                    ]
                ],
            ],
        ]
        #expect(try profile(answers) == expected)
        #expect(!(try #require(answers.files["autoinst.json"])).contains("\"root\""), "Agama locks root itself")
    }

    // Without a locale Agama keeps the product's, and without the Mac's DNS servers the connection takes DHCP's.
    @Test func leavesOutWhatTheSeedLacks() throws {
        var bare = Self.seed
        bare.locale = nil
        bare.nameservers = []
        let written = try profile(AgamaAnswers(seed: bare))
        #expect(written["localization"] == nil)
        let network = try #require(written["network"] as? NSDictionary)
        let connection = try #require((network["connections"] as? [NSDictionary])?.first)
        #expect(connection["nameservers"] == nil && connection["interface"] == nil && connection["macAddress"] == nil)

        var chosen = Self.seed
        chosen.locale = LinuxLocale(locale: nil, timeZone: "Asia/Ho_Chi_Minh", keyboards: ["us(dvorak)", "vn"])
        let localization = try #require(try profile(AgamaAnswers(seed: chosen))["localization"] as? NSDictionary)
        #expect(localization == ["timezone": "Asia/Ho_Chi_Minh", "keyboard": "us-dvorak"])
    }

    // Agama takes one keymap in the console's form, of a name its keymaps have; others type on US.
    @Test func theKeyboardIsTheFirstLayoutAsAConsoleKeymap() {
        #expect(AgamaAnswers.keymap(["de(nodeadkeys)", "us"]) == "de-nodeadkeys")
        #expect(AgamaAnswers.keymap(["fr"]) == "fr")
        #expect(AgamaAnswers.keymap(["bw", "us"]) == "us" && AgamaAnswers.keymap([]) == "us")
        #expect(AgamaAnswers.keymapsAgamaLacks.allSatisfy(LinuxKeyboards.isKnown), "names OSMates sets")
    }

    // JSONEncoder writes every value, so none adds a key or a script.
    @Test func noValueChangesTheProfilesStructure() throws {
        var odd = Self.seed
        odd.hostname = #"a", "scripts": {"pre": [] }, "x": ""#
        odd.user = "d\"\n}t"
        let written = try profile(AgamaAnswers(seed: odd))
        #expect(
            Set(written.allKeys.compactMap { $0 as? String })
                == Set(try profile(answers).allKeys.compactMap { $0 as? String }))
        #expect((written["hostname"] as? NSDictionary)?["static"] as? String == odd.hostname)
        #expect((written["user"] as? NSDictionary)?["userName"] as? String == odd.user)
    }

    // The agent goes into the installed system through OSMates' install script; the account takes the Mac user's ID
    // and the keys first, then sudo, SSH and the SELinux labels. A failure line is the only report, as Agama goes on
    // whatever the script exits with.
    @Test func theScriptInstallsTheAgentInTheInstalledSystem() {
        let script = answers.setUpScript
        let steps = [
            "target=/mnt", "[ -d \"$target/etc\" ] || fail target 1", "say \"progress 80\"",
            #"chroot "$target" usermod -u "$uid" "$user" > "$console" 2>&1 || fail account $?"#,
            #"printf '%s' "$keys" > "$target$home/.ssh/authorized_keys""#,
            #"chroot "$target" chown -R "$user:" "$home/.ssh"; } || fail keys $?"#,
            #"cp "$here/$agent" "$here/$installer" "$target$staged/" || fail copy $?"#,
            #"chroot "$target" sh "$staged/$installer" > "$console" 2>&1 || fail agent $?"#,
            #"[ -x "$target/usr/local/bin/osmates-agent" ] || fail agent 1"#,
            #"printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$user" > "$target$sudoers""#,
            #"chroot "$target" systemctl enable sshd.service > "$console" 2>&1 || fail ssh $?"#,
            #"chroot "$target" restorecon -F /usr/local/bin/osmates-agent"#,
            #"chroot "$target" restorecon -RF "$home/.ssh""#, "say \"progress 90\"",
        ]
        let positions = steps.map { script.range(of: $0)?.lowerBound }
        #expect(positions.allSatisfy { $0 != nil }, "\(positions)")
        #expect(positions.compactMap(\.self) == positions.compactMap(\.self).sorted(), "in order")
        #expect(script.contains("user='dat'\nuid='501'\nkeys='ssh-ed25519 AAAA dat@mac\n'\n"))
        #expect(!script.contains("installed"), "the installer's system never says it")
        var bare = Self.seed
        bare.uid = nil
        bare.authorizedKeys = ["  ", ""]
        #expect(AgamaAnswers(seed: bare).setUpScript.contains("uid=''\nkeys=''\n"))
    }

    @Test(.timeLimit(.minutes(1))) func scriptsAreValidShell() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-agama-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, text) in [
            ("osmates-setup", answers.setUpScript), ("post", AgamaAnswers.setUpCommand),
            ("pre", AgamaAnswers.profileWatchStart), ("watch", AgamaAnswers.profileWatch),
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

    // The watch script, run with fakes of systemctl and journalctl, with what its journal holds.
    func watch(journal: [String: String]) throws -> DesktopSetUpReport {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-agama-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ text: String, as name: String) throws {
            let file = folder.appending(path: name)
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        // The automatic installation has ended.
        try write("#!/bin/sh\nexit 3\n", as: "systemctl")
        let cases = journal.map { unit, lines in "*\(unit)*) cat << 'LINES'\n\(lines)\nLINES\n;;" }.sorted()
        try write("#!/bin/sh\ncase \"$*\" in\n\(cases.joined(separator: "\n"))\nesac\n", as: "journalctl")
        let console = folder.appending(path: "console")
        try write(
            AgamaAnswers.profileWatch.replacingOccurrences(
                of: "console=/dev/hvc0", with: "console=\(console.path)"), as: "watch")
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = [folder.appending(path: "watch").path]
        shell.environment = ["PATH": "\(folder.path):/usr/bin:/bin"]
        try shell.run()
        shell.waitUntilExit()
        #expect(shell.terminationStatus == 0)
        var report = DesktopSetUpReport()
        let written = (try? String(contentsOf: console, encoding: .utf8)) ?? ""
        for line in written.split(separator: "\n") {
            report.read(line: line)
        }
        return report
    }

    // Agama 17's service goes on to its login prompt when a profile it refuses is all there is, and says why only in
    // its journals; the pre-script's unit says it on the console, where the creation reads a failure.
    @Test(.timeLimit(.minutes(1))) func agamasRefusalFailsTheCreation() throws {
        let refused = try watch(journal: [
            "agama-autoinstall": """
            Could not load the configuration from label://OEMDRV/autoinst.json
            Skipping the auto-installation: No configuration was found
            """,
            "agama-web-server": """
            response for 6756498952683548: 400 Bad Request 101.071438ms
            Server return error Agama service error: Could not perform action 'Unknown product. Available products: \
            '["openSUSE_Leap", "openSUSE_Leap_Micro"]''
            """,
        ])
        let failure = try #require(refused.failure)
        #expect(
            failure.hasPrefix("Agama did not take the profile: Agama service error: Could not perform action"),
            "\(failure)")
        #expect(failure.contains("openSUSE_Leap_Micro"), "\(failure)")

        let bare = try watch(journal: [
            "agama-autoinstall": "Skipping the auto-installation: No configuration was found"
        ])
        #expect(
            bare.failure == "Agama did not take the profile: Skipping the auto-installation: No configuration was found"
        )
    }

    // An installation that started, or ended with its machine, leaves the console as it is.
    @Test(.timeLimit(.minutes(1))) func anAutomaticInstallationThatStartsReportsNothing() throws {
        let started = try watch(journal: ["agama-autoinstall": "Configuration loaded from label://OEMDRV/autoinst.json"]
        )
        #expect(started == DesktopSetUpReport())
    }

    // The installed system's first boot ends through its agent, as Anaconda's does.
    @Test func theInstallerEndsThroughItsAgent() {
        #expect(LinuxInstaller.openSUSELeap.program == .agama && LinuxInstaller.openSUSELeap.takesLocale)
        #expect(LinuxInstaller.openSUSELeap.finishScript == KickstartAnswers.finishScript)
        #expect(LinuxInstaller.openSUSELeap.finishesThroughItsAgent && LinuxInstaller.openSUSELeap.desktop == nil)
    }
}
