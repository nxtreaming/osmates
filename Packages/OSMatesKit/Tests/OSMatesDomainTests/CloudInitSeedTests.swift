import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct CloudInitSeedTests {
    let seed = CloudInitSeed(
        instanceID: "6f9619ff-8b86-d011-b42d-00c04fc964ff",
        hostname: "dev",
        user: "dat",
        authorizedKeys: ["ssh-ed25519 AAAAC3Nza dat@mac"],
        macAddress: MACAddress("02:05:a7:de:00:01")!,
        nameservers: [IPv4Address("192.168.50.1")!]
    )

    @Test func namesTheThreeNoCloudFilesAndTheInstallScript() {
        #expect(Set(seed.files.keys) == ["meta-data", "user-data", "network-config", "osmates-install"])
        #expect(seed.files["osmates-install"] == CloudInitSeed.installScript(user: "dat"))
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
              - name: "dat"
                shell: "/bin/bash"
                sudo: "ALL=(ALL) NOPASSWD:ALL"
                lock_passwd: true
                ssh_authorized_keys: ["ssh-ed25519 AAAAC3Nza dat@mac"]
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
                content: \(YAML.render(.string(CloudInitSeed.installScript(user: "dat"))))\
              - path: "/var/lib/cloud/scripts/per-instance/osmates-console"
                permissions: "0755"
                content: \(YAML.render(.string(CloudInitSeed.consoleScript)))
            """
        #expect(files == expected)
        #expect(!seed.userData.contains("osmates-agent.service\"\n"), "no unit in write_files")
        #expect(CloudInitSeed.agentUnit.contains("ExecStart=/usr/local/bin/osmates-agent\n"))
        #expect(!seed.userData.contains("MIME-Version"))
        #expect(!seed.userData.contains("merge_how"))
    }

    // ADR-0090: systemd or OpenRC, the account's shell and doas rule, and the seed found by blkid or findfs.
    @Test func installScriptCoversSystemdOpenRCAndNeither() {
        let script = CloudInitSeed.installScript(user: "dat")
        #expect(script.hasPrefix("#!/bin/sh\nset -eu\nuser='dat'\n"))
        #expect(script.contains("if [ -d /run/systemd/system ]; then"))
        #expect(
            script.contains("cat > /etc/systemd/system/osmates-agent.service << 'EOF'\n\(CloudInitSeed.agentUnit)EOF\n")
        )
        #expect(script.contains("systemctl enable osmates-agent.service"))
        #expect(script.contains("elif command -v openrc-run > /dev/null; then"))
        #expect(script.contains("cat > /etc/init.d/osmates-agent << 'EOF'\n\(CloudInitSeed.openRCScript)EOF\n"))
        #expect(script.contains("rc-update add osmates-agent default"))
        #expect(script.contains("the guest agent needs systemd or OpenRC\" > /dev/console\n    exit 1\n"))
        #expect(script.contains("blkid -L cidata") && script.contains("findfs LABEL=CIDATA"))
        #expect(script.contains(#"if [ -f "$here/meta-data" ] && [ -f "$here/osmates-agent" ]; then"#))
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
        let script = CloudInitSeed.installScript(user: "dat")
        let systemd = script.components(separatedBy: "elif command -v openrc-run")
        #expect(systemd.count == 2)
        #expect(
            systemd[0].contains(
                "cat > /etc/systemd/system/osmates-rosetta.service << 'EOF'\n\(CloudInitSeed.rosettaUnit)EOF\n"))
        #expect(systemd[0].contains("systemctl daemon-reload\n    systemctl enable osmates-agent.service\n"))
        #expect(systemd[0].contains("systemctl enable osmates-rosetta.service\n"))
        #expect(!systemd[1].contains("rosetta"), "OpenRC guests register when the agent connects")
        #expect(!seed.userData.contains("osmates-rosetta.service\"\n"), "no unit in write_files")
    }

    // useradd only warns about a missing shell, which sshd refuses; Alpine's doas reads /etc/doas.d.
    @Test func installScriptRepairsTheShellAndAddsADoasRule() {
        let script = CloudInitSeed.installScript(user: "dat")
        #expect(script.contains(#"if [ ! -x "$shell" ] && command -v usermod > /dev/null; then"#))
        #expect(script.contains(#"usermod -s /bin/sh "$user""#))
        #expect(script.contains(#"'!' | '!!' | '!*')"#) && script.contains(#"usermod -p '*' "$user""#))
        #expect(script.contains("printf '%s\\n' \"$rule\" > /etc/doas.d/osmates.conf"))
        #expect(script.contains("chmod 0400 /etc/doas.d/osmates.conf"))
        #expect(script.contains("printf '%s\\n' \"$rule\" >> /etc/doas.conf"))
        #expect(CloudInitSeed.installScript(user: "a'b").contains(#"user='a'\''b'"#))
    }

    @Test(.timeLimit(.minutes(1)))
    func installScriptIsValidShell() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appending(path: "osmates-install")
        try Data(CloudInitSeed.installScript(user: "dat").utf8).write(to: script)
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-n", script.path]
        try shell.run()
        shell.waitUntilExit()
        #expect(shell.terminationStatus == 0)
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
                  - name: "dat"

                """))
        #expect(ours.contains("/var/lib/cloud/scripts/per-boot/osmates-agent"))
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

    // ADR-0073: grubby puts the consoles in place of the image's; the grub.d settings take the image's out and add
    // them last. tty0 stays /dev/console.
    @Test func logsTheKernelConsoleFromTheSecondBoot() {
        let script = CloudInitSeed.consoleScript
        #expect(script.hasPrefix("#!/bin/sh\n"))
        #expect(script.contains(#"grubby --update-kernel=ALL --args="console=hvc0 console=tty0""#))
        #expect(
            script.contains(
                "    cat > /etc/default/grub.d/90-osmates-console.cfg << 'EOF'\n"
                    + "\(CloudInitSeed.consoleGrubSettings)EOF\n    update-grub\n"))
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

    // grub-mkconfig sources the settings after the image's: Ubuntu 26.04 keeps console=tty1 console=ttyAMA0, and a
    // console=tty1 left on the line would take the VT from tty0; Debian 13 has none.
    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            ("", "console=tty1 console=ttyAMA0"), ("", ""), ("console=ttyS0,115200 consoleblank=0", "quiet"),
        ])
    func grubTakesOutTheImagesConsoles(linux: String, linuxDefault: String) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-grub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = folder.appending(path: "90-osmates-console.cfg")
        try Data(CloudInitSeed.consoleGrubSettings.utf8).write(to: settings)
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = [
            "-ec",
            #"GRUB_CMDLINE_LINUX="$1" GRUB_CMDLINE_LINUX_DEFAULT="$2"; . "$3"; echo "$GRUB_CMDLINE_LINUX $GRUB_CMDLINE_LINUX_DEFAULT""#,
            "sh", linux, linuxDefault, settings.path,
        ]
        let output = Pipe()
        shell.standardOutput = output
        try shell.run()
        let line = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        shell.waitUntilExit()
        #expect(shell.terminationStatus == 0)
        let arguments = line.split(whereSeparator: \.isWhitespace)
        #expect(arguments.filter { $0.hasPrefix("console=") } == ["console=hvc0", "console=tty0"], "\(line)")
        #expect(
            arguments.filter { !$0.hasPrefix("console=") }
                == "\(linux) \(linuxDefault)".split(separator: " ").filter { !$0.hasPrefix("console=") })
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
