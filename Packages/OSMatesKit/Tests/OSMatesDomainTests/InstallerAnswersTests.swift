import Foundation
import Testing

@testable import OSMatesDomain

// The CIDATA drive Omarchy's ISO installs from with no questions, and OSMates' set-up beside it (ADR-0156).
@Suite struct InstallerAnswersTests {
    let answers = InstallerAnswers(
        hostname: "arch", user: "dat", uid: 501, authorizedKeys: ["ssh-ed25519 AAAAC3Nza dat@mac"], diskSize: 64 << 30,
        rootPasswordHash: "$6$saltstring$root", userPasswordHash: "$6$saltstring$user")

    static func object(_ text: String?) throws -> [String: Any] {
        let data = try #require(text.map { Data($0.utf8) })
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func namesTheLoadersFilesTheKeysAndTheSetUp() {
        #expect(
            Set(answers.files.keys) == [
                "user_configuration.json", "user_credentials.json", "user_encrypt_installation.txt", "authorized_keys",
                "osmates-setup", "osmates-install",
            ])
        #expect(answers.files["user_encrypt_installation.txt"] == "false\n")
        #expect(answers.files["authorized_keys"] == "ssh-ed25519 AAAAC3Nza dat@mac\n")
        #expect(answers.files["osmates-install"] == CloudInitSeed.installScript(user: "dat"))
        #expect(InstallerAnswers.volumeName == "cidata" && InstallerAnswers.agentFileName == "osmates-agent")
    }

    // Without keys the installer leaves sshd off and the firewall shut; the set-up turns sshd on for OSMates' tunnel.
    @Test func leavesTheKeysOutWhenThereAreNone() {
        var keyless = answers
        keyless.authorizedKeys = []
        #expect(keyless.files["authorized_keys"] == nil)
        #expect(keyless.setUpScript.contains("systemctl enable sshd.service"))
    }

