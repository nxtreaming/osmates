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

    @Test func namesTheThreeNoCloudFiles() {
        #expect(Set(seed.files.keys) == ["meta-data", "user-data", "network-config"])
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

    @Test func userDataInstallsTheAgent() {
        let files = seed.userData.components(separatedBy: "write_files:\n")[1]
        let expected = """
              - path: "/etc/systemd/system/osmates-agent.service"
                permissions: "0644"
                content: \(YAML.render(.string(CloudInitSeed.agentUnit)))\
              - path: "/var/lib/cloud/scripts/per-boot/osmates-agent"
                permissions: "0755"
                content: \(YAML.render(.string(CloudInitSeed.agentInstallScript)))\
              - path: "/var/lib/cloud/scripts/per-instance/osmates-console"
                permissions: "0755"
                content: \(YAML.render(.string(CloudInitSeed.consoleScript)))
            """
        #expect(files == expected)
        #expect(CloudInitSeed.agentUnit.contains("ExecStart=/usr/local/bin/osmates-agent\n"))
        #expect(CloudInitSeed.agentInstallScript.contains("$mount_point/osmates-agent"))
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
