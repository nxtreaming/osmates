import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

@Suite struct CloudInitSeedTests {
    let seed = CloudInitSeed(
        instanceID: "6f9619ff-8b86-d011-b42d-00c04fc964ff",
        hostname: "dev",
        user: "me",
        authorizedKeys: ["ssh-ed25519 AAAAC3Nza me@mac"],
        macAddress: MACAddress("02:05:a7:de:00:01")!,
        nameservers: [IPv4Address("192.168.50.1")!]
    )

    @Test func namesTheThreeNoCloudFilesAndTheInstallScript() {
        #expect(Set(seed.files.keys) == ["meta-data", "user-data", "network-config", "osmates-install"])
        #expect(seed.files["osmates-install"] == CloudInitSeed.installScript(user: "me"))
    }

    @Test func metaDataGivesTheInstanceAndHostName() {
        #expect(
            seed.metaData == """
                instance-id: "6f9619ff-8b86-d011-b42d-00c04fc964ff"
                local-hostname: "dev"

                """)
    }

    @Test func userDataCreatesTheUser() {
        let expected = """
            #cloud-config
            users:
              - name: "me"
                shell: "/bin/bash"
                sudo: "ALL=(ALL) NOPASSWD:ALL"
                lock_passwd: true
                ssh_authorized_keys: ["ssh-ed25519 AAAAC3Nza me@mac"]
            write_files:

            """
        #expect(seed.userData.hasPrefix(expected))
    }

    // cloud-init takes the ID as an integer; a string is deprecated (ADR-0082).
    @Test func givesTheAccountTheMacUsersID() {
        var seed = seed
        seed.uid = 501
        #expect(seed.userData.contains("    lock_passwd: true\n    uid: 501\n"))
        #expect(!self.seed.userData.contains("uid:"))
    }

    // The script writes the unit itself, so that it also works from the seed in a guest without cloud-init (ADR-0090).
    @Test func userDataInstallsTheAgent() {
        let files = seed.userData.components(separatedBy: "write_files:\n")[1]
        let expected = """
              - path: "/var/lib/cloud/scripts/per-boot/osmates-agent"
                permissions: "0755"
                content: \(YAML.render(.string(CloudInitSeed.installScript(user: "me"))))\
              - path: "/var/lib/cloud/scripts/per-instance/osmates-console"
                permissions: "0755"
                content: \(YAML.render(.string(CloudInitSeed.consoleScript)))\
              - path: "/etc/udev/rules.d/61-osmates-seed.rules"
                permissions: "0644"
                content: \(YAML.render(.string(CloudInitSeed.seedRule)))
            """
        #expect(files == expected)
        #expect(!seed.userData.contains("osmates-agent.service\"\n"), "no unit in write_files")
        #expect(CloudInitSeed.agentUnit.contains("ExecStart=/usr/local/bin/osmates-agent\n"))
        #expect(!seed.userData.contains("MIME-Version"))
        #expect(!seed.userData.contains("merge_how"))
    }

    // ADR-0090: systemd or OpenRC, the account's shell and doas rule, and the seed found by blkid or findfs.
    @Test func installScriptCoversSystemdOpenRCAndNeither() {
        let script = CloudInitSeed.installScript(user: "me")
        #expect(script.hasPrefix("#!/bin/sh\nset -eu\nagent=/usr/local/bin/osmates-agent\n"))
        #expect(script.contains("\nuser='me'\nif id \"$user\""))
        #expect(script.contains("if [ -d /run/systemd/system ]; then"))
        #expect(
            script.contains(
                "write_unit /etc/systemd/system/osmates-agent.service << 'EOF'\n\(CloudInitSeed.agentUnit)EOF\n"))
        #expect(script.contains(Self.enablesBoth))
        #expect(script.contains("elif command -v openrc-run > /dev/null; then"))
        #expect(script.contains("cat > /etc/init.d/osmates-agent << 'EOF'\n\(CloudInitSeed.openRCScript)EOF\n"))
        #expect(script.contains("rc-update add osmates-agent default"))
        #expect(script.contains("the guest agent needs systemd or OpenRC\" > /dev/console\n    exit 1\n"))
        #expect(script.contains("blkid -L cidata") && script.contains("findfs LABEL=CIDATA"))
        #expect(script.contains(#"if [ "$(basename "$0")" = osmates-install ] && [ -f "$here/osmates-agent" ]; then"#))
        #expect(CloudInitSeed.openRCScript.contains("supervisor=supervise-daemon\n"))
        #expect(CloudInitSeed.openRCScript.contains("respawn_max=0\n"))
        #expect(CloudInitSeed.openRCScript.contains("modprobe -q vmw_vsock_virtio_transport"))
    }

    // ADR-0134 decision 6: after systemd-binfmt, which drops every entry, and before sysinit.target, so that services
    // and their containers find Rosetta; written and enabled on systemd guests only, and harmless without the share.
    @Test func bootUnitRegistersRosettaBeforeSysinit() {
        #expect(
            CloudInitSeed.rosettaUnit == """
                [Unit]
                Description=OSMates Rosetta for x86_64 programs
                DefaultDependencies=no
                After=local-fs.target systemd-binfmt.service
                Before=sysinit.target shutdown.target
                Conflicts=shutdown.target

                [Service]
                Type=oneshot
                RemainAfterExit=yes
                ExecStart=-/usr/local/bin/osmates-agent rosetta
                TimeoutStartSec=10s

                [Install]
                WantedBy=sysinit.target

                """)
        let script = CloudInitSeed.installScript(user: "me")
        let systemd = script.components(separatedBy: "elif command -v openrc-run")
        #expect(systemd.count == 2)
        #expect(
            systemd[0].contains(
                "write_unit /etc/systemd/system/osmates-rosetta.service << 'EOF'\n\(CloudInitSeed.rosettaUnit)EOF\n"))
        #expect(systemd[0].contains(Self.enablesBoth))
        #expect(!systemd[1].contains("rosetta"), "OpenRC guests register when the agent connects")
        #expect(!seed.userData.contains("osmates-rosetta.service\"\n"), "no unit in write_files")
    }

    // cloud-init's timezone module links /etc/localtime behind systemd-timedated, which the agent reads the zone from:
    // at each boot timedated reads the file again before the agent starts (ADR-0165).
    @Test func timedatedReadsTheZoneAgainBeforeTheAgentStarts() throws {
        let script = CloudInitSeed.installScript(user: "me")
        let systemd = script.components(separatedBy: "elif command -v openrc-run")[0]
        let reread = try #require(
            systemd.range(of: "\n    systemctl try-restart systemd-timedated.service 2> /dev/null || true\n"))
        let restart = try #require(systemd.range(of: "systemctl restart osmates-agent.service"))
        let start = try #require(systemd.range(of: "systemctl start osmates-agent.service"))
        #expect(reread.upperBound <= restart.lowerBound && reread.upperBound <= start.lowerBound)
        #expect(!script.components(separatedBy: "elif command -v openrc-run")[1].contains("timedated"))
    }

    // useradd only warns about a missing shell, which sshd refuses; Alpine's doas reads /etc/doas.d.
    @Test func installScriptRepairsTheShellAndAddsADoasRule() {
        let script = CloudInitSeed.installScript(user: "me")
        #expect(script.contains(#"if [ ! -x "$shell" ] && command -v usermod > /dev/null; then"#))
        #expect(script.contains(#"usermod -s /bin/sh "$user""#))
        #expect(script.contains(#"'!' | '!!' | '!*')"#) && script.contains(#"usermod -p '*' "$user""#))
        #expect(script.contains("printf '%s\\n' \"$rule\" > /etc/doas.d/osmates.conf"))
        #expect(script.contains("chmod 0400 /etc/doas.d/osmates.conf"))
        #expect(script.contains("printf '%s\\n' \"$rule\" >> /etc/doas.conf"))
        #expect(CloudInitSeed.installScript(user: "a'b").contains(#"user='a'\''b'"#))
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["me", nil])
    func installScriptIsValidShell(_ user: String?) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appending(path: "osmates-install")
        try Data(CloudInitSeed.installScript(user: user).utf8).write(to: script)
        #expect(try await HostTool.run("/bin/sh", ["-n", script.path]).status == 0)
    }

    static let enablesBoth =
        "    if [ -n \"$units\" ]; then\n"
        + "        systemctl reenable --no-reload osmates-agent.service osmates-rosetta.service\n"
        + "        systemctl daemon-reload\n"
        + "    else\n"
        + "        for unit in osmates-agent.service osmates-rosetta.service; do\n"
        + "            systemctl is-enabled -q \"$unit\" || systemctl enable --no-reload \"$unit\"\n"
        + "        done\n"
        + "    fi\n"

    // Runs `script` with /bin/sh in `folder`, its PATH starting with `folder/bin`.
    static func runShell(_ script: String, in folder: URL) async throws -> Int32 {
        try await HostTool.run(
            "/bin/sh", ["-c", script], environment: ["PATH": folder.appending(path: "bin").path + ":/usr/bin:/bin"],
            in: folder
        ).status
    }

    static func tool(_ name: String, _ body: String, in folder: URL) throws {
        let bin = folder.appending(path: "bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let file = bin.appending(path: name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    // A clone's boot finds the units its source wrote, so systemd reloads nothing while its agent starts. Units that
    // changed are written, linked afresh and reloaded once; a unit found disabled is enabled without a reload.
    @Test(.timeLimit(.minutes(1))) func aBootThatFindsItsUnitsReloadsNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-units-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.tool(
            "systemctl",
            """
            echo "$*" >> "$PWD/calls"
            case $1 in
            is-enabled) [ -f "$PWD/enabled-$3" ] ;;
            enable | reenable) for unit in "$@"; do case $unit in *.service) touch "$PWD/enabled-$unit" ;; esac; done ;;
            esac
            """, in: folder)
        let script = CloudInitSeed.installScript(user: nil)
        let start = try #require(script.range(of: "    units=\n"))
        let end = try #require(script.range(of: "    # cloud-init's timezone module"))
        let boot =
            "set -eu\n"
            + script[start.lowerBound..<end.lowerBound].replacingOccurrences(
                of: "/etc/systemd/system/", with: folder.path + "/")
        let calls = folder.appending(path: "calls")
        func booted() async throws -> String {
            #expect(try await Self.runShell(boot, in: folder) == 0)
            defer { try? FileManager.default.removeItem(at: calls) }
            return try String(contentsOf: calls, encoding: .utf8)
        }
        let relinked = "reenable --no-reload osmates-agent.service osmates-rosetta.service\ndaemon-reload\n"
        let asked = "is-enabled -q osmates-agent.service\nis-enabled -q osmates-rosetta.service\n"

        #expect(try await booted() == relinked)
        #expect(try await booted() == asked)
        let unit = folder.appending(path: "osmates-agent.service")
        #expect(try String(contentsOf: unit, encoding: .utf8) == CloudInitSeed.agentUnit)

        try Data("[Unit]\n".utf8).write(to: unit)
        #expect(try await booted() == relinked)
        #expect(try String(contentsOf: unit, encoding: .utf8) == CloudInitSeed.agentUnit)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "osmates-agent.service.new").path))

        try FileManager.default.removeItem(at: folder.appending(path: "enabled-osmates-rosetta.service"))
        #expect(try await booted() == asked + "enable --no-reload osmates-rosetta.service\n")
    }

    // A clone's new instance finds the console settings and a menu made after them and the image's settings, so
    // update-grub does not run again; settings that changed, or a menu older than either, run it.
    @Test(.timeLimit(.minutes(1))) func aCloneKeepsTheMenuItsSourceMade() async throws {
        let folder = try Self.bootFolder("grub")
        defer { try? FileManager.default.removeItem(at: folder) }
        let menu = folder.appending(path: "boot/grub/grub.cfg").path
        // The menu update-grub writes is an hour newer than the settings, whatever the clock's resolution.
        try Self.tool(
            "update-grub", "echo ran >> \"$PWD/updates\"; touch -t \"$(date -v+1H +%Y%m%d%H%M)\" \"\(menu)\"",
            in: folder)
        let defaults = folder.appending(path: "default/grub")
        try Data("GRUB_CMDLINE_LINUX_DEFAULT=\"quiet\"\n".utf8).write(to: defaults)
        let script = Self.inFolder(CloudInitSeed.consoleScript, folder)
        let updates = folder.appending(path: "updates")

        #expect(try await Self.runShell(script, in: folder) == 0)
        #expect(try await Self.runShell(script, in: folder) == 0)
        #expect(try String(contentsOf: updates, encoding: .utf8) == "ran\n")

        try Data("GRUB_CMDLINE_LINUX_DEFAULT=quiet\n".utf8)
            .write(to: folder.appending(path: "default/grub.d/90-osmates-console.cfg"))
        #expect(try await Self.runShell(script, in: folder) == 0)
        #expect(try String(contentsOf: updates, encoding: .utf8) == "ran\nran\n")

        try Self.touch(defaults, hours: 2)
        #expect(try await Self.runShell(script, in: folder) == 0)
        #expect(try String(contentsOf: updates, encoding: .utf8) == "ran\nran\nran\n")
    }

    // openSUSE's pbl edits the command line of whichever boot loader the image has, GRUB, GRUB with BLS or
    // systemd-boot, and makes its menu. It keeps one value for each key, so the consoles go in as one option.
    @Test(.timeLimit(.minutes(1)), arguments: LinuxConsole.allCases)
    func openSUSEsPBLTakesTheConsoles(console: LinuxConsole) async throws {
        let folder = try Self.bootFolder("pbl")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.tool("pbl", "for argument in \"$@\"; do echo \"$argument\" >> \"$PWD/calls\"; done", in: folder)
        try Self.tool("grub2-mkconfig", "echo ran >> \"$PWD/updates\"", in: folder)
        try Data().write(to: folder.appending(path: "boot/grub2/grub.cfg"))

        #expect(
            try await Self.runShell(Self.inFolder(CloudInitSeed.consoleScript(for: console), folder), in: folder) == 0)
        let sizes = console.sizes.flatMap { ["--add-option", $0] }
        let calls = try String(contentsOf: folder.appending(path: "calls"), encoding: .utf8)
        #expect(
            calls.split(separator: "\n").map(String.init)
                == ["--del-option", "console", "--add-option", "console=\(console.rawValue) console=tty0"] + sizes
                + ["--config"])
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "updates").path), "pbl makes the menu")
    }

    // grub-mkconfig without Debian's grub.d reads the settings through a line in /etc/default/grub, which takes the
    // image's consoles out of both command lines and adds OSMates' last, and writes the menu the image has.
    @Test(.timeLimit(.minutes(1))) func plainGRUBReadsTheSettingsThroughItsDefaults() async throws {
        let folder = try Self.bootFolder("grub2")
        defer { try? FileManager.default.removeItem(at: folder) }
        // As grub-mkconfig does: the settings sourced with sh, the menu written where -o says, an hour later.
        try Self.tool(
            "grub2-mkconfig",
            """
            echo "$*" >> "$PWD/updates"
            . "$PWD/default/grub"
            echo "linux /vmlinuz $GRUB_CMDLINE_LINUX $GRUB_CMDLINE_LINUX_DEFAULT" > "$2"
            touch -t "$(date -v+1H +%Y%m%d%H%M)" "$2"
            """, in: folder)
        let defaults = folder.appending(path: "default/grub")
        let script = Self.inFolder(CloudInitSeed.consoleScript, folder)
        let menu = folder.appending(path: "boot/grub2/grub.cfg")

        #expect(try await Self.runShell(script, in: folder) == 0)
        #expect(!FileManager.default.fileExists(atPath: defaults.path), "no menu, no change")

        try Data().write(to: menu)
        let image = "GRUB_CMDLINE_LINUX=\"console=ttyAMA0,115200\"\nGRUB_CMDLINE_LINUX_DEFAULT=\"quiet console=tty1\""
        try Data(image.utf8).write(to: defaults)
        #expect(try await Self.runShell(script, in: folder) == 0)
        #expect(try await Self.runShell(script, in: folder) == 0)
        #expect(
            try String(contentsOf: folder.appending(path: "updates"), encoding: .utf8) == "-o \(menu.path)\n",
            "a clone makes no menu")
        let settings = folder.appending(path: "default/grub.d/90-osmates-console.cfg").path
        #expect(
            try String(contentsOf: defaults, encoding: .utf8)
                == image + "\n[ ! -f \(settings) ] || . \(settings)\n")
        let line = try String(contentsOf: menu, encoding: .utf8).split(separator: " ", omittingEmptySubsequences: true)
        #expect(
            line.joined(separator: " ")
                == "linux /vmlinuz quiet console=hvc0 console=tty0 systemd.tty.rows.hvc0=24 "
                + "systemd.tty.columns.hvc0=80\n")
    }

    // systemd-boot's kernel-install writes each entry with /etc/kernel/cmdline: the line the image had, from that
    // file, the vendor's or the running kernel's, without the loader's own arguments and the image's consoles.
    @Test(.timeLimit(.minutes(1))) func systemdBootTakesTheArgumentsThroughKernelInstall() async throws {
        let folder = try Self.bootFolder("sd-boot")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.tool("bootctl", "[ \"$1\" = is-installed ]", in: folder)
        try Self.tool("kernel-install", "echo \"$*\" >> \"$PWD/updates\"", in: folder)
        try Data(
            #"BOOT_IMAGE=/vmlinuz root=UUID=1 console=ttyAMA0,115200 quiet initrd=\initrd systemd.machine_id=0a console=tty1"#
                .utf8
        ).write(to: folder.appending(path: "proc-cmdline"))
        let script = Self.inFolder(CloudInitSeed.consoleScript, folder)

        #expect(try await Self.runShell(script, in: folder) == 0)
        #expect(try await Self.runShell(script, in: folder) == 0)
        #expect(
            try String(contentsOf: folder.appending(path: "kernel/cmdline"), encoding: .utf8)
                == "root=UUID=1 quiet console=hvc0 console=tty0 systemd.tty.rows.hvc0=24 systemd.tty.columns.hvc0=80\n")
        #expect(try String(contentsOf: folder.appending(path: "updates"), encoding: .utf8) == "add-all\n")

        try Data("root=UUID=2 rw systemd.tty.rows.hvc0=50\n".utf8).write(to: folder.appending(path: "kernel/cmdline"))
        #expect(try await Self.runShell(script, in: folder) == 0)
        #expect(
            try String(contentsOf: folder.appending(path: "kernel/cmdline"), encoding: .utf8)
                == "root=UUID=2 rw console=hvc0 console=tty0 systemd.tty.rows.hvc0=24 systemd.tty.columns.hvc0=80\n")
        #expect(try String(contentsOf: folder.appending(path: "updates"), encoding: .utf8) == "add-all\nadd-all\n")
    }

    // Alpine's Limine has none of the tools, so nothing changes and nothing is frozen.
    @Test(.timeLimit(.minutes(1))) func anImageWithoutAToolIsLeftAlone() async throws {
        let folder = try Self.bootFolder("none")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.tool("fsfreeze", "echo \"$*\" >> \"$PWD/frozen\"", in: folder)

        #expect(try await Self.runShell(Self.inFolder(CloudInitSeed.consoleScript, folder), in: folder) == 0)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(left == ["bin", "boot", "default"], "\(left)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "default").path).isEmpty)
    }

    // A folder whose bin has findmnt and fsfreeze, for the console script with its paths moved into it.
    static func bootFolder(_ name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-\(name)-\(UUID().uuidString)")
        for path in ["boot/grub", "boot/grub2", "default"] {
            try FileManager.default.createDirectory(
                at: folder.appending(path: path), withIntermediateDirectories: true)
        }
        try tool("findmnt", "echo /", in: folder)
        try tool("fsfreeze", "exit 0", in: folder)
        return folder
    }

    static func inFolder(_ script: String, _ folder: URL) -> String {
        script
            .replacingOccurrences(of: "/etc/default/grub", with: folder.appending(path: "default/grub").path)
            .replacingOccurrences(of: "/boot/", with: folder.appending(path: "boot").path + "/")
            .replacingOccurrences(of: "/etc/kernel", with: folder.appending(path: "kernel").path)
            .replacingOccurrences(of: "/usr/lib/kernel/cmdline", with: folder.appending(path: "lib-cmdline").path)
            .replacingOccurrences(of: "/proc/cmdline", with: folder.appending(path: "proc-cmdline").path)
    }

    static func touch(_ file: URL, hours: Int) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date.now.addingTimeInterval(Double(hours) * 3600)], ofItemAtPath: file.path)
    }

    // The OSMATES disc's copy, for an imported machine: no account is touched (ADR-0147 point 3).
    @Test func aScriptWithoutAccountLeavesAccountsAlone() {
        let script = CloudInitSeed.installScript(user: nil)
        for account in ["user=", "usermod", "doas", "getent"] {
            #expect(!script.contains(account), "\(account)")
        }
        #expect(script.contains(Self.enablesBoth))
        #expect(script.contains("rc-update add osmates-agent default"))
    }

    // Run as osmates-install from a disc, the agent beside it is the one; no meta-data is needed there.
    @Test func findsItsFilesBesideItselfWithoutMetaData() {
        let script = CloudInitSeed.installScript(user: nil)
        #expect(script.contains(#"if [ "$(basename "$0")" = osmates-install ] && [ -f "$here/osmates-agent" ]; then"#))
        #expect(script.contains("    source=$here\n"))
        #expect(!script.contains("meta-data"))
        #expect(CloudInitSeed.agentInstallScriptPath.hasSuffix("/osmates-agent"), "the per-boot copy always mounts")
    }

    // Else the OSMATES disc, then the seed as before.
    @Test func findsItsFilesOnOSMATES() throws {
        let script = CloudInitSeed.installScript(user: "me")
        let osmates = try #require(script.range(of: "blkid -L OSMATES"))
        let cidata = try #require(script.range(of: "blkid -L cidata"))
        #expect(osmates.lowerBound < cidata.lowerBound)
        #expect(script.contains("findfs LABEL=OSMATES"))
    }

    @Test func hintRunsTheSeedsScript() {
        #expect(
            CloudInitSeed.manualInstallCommand
                == #"d=$(findfs LABEL=cidata || findfs LABEL=CIDATA) && mount -o ro "$d" /mnt && sh /mnt/osmates-install; umount /mnt"#
        )
        #expect(CloudInitSeed.neverAnsweredHint.hasSuffix(CloudInitSeed.manualInstallCommand))
    }

    // ADR-0090: the person's part first, OSMates' cloud-config last with merge_how, each in base64.
    @Test func joinsThePersonsUserDataInAMIMEDocument() throws {
        var seed = seed
        seed.personsUserData = try GuestUserData(Data("#cloud-config\nhostname: web\n".utf8))
        let document = seed.userData
        let boundary = "==osmates-6f9619ff-8b86-d011-b42d-00c04fc964ff=="
        #expect(document.hasPrefix("MIME-Version: 1.0\nContent-Type: multipart/mixed; boundary=\"\(boundary)\"\n\n"))
        let parts = document.components(separatedBy: "--\(boundary)")
        #expect(parts.count == 4)
        #expect(parts[3] == "--\n")
        #expect(parts[1].hasPrefix("\nContent-Type: text/plain; charset=\"utf-8\"\n"))
        #expect(try decoded(parts[1]) == "#cloud-config\nhostname: web\n")
        #expect(parts[2].hasPrefix("\nContent-Type: text/cloud-config; charset=\"utf-8\"\n"))
        let ours = try decoded(parts[2])
        #expect(
            ours.hasPrefix(
                """
                #cloud-config
                merge_how:
                  - name: "list"
                    settings: ["append"]
                  - name: "dict"
                    settings: ["no_replace", "recurse_list"]
                users:
                  - name: "me"

                """))
        #expect(ours.contains("/var/lib/cloud/scripts/per-boot/osmates-agent"))
    }

    // ADR-0165: cloud-init's locale, timezone and keyboard modules, each value one quoted scalar.
    @Test func setsTheLocaleZoneAndKeyboard() {
        var seed = seed
        seed.locale = LinuxLocale(
            locale: "de_DE.UTF-8", timeZone: "Europe/Berlin", keyboards: ["de", "us(dvorak)"])
        #expect(
            seed.userData.hasPrefix(
                """
                #cloud-config
                locale: "de_DE.UTF-8"
                timezone: "Europe/Berlin"
                keyboard:
                  layout: "de,us"
                  variant: ",dvorak"
                  options: "grp:alt_shift_toggle"
                users:
                  - name: "me"

                """))
        seed.locale?.locale = nil
        seed.locale?.keyboards = ["us"]
        #expect(
            seed.userData.hasPrefix("#cloud-config\ntimezone: \"Europe/Berlin\"\nkeyboard:\n  layout: \"us\"\nusers:\n")
        )
    }

    // Debian 13's cloud-init asks locale-gen for the locale by argument, which Debian's ignores: the locale goes into
    // /etc/locale.gen first, in OSMates' part, so a person's write_files keeps it. Fedora generates none.
    @Test func listsTheLocaleForLocaleGen() throws {
        var seed = seed
        seed.locale = LinuxLocale(locale: "de_DE.UTF-8", timeZone: "Europe/Berlin", keyboards: ["de"])
        let entry = """
              - path: "/etc/locale.gen"
                content: "de_DE.UTF-8 UTF-8\\n"
                append: true

            """
        #expect(seed.userData.contains("\nwrite_files:\n") && seed.userData.contains(entry), "\(seed.userData)")

        seed.personsUserData = try GuestUserData(
            Data("#cloud-config\nwrite_files:\n  - path: /etc/motd\n    content: hi\n".utf8))
        let boundary = "==osmates-6f9619ff-8b86-d011-b42d-00c04fc964ff=="
        let parts = seed.userData.components(separatedBy: "--\(boundary)")
        let localePart = try decoded(parts[1])
        #expect(!localePart.contains("locale.gen"), "not in the part the person's replaces")
        let ours = try decoded(parts[3])
        #expect(ours.contains(entry), "\(ours)")

        seed.generatesLocale = false
        #expect(!seed.userData.contains("locale.gen"))
        seed.generatesLocale = true
        seed.locale?.locale = nil
        #expect(!seed.userData.contains("locale.gen"), "the image's locale stays")
    }

    // The locale comes before the person's part, whose default dict(replace) replaces each key it sets, the keyboard
    // whole; OSMates' account and agent still come last.
    @Test func thePersonsUserDataWinsOverTheLocale() throws {
        var seed = seed
        seed.locale = LinuxLocale(locale: "fr_FR.UTF-8", timeZone: "Europe/Paris", keyboards: ["fr"])
        seed.personsUserData = try GuestUserData(Data("#cloud-config\nkeyboard:\n  layout: de\n".utf8))
        let boundary = "==osmates-6f9619ff-8b86-d011-b42d-00c04fc964ff=="
        let parts = seed.userData.components(separatedBy: "--\(boundary)")
        #expect(parts.count == 5)
        #expect(parts[1].hasPrefix("\nContent-Type: text/cloud-config; charset=\"utf-8\"\n"))
        #expect(
            try decoded(parts[1])
                == "#cloud-config\nlocale: \"fr_FR.UTF-8\"\ntimezone: \"Europe/Paris\"\nkeyboard:\n  layout: \"fr\"\n")
        #expect(try decoded(parts[2]) == "#cloud-config\nkeyboard:\n  layout: de\n")
        let ours = try decoded(parts[3])
        #expect(ours.hasPrefix("#cloud-config\nmerge_how:\n") && !ours.contains("locale:"))
        #expect(parts[4] == "--\n")
        // Without a locale the document is as before.
        seed.locale = nil
        #expect(seed.userData.components(separatedBy: "--\(boundary)").count == 4)
    }

    @Test func nestsAMIMEDocumentAsItIs() throws {
        let mime =
            "MIME-Version: 1.0\nContent-Type: multipart/mixed; boundary=\"X\"\n\n--X\nContent-Type: text/x-shellscript\n\n#!/bin/sh\n--X--\n"
        var seed = seed
        seed.personsUserData = try GuestUserData(Data(mime.utf8))
        #expect(seed.userData.contains("\n" + mime + "--==osmates-"))
    }

    @Test func movesTheBoundaryOutOfThePersonsContent() throws {
        var seed = seed
        seed.personsUserData = try GuestUserData(
            Data("#!/bin/sh\necho ==osmates-6f9619ff-8b86-d011-b42d-00c04fc964ff==\n".utf8))
        #expect(seed.userData.contains("boundary=\"==osmates-6f9619ff-8b86-d011-b42d-00c04fc964ff-1==\""))
    }

    // The base64 body of a part, decoded.
    private func decoded(_ part: String) throws -> String {
        let body = try #require(part.components(separatedBy: "\n\n").dropFirst().first)
        let data = try #require(Data(base64Encoded: body, options: .ignoreUnknownCharacters))
        return String(decoding: data, as: UTF8.self)
    }

    // systemd asks a console for its size, through a cursor position report nothing answers, only when none is set.
    // On the engine hvc0 is no kernel console but has a getty (ADR-0223).
    @Test func aConsoleHasItsSizeOnTheCommandLine() {
        #expect(
            LinuxConsole.virtio.kernelArguments
                == "console=hvc0 console=tty0 systemd.tty.rows.hvc0=24 systemd.tty.columns.hvc0=80")
        #expect(
            LinuxConsole.pl011.kernelArguments
                == "console=ttyAMA0 console=tty0 systemd.tty.rows.ttyAMA0=24 systemd.tty.columns.ttyAMA0=80 "
                + "systemd.tty.rows.hvc0=24 systemd.tty.columns.hvc0=80")
    }

    // ADR-0073: grubby puts the consoles in place of the image's; the grub.d settings take the image's out and add
    // them last. tty0 stays /dev/console.
    @Test func logsTheKernelConsoleFromTheSecondBoot() throws {
        let script = CloudInitSeed.consoleScript
        #expect(script.hasPrefix("#!/bin/sh\n"))
        #expect(
            script.contains(
                #"grubby --update-kernel=ALL --args="console=hvc0 console=tty0 "#
                    + #"systemd.tty.rows.hvc0=24 systemd.tty.columns.hvc0=80""#))
        #expect(
            script.contains(
                "    cat > \"$settings.new\" << 'EOF'\n\(CloudInitSeed.consoleGrubSettings)EOF\n"))
        #expect(script.contains("    mv \"$settings.new\" \"$settings\"\n    \"$@\"\nfi\n"))
        // Plain grub-mkconfig last, as Fedora and Debian have it beside their own tools.
        let tools = ["grubby", "update-grub", "pbl", "kernel-install", "grub-mkconfig"]
        let places = try tools.map { try #require(script.range(of: "command -v \($0)")).lowerBound }
        #expect(places == places.sorted())
        // ADR-0079: GRUB, which reads the disk without the journal, finds the new menu after a power cut.
        #expect(
            script.hasSuffix(
                "fi\nboot=$(findmnt -n -o TARGET -T /boot)\nif fsfreeze --freeze \"$boot\"; then\n"
                    + "    fsfreeze --unfreeze \"$boot\"\nfi\n"))
        let entry = seed.userData.components(separatedBy: "- path: \"\(CloudInitSeed.consoleScriptPath)\"\n")
        #expect(entry.count == 2)
        #expect(entry.last?.hasPrefix("    permissions: \"0755\"\n    content: \"#!/bin/sh\\n") == true)
        #expect(!seed.userData.contains("\nupdate-grub"), "the script stays one quoted scalar")
    }

    // The seed's drive is hidden from a desktop's file manager, on every image, from the boot after the first.
    @Test func hidesTheSeedsDriveFromDesktops() {
        #expect(
            CloudInitSeed.seedRule == #"SUBSYSTEM=="block", ENV{ID_FS_LABEL}=="cidata", ENV{UDISKS_IGNORE}="1""# + "\n")
        let entry = seed.userData.components(separatedBy: "- path: \"\(CloudInitSeed.seedRulePath)\"\n")
        #expect(entry.count == 2)
        #expect(
            entry.last?.hasPrefix(
                #"    permissions: "0644"\#n    content: "SUBSYSTEM==\"block\", ENV{ID_FS_LABEL}==\"cidata\""#)
                == true)
    }

    // grub-mkconfig sources the settings after the image's: Ubuntu 26.04 keeps console=tty1 console=ttyAMA0, and a
    // console=tty1 left on the line would take the VT from tty0; Debian 13 has none.
    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            ("", "console=tty1 console=ttyAMA0"), ("", ""), ("console=ttyS0,115200 consoleblank=0", "quiet"),
        ])
    func grubTakesOutTheImagesConsoles(linux: String, linuxDefault: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-grub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = folder.appending(path: "90-osmates-console.cfg")
        try Data(CloudInitSeed.consoleGrubSettings.utf8).write(to: settings)
        let shell = try await HostTool.run(
            "/bin/sh",
            [
                "-ec",
                #"GRUB_CMDLINE_LINUX="$1" GRUB_CMDLINE_LINUX_DEFAULT="$2"; . "$3"; echo "$GRUB_CMDLINE_LINUX $GRUB_CMDLINE_LINUX_DEFAULT""#,
                "sh", linux, linuxDefault, settings.path,
            ])
        let line = String(decoding: shell.output, as: UTF8.self)
        #expect(shell.status == 0)
        let arguments = line.split(whereSeparator: \.isWhitespace)
        #expect(arguments.filter { $0.hasPrefix("console=") } == ["console=hvc0", "console=tty0"], "\(line)")
        #expect(
            arguments.filter { !$0.hasPrefix("console=") }
                == "\(linux) \(linuxDefault)".split(separator: " ").filter { !$0.hasPrefix("console=") }
                + ["systemd.tty.rows.hvc0=24", "systemd.tty.columns.hvc0=80"])
    }

    @Test func networkConfigMatchesTheDeviceAndAddsNameServers() {
        #expect(
            seed.networkConfig == """
                version: 2
                ethernets:
                  primary:
                    match:
                      macaddress: "02:05:a7:de:00:01"
                    dhcp4: true
                    dhcp-identifier: "mac"
                    nameservers:
                      addresses: ["192.168.50.1"]

                """)
    }

    // MARK: - A desktop (ADR-0136)

    var desktopSeed: CloudInitSeed {
        var desktop = seed
        desktop.desktop = .xfce
        return desktop
    }

    // The files' paths and modes as rendered, in order after the agent's and the console's.
    static func writtenFiles(_ userData: String) -> [(path: String, permissions: String)] {
        let lines = userData.components(separatedBy: "\n")
        return lines.indices.compactMap { index in
            guard lines[index].hasPrefix("  - path: \""), index + 1 < lines.count else { return nil }
            let path = lines[index].dropFirst("  - path: \"".count).dropLast()
            let permissions = lines[index + 1].dropFirst("    permissions: \"".count).dropLast()
            return (String(path), String(permissions))
        }
    }

    @Test func aDesktopSeedSetsUpXfce() throws {
        let files = Self.writtenFiles(desktopSeed.userData)
        #expect(
            files.map(\.path) == [
                "/var/lib/cloud/scripts/per-boot/osmates-agent", "/var/lib/cloud/scripts/per-instance/osmates-console",
                "/etc/udev/rules.d/61-osmates-seed.rules", "/etc/apt/preferences.d/osmates-desktop",
                "/etc/lightdm/lightdm.conf.d/50-osmates.conf",
                "/etc/xdg/autostart/osmates-desktop-session.desktop", "/usr/local/lib/osmates/desktop-session",
                "/usr/local/lib/osmates/desktop-setup", "/etc/systemd/system/osmates-desktop-setup.service",
                "/var/lib/cloud/scripts/per-instance/osmates-desktop",
            ])
        #expect(
            files.map(\.permissions) == [
                "0755", "0755", "0644", "0644", "0644", "0644", "0755", "0755", "0644", "0755",
            ])
        let desktop = LinuxDesktop.xfce
        #expect(
            desktop.lightDMConfiguration(user: "me")
                == "[Seat:*]\nautologin-user=me\nautologin-user-timeout=0\nautologin-session=xfce\n")
        #expect(
            desktopSeed.userData.contains(YAML.render(.string(desktop.lightDMConfiguration(user: "me"))).dropLast()))
        #expect(
            desktop.aptPin
                == "Package: xfce4-screensaver xscreensaver mate-screensaver\nPin: version *\n"
                + "Pin-Priority: -1\n")
        #expect(LinuxDesktop.setUpUnit.contains("Wants=network-online.target\n"))
        #expect(LinuxDesktop.setUpUnit.contains("ConditionPathExists=!/var/lib/osmates/desktop-installed\n"))
        #expect(
            LinuxDesktop.setUpUnit.contains("Type=oneshot\n")
                && LinuxDesktop.setUpUnit.contains("TimeoutStartSec=55min\n"))
        #expect(
            LinuxDesktop.enableScript
                == "#!/bin/sh\nset -eu\nsystemctl daemon-reload\nsystemctl enable osmates-desktop-setup.service\n"
                + "systemctl start --no-block osmates-desktop-setup.service\n")
        #expect(LinuxDesktop.autostartEntry.contains("Exec=/usr/local/lib/osmates/desktop-session\nNoDisplay=true\n"))
        #expect(LinuxDesktop.sessionScript.contains("xset s off -dpms"))
        #expect(
            LinuxDesktop.sessionScript.contains(
                "busctl --user set-property org.a11y.Bus /org/a11y/bus org.a11y.Status IsEnabled b true"))

        var withUserData = desktopSeed
        withUserData.personsUserData = try GuestUserData(Data("#cloud-config\nruncmd: [true]\n".utf8))
        let parts = withUserData.userData.components(
            separatedBy: "--==osmates-6f9619ff-8b86-d011-b42d-00c04fc964ff==")
        #expect(parts.count == 4)
        #expect(try decoded(parts[1]) == "#cloud-config\nruncmd: [true]\n", "the person's part first")
        #expect(try decoded(parts[2]).contains("/etc/systemd/system/osmates-desktop-setup.service"))
    }

    // GDM signs the account in from gdm3's own file, which --force-confold keeps; dconf's system database keeps GNOME
    // from locking by itself or sleeping, and the set-up compiles it once dconf's command is installed, then leaves the
    // network to NetworkManager from the next start (ADR-0234).
    @Test func aGNOMESeedSetsUpUbuntusDesktop() throws {
        var gnomeSeed = seed
        gnomeSeed.desktop = .gnome
        let files = Self.writtenFiles(gnomeSeed.userData)
        #expect(
            files.map(\.path) == [
                "/var/lib/cloud/scripts/per-boot/osmates-agent", "/var/lib/cloud/scripts/per-instance/osmates-console",
                "/etc/udev/rules.d/61-osmates-seed.rules", "/etc/apt/preferences.d/osmates-desktop",
                "/etc/gdm3/custom.conf", "/etc/dconf/profile/user", "/etc/dconf/db/local.d/00-osmates",
                "/etc/xdg/autostart/osmates-desktop-session.desktop", "/usr/local/lib/osmates/desktop-session",
                "/usr/local/lib/osmates/desktop-setup", "/etc/systemd/system/osmates-desktop-setup.service",
                "/var/lib/cloud/scripts/per-instance/osmates-desktop",
            ])
        #expect(
            files.map(\.permissions) == [
                "0755", "0755", "0644", "0644", "0644", "0644", "0644", "0644", "0755", "0755", "0644", "0755",
            ])
        #expect(
            LinuxDesktop.gdmConfiguration(user: "me") == "[daemon]\nAutomaticLoginEnable=true\nAutomaticLogin=me\n")
        #expect(gnomeSeed.userData.contains(YAML.render(.string(LinuxDesktop.gdmConfiguration(user: "me"))).dropLast()))
        #expect(LinuxDesktop.dconfProfile == "user-db:user\nsystem-db:local\n")
        for setting in [
            "[org/gnome/desktop/screensaver]\nlock-enabled=false", "[org/gnome/desktop/session]\nidle-delay=uint32 0",
            "sleep-inactive-ac-type='nothing'", "sleep-inactive-battery-type='nothing'",
            "[org/gnome/desktop/interface]\ntoolkit-accessibility=true",
        ] {
            #expect(LinuxDesktop.gnomeDefaults.contains(setting), "\(setting)")
        }
        #expect(LinuxDesktop.gnome.aptPin == "Package: gnome-initial-setup\nPin: version *\nPin-Priority: -1\n")
        #expect(!gnomeSeed.userData.contains("lightdm"))

        let script = LinuxDesktop.gnome.setUpScript
        #expect(script.contains("packages='ubuntu-desktop-minimal wl-clipboard'"))
        #expect(script.contains("-o Dpkg::Options::=--force-confold"), "gdm3 keeps the seed's custom.conf")
        let installed = try #require(script.range(of: "retry install install_packages"))
        let settings = try #require(script.range(of: "\ndconf update > \"$console\" 2>&1 || fail settings $?\n"))
        let network = try #require(
            script.range(
                of: "systemctl disable systemd-networkd.service systemd-networkd.socket "
                    + "systemd-networkd-wait-online.service \\\n    > \"$console\" 2>&1 || fail network $?\n"))
        let target = try #require(script.range(of: "systemctl set-default graphical.target"))
        #expect(installed.lowerBound < settings.lowerBound && settings.lowerBound < network.lowerBound)
        #expect(network.lowerBound < target.lowerBound)
        #expect(!script.contains("xfce4") && !LinuxDesktop.xfce.setUpScript.contains("dconf"))
        #expect(!LinuxDesktop.xfce.setUpScript.contains("networkd"), "Xfce brings no NetworkManager")
    }

    @Test(.timeLimit(.minutes(1)), arguments: LinuxDesktop.Kind.allCases)
    func theDesktopsScriptsAreValidShell(_ kind: LinuxDesktop.Kind) async throws {
        let desktop = try #require([LinuxDesktop.xfce, .gnome].first { $0.id == kind })
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-desktop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for file in desktop.files(user: "me") where file.permissions == "0755" {
            let script = folder.appending(path: URL(filePath: file.path).lastPathComponent)
            try Data(file.content.utf8).write(to: script)
            #expect(try await HostTool.run("/bin/sh", ["-n", script.path]).status == 0, "\(kind) \(file.path)")
        }
    }

    // multi-user.target wants the unit; without its own After= on the target, Debian's cloud-final (after the target)
    // and the unit (after cloud-final) close a cycle on every later boot.
    @Test func theSetUpUnitAvoidsTheBootCycle() {
        let unit = LinuxDesktop.setUpUnit
        #expect(unit.contains("\nAfter=multi-user.target cloud-final.service network-online.target\n"))
        #expect(unit.hasSuffix("[Install]\nWantedBy=multi-user.target\n"))
        #expect(!unit.contains("Before="))
    }

    @Test func theSetUpReportsOnTheConsole() {
        let script = LinuxDesktop.xfce.setUpScript
        #expect(script.hasPrefix("#!/bin/sh\nset -u\nexport DEBIAN_FRONTEND=noninteractive\nconsole=/dev/hvc0\n"))
        #expect(
            script.contains("packages='xfce4 xfce4-terminal lightdm at-spi2-core dbus-user-session firefox-esr xclip'"))
        #expect(script.contains("-o APT::Status-Fd=3 install $packages 3>&1 > \"$console\" 2>&1"))
        #expect(script.contains("printf '\\nOSMATES-DESKTOP %s\\n' \"$*\" > \"$console\""))
        #expect(script.contains("say \"progress $n\""))
        #expect(script.contains("say \"failed $1: exit $2\""))
        #expect(script.contains("say installed\nsystemctl --no-block poweroff\n"))
        #expect(script.contains("dlstatus) half=0 ;;") && script.contains("pmstatus) half=50 ;;"))
        #expect(script.contains("fstrim / > \"$console\" 2>&1"))
        #expect(script.contains("touch \"$marker\"") && script.contains("marker=/var/lib/osmates/desktop-installed"))
        let marker = script.range(of: "touch \"$marker\"")?.lowerBound
        // osmatesd may turn the guest off once the line is out.
        let sync = script.range(of: "\nsync\nsay installed\n")?.lowerBound
        let installed = script.range(of: "say installed")?.lowerBound
        #expect(marker != nil && installed != nil && marker! < installed!, "the marker before the line")
        #expect(marker != nil && sync != nil && marker! < sync!, "the marker and dpkg's state on the disk first")
        // pmstatus stops short of 100 when its last percent is between 98 and 100.
        let finished = script.range(of: "retry install install_packages\nsay \"progress 100\"\n")?.lowerBound
        #expect(finished != nil && installed != nil && finished! < installed!, "100 after the install, before the end")
        #expect(script.contains("cp /etc/xdg/xfce4/panel/default.xml \"$panel\""))
        #expect(script.contains("systemctl set-default graphical.target"))
    }

    // APT takes the lists lock once without waiting, and unattended-upgrades is in the cloud image.
    @Test func theSetUpHoldsOffAptDaily() throws {
        let script = LinuxDesktop.xfce.setUpScript
        let stop = try #require(script.range(of: "systemctl stop apt-daily.timer apt-daily-upgrade.timer"))
        let update = try #require(script.range(of: "retry update update_lists"))
        let install = try #require(script.range(of: "retry install install_packages"))
        #expect(stop.lowerBound < update.lowerBound && update.lowerBound < install.lowerBound)
        #expect(script.contains("systemctl is-active --quiet apt-daily.service apt-daily-upgrade.service"))
        #expect(script.contains("while apt_daily_runs && [ \"$waited\" -lt 900 ]; do"))
        #expect(script.contains("[ \"$tries\" -lt 3 ] || fail \"$step\" \"$code\""))
        #expect(script.contains("sleep 30"))
        #expect(script.contains("-o DPkg::Lock::Timeout=600") && script.contains("-o Acquire::Retries=3"))
        #expect(script.contains("apt-get -q -o Acquire::Retries=3 --error-on=any update"), "a network failure retries")
    }

    @Test func theSetUpMasksSleep() {
        #expect(
            LinuxDesktop.xfce.setUpScript.contains(
                "systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target "
                    + "suspend-then-hibernate.target"))
    }

    @Test func aPlainImageHasNoDesktopParts() {
        #expect(Self.writtenFiles(seed.userData).count == 3)
        #expect(!seed.userData.contains("osmates-desktop"))
        #expect(!seed.userData.contains("lightdm"))
    }

    @Test func leavesOutWhatIsNotGiven() {
        var plain = seed
        plain.authorizedKeys = []
        plain.nameservers = []
        #expect(!plain.userData.contains("ssh_authorized_keys"))
        #expect(!plain.networkConfig.contains("nameservers"))
    }

    @Test func quotesEveryStringSoNoValueChangesTheStructure() {
        let text = YAML.render(.map([("key", .string("a\"b\\c\nd: [e]\u{1}"))]))
        #expect(text == #"key: "a\"b\\c\nd: [e]\u0001""# + "\n")
    }

    @Test func rendersNestedListsOfMaps() {
        let text = YAML.render(
            .map([("items", .list([.map([("a", .integer(1)), ("b", .list([]))]), .map([("c", .bool(false))])]))]))
        #expect(
            text == """
                items:
                  - a: 1
                    b: []
                  - c: false

                """)
    }
}