    // The upstream fixture's layout for a 64 GiB /dev/vda, the size measured on 2026-11-09.
    @Test func configurationLaysTheDiskOutAsTheConfiguratorDoes() throws {
        let configuration = try Self.object(answers.files["user_configuration.json"])
        #expect(configuration["hostname"] as? String == "arch")
        let disk = try #require(configuration["disk_config"] as? [String: Any])
        let device = try #require((disk["device_modifications"] as? [[String: Any]])?.first)
        #expect(device["device"] as? String == "/dev/vda" && device["wipe"] as? Bool == true)
        let partitions = try #require(device["partitions"] as? [[String: Any]])
        func bytes(_ partition: [String: Any], _ key: String) -> UInt64? {
            ((partition[key] as? [String: Any])?["value"] as? NSNumber)?.uint64Value
        }
        #expect(partitions.map { $0["fs_type"] as? String } == ["fat32", "btrfs"])
        #expect(bytes(partitions[0], "start") == 1_048_576 && bytes(partitions[0], "size") == 2_147_483_648)
        #expect(bytes(partitions[1], "start") == 2_148_532_224 && bytes(partitions[1], "size") == 66_569_895_936)
        #expect(partitions[0]["mountpoint"] as? String == "/boot")
        #expect(partitions[0]["flags"] as? [String] == ["boot", "esp"])
        let subvolumes = try #require(partitions[1]["btrfs"] as? [[String: String]])
        #expect(subvolumes.map { $0["name"] } == ["@", "@home", "@log", "@pkg"])
        #expect(partitions[1]["mount_options"] as? [String] == ["compress=zstd"])
        let sizes = try #require((partitions[1]["size"] as? [String: Any])?["sector_size"] as? [String: Any])
        #expect((sizes["value"] as? NSNumber)?.intValue == 512 && sizes["unit"] as? String == "B")

        var small = answers
        small.diskSize = 32 << 30
        let smaller = try Self.object(small.files["user_configuration.json"])
        let root = try #require(
            (((smaller["disk_config"] as? [String: Any])?["device_modifications"] as? [[String: Any]])?.first?[
                "partitions"] as? [[String: Any]])?.last)
        #expect(bytes(root, "size") == (32 << 30) - 2_148_532_224 - 1_048_576)
    }

    @Test func configurationPicksTheArmBootLoaderKernelAndMirror() throws {
        let configuration = try Self.object(answers.files["user_configuration.json"])
        let install = try #require(configuration["omarchy_install"] as? [String: Any])
        #expect(install["mode"] as? String == "full_disk" && install["defer_provisioning"] as? Bool == false)
        #expect((install["boot"] as? [String: Any])?["efi_binary"] as? String == "limine_aa64.efi")
        #expect((install["storage"] as? [String: Any])?["kernel"] as? String == "linux-omarchy")
        #expect(configuration["kernels"] as? [String] == ["linux-omarchy"])
        #expect((configuration["bootloader_config"] as? [String: Any])?["bootloader"] as? String == "Limine")
        let mirror = try #require(configuration["mirror_config"] as? [String: Any])
        #expect(
            (mirror["custom_servers"] as? [[String: String]])?.first?["url"]
                == "https://arm-mirror.omarchy.org/$arch/$repo")
        #expect(
            configuration["packages"] as? [String]
                == ["base-devel", "git", "omarchy-keyring", "omarchy-settings", "omarchy", "openssh"])
        #expect(configuration["custom_commands"] as? [String] == [], "the installer runs none")
        #expect(configuration["timezone"] as? String == "UTC")
        #expect((configuration["locale_config"] as? [String: String])?["kb_layout"] == "us")
        #expect(configuration["disk_encryption"] == nil)
        #expect(configuration["version"] as? String == "3.0.9")
    }

    @Test func credentialsCarryTheHashesAndTheAccount() throws {
        let credentials = try Self.object(answers.files["user_credentials.json"])
        #expect(credentials["root_enc_password"] as? String == "$6$saltstring$root")
        let user = try #require((credentials["users"] as? [[String: Any]])?.first)
        #expect(user["username"] as? String == "dat")
        #expect(user["enc_password"] as? String == "$6$saltstring$user")
        #expect(user["sudo"] as? Bool == true && (user["groups"] as? [String])?.isEmpty == true)
        #expect(!(answers.files["user_credentials.json"] ?? "").contains("\\/"), "no escaped slashes")
    }

    @Test func noValueChangesTheDocumentsStructure() throws {
        var odd = answers
        odd.hostname = "a\",\"b\n"
        let configuration = try Self.object(odd.files["user_configuration.json"])
        #expect(configuration["hostname"] as? String == "a\",\"b\n")
    }

    @Test func signsInAtTheInstalledSystemsPromptOnly() {
        let signIn = InstallerAnswers.signIn(hostname: "arch", rootPassword: "pw")
        #expect(signIn == ConsoleSignIn(prompt: "arch login:", user: "root", password: "pw", command: signIn.command))
        #expect(
            signIn.command
                == #"d=$(findfs LABEL=cidata 2>/dev/null || findfs LABEL=CIDATA) && mkdir -p /run/osmates && mount -o ro "$d" /run/osmates && sh /run/osmates/osmates-setup"#
        )
        #expect(throws: Never.self) { try signIn.validate() }
    }

    @Test func newPasswordsAreLongAndDiffer() {
        let one = InstallerAnswers.newPassword()
        #expect(one.count == 32 && one.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) })
        #expect(one != InstallerAnswers.newPassword())
    }

    // MARK: - The set-up

    @Test(.timeLimit(.minutes(1)), arguments: [UInt32(501), nil])
    func setUpIsValidShell(_ uid: UInt32?) throws {
        var answers = answers
        answers.uid = uid
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-setup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appending(path: "osmates-setup")
        try Data(answers.setUpScript.utf8).write(to: script)
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-n", script.path]
        try shell.run()
        shell.waitUntilExit()
        #expect(shell.terminationStatus == 0)
        #expect(answers.setUpScript.contains("\nuid=\(uid.map(String.init) ?? "")\n"))
    }

    // The steps in order: the agent, the account, the sign-in, idle and sleep, sshd and sudo, then the locks.
    @Test func setUpTakesItsStepsInOrder() throws {
        let script = answers.setUpScript
        let steps = [
            "[ ! -d /run/archiso ] || fail live 1", #"sh "$here/osmates-install""#, #"usermod -u "$uid" "$user""#,
            #"usermod -a -G render "$user""#, "Session=%s", "touch \"$stay\"", "systemctl mask sleep.target",
            "systemctl enable sshd.service", "NOPASSWD: ALL", #"usermod -p '*' "$user""#, "passwd -l root",
            "touch \"$marker\"", "say \"progress 100\"", "say installed", "systemctl --no-block poweroff",
        ]
        let positions = try steps.map { try #require(script.range(of: $0), "\($0)").lowerBound }
        #expect(positions == positions.sorted())
    }

    @Test func setUpSignsTheAccountInToOmarchysSession() {
        let script = answers.setUpScript
        #expect(script.contains("user='dat'\n") && script.contains("autologin=/etc/sddm.conf.d/autologin.conf\n"))
        #expect(script.contains("/usr/local/share/wayland-sessions/omarchy.desktop"))
        #expect(script.contains(#"printf '[Autologin]\nUser=%s\nSession=%s\n' "$user" "$session" > "$autologin""#))
        #expect(script.contains("stay=\"$home/.local/state/omarchy/indicators/stay-awake\""))
        #expect(script.contains(#"runuser -u "$user" -- touch "$stay""#))
        #expect(script.contains("sudoers=/etc/sudoers.d/90-osmates\n") && script.contains(#"chmod 0440 "$sudoers""#))
        #expect(
            InstallerAnswers(
                hostname: "a", user: "a'b", diskSize: 64 << 30, rootPasswordHash: "", userPasswordHash: ""
            ).setUpScript.contains(#"user='a'\''b'"#))
    }

    // The desktop's console protocol, so the supervisor reads it as it reads Debian's (ADR-0136).
    @Test func setUpReportsOnTheConsole() {
        let script = answers.setUpScript
        #expect(script.hasPrefix("#!/bin/sh\nset -u\nconsole=/dev/hvc0\n"))
        #expect(script.contains("printf '\\nOSMATES-DESKTOP %s\\n' \"$*\" > \"$console\""))
        #expect(script.contains("say \"failed $1: exit $2\""))
        for progress in [50, 70, 80, 90, 100] {
            #expect(script.contains("say \"progress \(progress)\"\n"))
        }
        #expect(script.contains("marker=/var/lib/osmates/desktop-installed\n"))
    }

    @Test func noSecretIsOnTheSetUp() {
        #expect(!answers.setUpScript.contains("$6$"))
        #expect(!InstallerAnswers.setUpCommand.contains("$6$"))
    }
}
