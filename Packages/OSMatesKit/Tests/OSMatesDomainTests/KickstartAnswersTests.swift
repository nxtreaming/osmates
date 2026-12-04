import Foundation
import Testing

@testable import OSMatesDomain

// The answer disc Fedora's and CentOS's ISOs install from with no question asked, a kickstart on a volume labeled
// OEMDRV made from the machine's seed (ADR-0173, ADR-0204).
@Suite struct KickstartAnswersTests {
    static let seed = AutoinstallAnswersTests.seed
    let answers = KickstartAnswers(seed: Self.seed)

    func lines(_ answers: KickstartAnswers) throws -> [Substring] {
        try #require(answers.files["ks.cfg"]).split(separator: "\n", omittingEmptySubsequences: false)
    }

    @Test func namesTheKickstartTheAgentAndTheSetUp() {
        #expect(Set(answers.files.keys) == ["ks.cfg", "osmates-setup", "osmates-install"])
        #expect(answers.files["osmates-install"] == CloudInitSeed.installScript(user: "me"))
        #expect(answers.files["osmates-setup"] == answers.setUpScript)
        let disc = InstallerAnswers.anaconda(answers)
        #expect(disc.files == answers.files)
        #expect(disc.volumeName == "OEMDRV", "the label Anaconda's initramfs reads ks.cfg from")
        #expect(InstallerAnswers.subiquity(AutoinstallAnswers(seed: Self.seed)).volumeName == "cidata")
        // Anaconda's initramfs also takes an OEMDRV volume for a driver disc, which a top-level ISO or rhdd3 makes.
        #expect(!answers.files.keys.contains { $0.lowercased().hasSuffix(".iso") || $0 == "rhdd3" })
    }

    // Every value comes from the seed: the account and its keys as on a cloud image, the network the seed names, and
    // the creation's locale, zone and keyboards in Anaconda's own commands. The ISO is the source, as no command
    // names another.
    @Test func theKickstartIsTheInstallersAlone() throws {
        #expect(
            try lines(answers)
                == [
                    "text --non-interactive",
                    "lang 'de_DE.UTF-8'",
                    "keyboard --xlayouts='us','de (nodeadkeys)' --switch='grp:alt_shift_toggle'",
                    "timezone 'Europe/Berlin' --utc",
                    "network --device='02:05:a7:de:00:01' --bootproto=dhcp --activate --nameserver='192.168.50.1'"
                        + " --hostname='srv'",
                    "ignoredisk --only-use='vda'",
                    "zerombr",
                    "clearpart --all --initlabel --drives='vda'",
                    "reqpart",
                    "part / --fstype=ext4 --grow --ondisk='vda'",
                    "bootloader --append='console=hvc0 console=tty0 systemd.tty.rows.hvc0=24 "
                        + "systemd.tty.columns.hvc0=80'",
                    "rootpw --lock",
                    "user --name='me' --uid=501 --shell=/bin/bash --lock",
                    "sshkey --username='me' 'ssh-ed25519 AAAA me@mac'",
                    "services --enabled=sshd",
                    "firstboot --disable",
                    "reboot",
                    "",
                    "%packages",
                    "@^server-product-environment",
                    "%end",
                    "",
                    "%post --nochroot --erroronfail",
                    #"d=$(findfs LABEL=OEMDRV) && mkdir -p /run/osmates && mount -o ro "$d" /run/osmates"#
                        + " && sh /run/osmates/osmates-setup",
                    "%end",
                    "",
                    "%onerror",
                    InstallerAnswers.errorCommand,
                    "%end",
                    "",
                ].map { Substring($0) })
    }

    // A Linux machine takes no password: root and the account are locked, and no hash is written.
    @Test func writesNoPassword() throws {
        let kickstart = try #require(answers.files["ks.cfg"])
        #expect(!kickstart.contains("--password") && !kickstart.contains("--iscrypted") && !kickstart.contains("$6$"))
        #expect(kickstart.contains("\nrootpw --lock\n") && kickstart.contains(" --lock\nsshkey "))
    }

    // Without a locale Anaconda gets its own language and the US layout, at UTC; one layout takes no switch, and a
    // locale glibc lacks leaves Anaconda's.
    @Test func fallsBackToTheInstallersDefaults() throws {
        var bare = Self.seed
        bare.locale = nil
        bare.uid = nil
        bare.nameservers = []
        let plain = try lines(KickstartAnswers(seed: bare))
        #expect(plain.contains("lang 'en_US.UTF-8'") && plain.contains("timezone 'Etc/UTC' --utc"))
        #expect(plain.contains("keyboard --xlayouts='us'"))
        #expect(plain.contains("user --name='me' --shell=/bin/bash --lock"), "the image's ID without the Mac's")
        #expect(plain.contains("network --device='02:05:a7:de:00:01' --bootproto=dhcp --activate --hostname='srv'"))

        var french = Self.seed
        french.locale = LinuxLocale(locale: nil, timeZone: "Europe/Paris", keyboards: ["fr"])
        let config = try lines(KickstartAnswers(seed: french))
        #expect(config.contains("lang 'en_US.UTF-8'") && config.contains("keyboard --xlayouts='fr'"))
        #expect(LinuxKeyboards.kickstart(["us", "tr(f)", "us(dvorak)"]) == ["us", "tr (f)", "us (dvorak)"])
    }

    // One `sshkey` for each line of authorized_keys, the empty ones left out.
    @Test func eachKeyLineIsItsOwnCommand() throws {
        var keyed = Self.seed
        keyed.authorizedKeys = ["ssh-ed25519 AAAA one\n\nssh-ed25519 BBBB two\r\n", "  ", "ssh-rsa CCCC it's"]
        let keys = try lines(KickstartAnswers(seed: keyed)).filter { $0.hasPrefix("sshkey ") }
        #expect(
            keys == [
                "sshkey --username='me' 'ssh-ed25519 AAAA one'",
                "sshkey --username='me' 'ssh-ed25519 BBBB two'",
                #"sshkey --username='me' 'ssh-rsa CCCC it'\''s'"#,
            ])
    }

    // Every value is one quoted word on its own line: a line break of any kind Python splits at becomes a space.
    @Test func noValueChangesTheDocumentsStructure() throws {
        var odd = Self.seed
        odd.hostname = "a'\n%post\u{2028}reboot\u{1C}#"
        odd.user = "d\u{85}t"
        odd.authorizedKeys = ["ssh-ed25519 AAAA\u{0B}%pre"]
        let written = try lines(KickstartAnswers(seed: odd))
        #expect(written.count == (try lines(answers)).count + 1, "the key's two lines")
        #expect(
            written.filter { $0.hasPrefix("%") }
                == ["%packages", "%end", "%post --nochroot --erroronfail", "%end", "%onerror", "%end"])
        #expect(written.contains { $0.hasPrefix("network ") && $0.hasSuffix(#" --hostname='a'\'' %post reboot #'"#) })
        #expect(written.contains("user --name='d t' --uid=501 --shell=/bin/bash --lock"))
        #expect(written.contains("sshkey --username='d t' 'ssh-ed25519 AAAA'"))
        #expect(written.contains("sshkey --username='d t' '%pre'"))
        #expect(KickstartAnswers.word("a\tb") == "'a b'" && KickstartAnswers.word("") == "''")
    }

    // The packages' section between %packages and its %end.
    func packages(_ answers: KickstartAnswers) throws -> [Substring] {
        let written = try lines(answers)
        let start = try #require(written.firstIndex(of: "%packages"))
        let end = try #require(written[start...].firstIndex(of: "%end"))
        return Array(written[written.index(after: start)..<end])
    }

    // Fedora's network install ISO holds no packages: Workstation's environment and its updates come from Fedora's
    // metalinks, which carry repomd.xml's digests, without GNOME's first-login set-up. Every other line is the
    // Server's (ADR-0204).
    @Test func fedoraWorkstationTakesItsEnvironmentFromFedorasMirrors() throws {
        let workstation = KickstartAnswers(seed: Self.seed, product: .fedoraWorkstation)
        let written = try lines(workstation)
        #expect(
            Array(written.prefix(3))
                == [
                    "text --non-interactive",
                    "url --metalink='https://mirrors.fedoraproject.org/metalink?repo=fedora-44&arch=aarch64'",
                    "repo --name='updates' --metalink="
                        + "'https://mirrors.fedoraproject.org/metalink?repo=updates-released-f44&arch=aarch64'",
                ])
        #expect(try packages(workstation) == ["@^workstation-product-environment", "-gnome-initial-setup"])
        let server = try lines(answers)
        #expect(
            written.dropFirst(3).filter { !$0.hasPrefix("@^") && !$0.hasPrefix("-gnome") }
                == server.dropFirst().filter { !$0.hasPrefix("@^") })
        #expect(try packages(answers) == ["@^server-product-environment"])
        let disc = InstallerAnswers.anaconda(workstation)
        #expect(disc.volumeName == "OEMDRV")
    }

    // CentOS Stream's boot ISO holds no packages either: BaseOS and AppStream come from CentOS's metalinks, and the
    // environment is the Server's, as Fedora Server's (ADR-0204).
    @Test func centOSStreamInstallsTheServerEnvironmentFromCentOSsMirrors() throws {
        let centOS = KickstartAnswers(seed: Self.seed, product: .centOSStream)
        let written = try lines(centOS)
        let baseOS = "https://mirrors.centos.org/metalink?repo=centos-baseos-10-stream&arch=aarch64&protocol=https,http"
        let appStream =
            "https://mirrors.centos.org/metalink?repo=centos-appstream-10-stream&arch=aarch64&protocol=https,http"
        let sources = [
            "text --non-interactive", "url --metalink='\(baseOS)'", "repo --name='AppStream' --metalink='\(appStream)'",
        ]
        #expect(written.prefix(3).map(String.init) == sources)
        #expect(Array(written.dropFirst(3)) == Array(try lines(answers).dropFirst()))
        #expect(centOS.setUpScript == answers.setUpScript, "SELinux and sudo as on Fedora Server")
    }

    // The account has no password: GDM signs it in by itself, GNOME neither locks nor sleeps, and toolkits turn on
    // their accessibility for the agent's element tree. The files get their SELinux labels (ADR-0204).
    @Test func theWorkstationsPostSetsGNOMEUpAfterTheAgent() {
        let script = KickstartAnswers(seed: Self.seed, product: .fedoraWorkstation).setUpScript
        let steps = [
            "fail selinux $?",
            #"printf '[daemon]\nAutomaticLoginEnable=True\nAutomaticLogin=%s\n' "$user" > "$target$gdm""#,
            #"cat > "$target$dconf" << 'EOF'"#, "[org/gnome/desktop/screensaver]\nlock-enabled=false\n",
            #"chroot "$target" dconf update"#,
            #"chroot "$target" systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target"#,
            #"chroot "$target" systemctl set-default graphical.target > "$console" 2>&1 || fail target $?"#,
            #"chroot "$target" restorecon -RF "$gdm" /etc/dconf"#,
            "say \"progress 90\"",
        ]
        let positions = steps.map { script.range(of: $0)?.lowerBound }
        #expect(positions.allSatisfy { $0 != nil }, "\(positions)")
        #expect(positions.compactMap(\.self) == positions.compactMap(\.self).sorted(), "in order")
        #expect(
            script.contains("gdm=/etc/gdm/custom.conf\n") && script.contains("dconf=/etc/dconf/db/local.d/00-osmates\n")
        )
        for setting in [
            "idle-delay=uint32 0", "sleep-inactive-ac-type='nothing'", "sleep-inactive-battery-type='nothing'",
            "[org/gnome/desktop/interface]\ntoolkit-accessibility=true",
        ] {
            #expect(KickstartAnswers.dconfSettings.contains(setting), "\(setting)")
        }
        #expect(!answers.setUpScript.contains("gdm") && !answers.setUpScript.contains("dconf"), "a server has none")
    }

    // MARK: - The %post and the first boot's end

    @Test(.timeLimit(.minutes(1))) func scriptsAreValidShell() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-kickstart-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, text) in [
            ("osmates-setup", answers.setUpScript), ("finish", KickstartAnswers.finishScript),
            ("workstation", KickstartAnswers(seed: Self.seed, product: .fedoraWorkstation).setUpScript),
            ("post", KickstartAnswers.setUpCommand), ("error", InstallerAnswers.errorCommand),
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

    // The agent goes into the installed system through OSMates' install script, run there before the reboot, then
    // sudo and the SELinux labels of what was written.
    @Test func thePostInstallsTheAgentInTheInstalledSystem() {
        let script = answers.setUpScript
        let steps = [
            "target=${ANA_INSTALL_PATH:-/mnt/sysimage}", "[ -d \"$target/etc\" ] || fail target 1",
            "say \"progress 80\"", #"cp "$here/$agent" "$here/$installer" "$target$staged/" || fail copy $?"#,
            #"chroot "$target" sh "$staged/$installer" > "$console" 2>&1 || fail agent $?"#,
            #"rm -rf "$target$staged""#, #"[ -x "$target/usr/local/bin/osmates-agent" ] || fail agent 1"#,
            #"printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$user" > "$target$sudoers" && chmod 0440 "$target$sudoers""#,
            #"chroot "$target" restorecon -F /usr/local/bin/osmates-agent /etc/systemd/system/osmates-agent.service"#,
            #"/etc/systemd/system/osmates-rosetta.service "$sudoers" > "$console" 2>&1 || fail selinux $?"#,
            "say \"progress 90\"",
        ]
        let positions = steps.map { script.range(of: $0)?.lowerBound }
        #expect(positions.allSatisfy { $0 != nil })
        #expect(positions.compactMap(\.self) == positions.compactMap(\.self).sorted(), "in order")
        #expect(script.contains("user='me'\n") && script.contains("sudoers=/etc/sudoers.d/90-osmates\n"))
        #expect(script.contains(": > /run/osmates-setup-failed\n"), "the error script then stays quiet")
        #expect(!script.contains("installed"), "the installer's system never says it")
        let quoted = CloudInitSeed(instanceID: "1", hostname: "a", user: "a'b", macAddress: Self.seed.macAddress)
        #expect(KickstartAnswers(seed: quoted).setUpScript.contains(#"user='a'\''b'"#))
    }

    // What the scripts print reads as the desktop's set-up lines (ADR-0136): `installed` comes from the agent's run
    // alone, once the first boot has ended, each line written until hvc0 takes it.
    @Test func theirLinesReadAsTheSetUpsReport() {
        let finish = KickstartAnswers.finishScript
        #expect(finish.hasPrefix(InstallerAnswers.consoleLine))
        #expect(finish.contains("\nstate=$(systemctl is-system-running --wait 2> /dev/null)\ncase $state in\n"))
        #expect(finish.contains("running | degraded) ;;"))
        #expect(finish.contains(#"    say "failed boot: ${state:-unknown}"\#n    exit 1"#))
        #expect(finish.hasSuffix("say \"progress 100\"\nsay installed\nsystemctl --no-block poweroff\n"))
        #expect(DesktopSetUpReport.read("\nOSMATES-DESKTOP failed boot: stopping\n").failure == "boot: stopping")
    }

    // A getty that starts on hvc0 as the boot ends hangs it up, and the write in flight fails: the line goes again a
    // second later, ten times at most. A folder in hvc0's place refuses the write as the hung-up tty does.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aLineHvc0RefusesIsWrittenAgain(takesItLater: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-console-\(UUID().uuidString)")
        let console = folder.appending(path: "hvc0")
        try FileManager.default.createDirectory(at: console, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let wait = takesItLater ? #"sleep() { n=$((n + 1)); rmdir "$console"; }"# : #"sleep() { n=$((n + 1)); }"#
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = [
            "-c",
            "console=$1; n=0; \(wait)\n"
                + InstallerAnswers.consoleLine.replacingOccurrences(of: "/dev/hvc0", with: #""$console""#)
                + #"say installed; echo "$? $n""#,
            "sh", console.path,
        ]
        let output = Pipe()
        shell.standardOutput = output
        try shell.run()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        shell.waitUntilExit()
        if takesItLater {
            #expect(result == "0 1\n")
            #expect(try String(contentsOf: console, encoding: .utf8) == "\nOSMATES-DESKTOP installed\n")
        } else {
            #expect(result == "1 9\n", "nine waits between ten writes")
        }
    }

    @Test func theInstallerTakesTheLocaleAndEndsThroughItsAgent() {
        #expect(LinuxInstaller.fedoraServer.title == "Fedora" && LinuxInstaller.fedoraServer.desktop == nil)
        #expect(
            LinuxInstaller.fedoraWorkstation.title == "Fedora" && LinuxInstaller.fedoraWorkstation.desktop == "GNOME")
        for installer in [LinuxInstaller.fedoraWorkstation, .centOSStream] {
            #expect(installer.program == .anaconda && installer.takesLocale)
            #expect(installer.finishScript == KickstartAnswers.finishScript)
        }
        #expect(LinuxInstaller.fedoraServer.takesLocale && LinuxInstaller.ubuntuServer.takesLocale)
        #expect(!LinuxInstaller.omarchy.takesLocale)
        #expect(LinuxInstaller.fedoraServer.finishScript == KickstartAnswers.finishScript)
        #expect(LinuxInstaller.ubuntuServer.finishScript == AutoinstallAnswers.finishScript)
        #expect(LinuxInstaller.omarchy.finishScript == nil && !LinuxInstaller.omarchy.finishesThroughItsAgent)
    }
}
