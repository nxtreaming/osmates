import Foundation
import Testing

@testable import OSMatesDomain

// The CIDATA drive Omarchy's ISO installs from with no questions, and OSMates' set-up beside it (ADR-0156).
@Suite struct InstallerAnswersTests {
    let answers = OmarchyAnswers(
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
        #expect(InstallerAnswers.omarchy(answers).volumeName == "cidata")
        #expect(InstallerAnswers.agentFileName == "osmates-agent")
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
        let signIn = OmarchyAnswers.signIn(hostname: "arch", rootPassword: "pw")
        #expect(signIn == ConsoleSignIn(prompt: "arch login:", user: "root", password: "pw", command: signIn.command))
        #expect(
            signIn.command
                == #"d=$(findfs LABEL=cidata 2>/dev/null || findfs LABEL=CIDATA) && mkdir -p /run/osmates && mount -o ro "$d" /run/osmates && sh /run/osmates/osmates-setup"#
        )
        #expect(throws: Never.self) { try signIn.validate() }
    }

    @Test func newPasswordsAreLongAndDiffer() {
        let one = OmarchyAnswers.newPassword()
        #expect(one.count == 32 && one.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) })
        #expect(one != OmarchyAnswers.newPassword())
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

    // The steps in order: the agent, the account, the sign-in and SDDM's hang-up, the lock screen and sleep, sshd and
    // sudo, then the passwords.
    @Test func setUpTakesItsStepsInOrder() throws {
        let script = answers.setUpScript
        let steps = [
            "[ ! -d /run/archiso ] || fail live 1", #"sh "$here/osmates-install""#, #"usermod -u "$uid" "$user""#,
            #"usermod -a -G render "$user""#, "Session=%s", "osmates-hangup.conf", "touch \"$stay\"",
            OmarchyAnswers.shellSettingsProgram,
            OmarchyAnswers.lockKeyOff, OmarchyAnswers.lockRowOff, "omarchy-sleep-disabled.conf",
            "systemctl mask sleep.target",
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
        // SDDM signs the account in again after a sign-out, as the account has no password to sign in with.
        #expect(
            script.contains(
                #"printf '[Autologin]\nUser=%s\nSession=%s\nRelogin=true\n\n[Wayland]\nSessionCommand=%s\n' \"#
                    + "\n" + #"        "$user" "$session" "$session_command" > "$autologin"; }"#))
        #expect(script.contains("session_command=/usr/local/lib/osmates/wayland-session\n"))
        #expect(
            script.contains(
                "cat > \"$session_command\" << 'EOF' || fail session $?\n\(OmarchyAnswers.sessionCommand())EOF\n"))
        #expect(script.contains("stay=\"$home/.local/state/omarchy/indicators/stay-awake\""))
        #expect(script.contains(#"as_user touch "$stay""#) && script.contains(#"runuser -u "$user" -- "$@""#))
        #expect(script.contains("sudoers=/etc/sudoers.d/90-osmates\n") && script.contains(#"chmod 0440 "$sudoers""#))
        #expect(
            OmarchyAnswers(
                hostname: "a", user: "a'b", diskSize: 64 << 30, rootPasswordHash: "", userPasswordHash: ""
            ).setUpScript.contains(#"user='a'\''b'"#))
    }

    // A sign-out by loginctl leaves the last session's units stopping when SDDM signs in again: the session says which
    // one starts, waits for them, and a 1 from uwsm start, SDDM's failed sign-in, reaches SDDM as 2 so that Relogin
    // goes on.
    @Test(.timeLimit(.minutes(1))) func theSessionWaitsForTheLastOneAndNeverEndsAsAFailedSignIn() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-session-\(UUID().uuidString)")
        let bin = folder.appending(path: "bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ name: String, _ body: String, in place: URL) throws {
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: place.appending(path: name))
            chmod(place.appending(path: name).path, 0o755)
        }
        let path = folder.path
        try write(
            "systemctl",
            #"""
            n=$(cat "\#(path)/calls" 2> /dev/null || echo 0); n=$((n + 1)); echo "$n" > "\#(path)/calls"
            [ "$n" -gt "${BUSY:-0}" ] || echo "graphical-session.target loaded deactivating stop Current session"
            """#, in: bin)
        try write("logger", #"shift 2; echo "$*" >> "\#(path)/journal""#, in: bin)
        try write("sleep", ":", in: bin)
        try write("sddm-session", #"echo "$*" > "\#(path)/session"; exit "$STATUS""#, in: folder)
        let command = folder.appending(path: "wayland-session")
        try Data(OmarchyAnswers.sessionCommand(running: folder.appending(path: "sddm-session").path).utf8)
            .write(to: command)

        func run(status: Int32, busy: Int) throws -> (status: Int32, journal: String) {
            try? FileManager.default.removeItem(at: folder.appending(path: "calls"))
            try? FileManager.default.removeItem(at: folder.appending(path: "journal"))
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = [command.path, "uwsm start -g -1 -e -D Hyprland hyprland.desktop"]
            process.environment = [
                "PATH": "\(bin.path):/usr/bin:/bin", "XDG_RUNTIME_DIR": path, "STATUS": "\(status)", "BUSY": "\(busy)",
                "XDG_SESSION_ID": "4", "XDG_VTNR": "2",
            ]
            try process.run()
            process.waitUntilExit()
            let journal = (try? String(contentsOf: folder.appending(path: "journal"), encoding: .utf8)) ?? ""
            return (process.terminationStatus, journal)
        }

        let starts = "session 4 starts on VT 2\n"
        let refused = try run(status: 1, busy: 2)
        #expect(refused.status == 2)
        #expect(refused.journal.hasPrefix(starts), "\(refused.journal)")
        #expect(refused.journal.contains("waited 2 s for the last session's units; left: \n"), "\(refused.journal)")
        #expect(refused.journal.hasSuffix("the session ended with status 1\n"))
        #expect(
            (try? String(contentsOf: folder.appending(path: "session"), encoding: .utf8))
                == "uwsm start -g -1 -e -D Hyprland hyprland.desktop\n")
        let ended = try run(status: 0, busy: 0)
        #expect(ended.status == 0 && ended.journal == starts + "the session ended with status 0\n")
        #expect(try run(status: 3, busy: 0).status == 3)
        let stuck = try run(status: 0, busy: 100)
        #expect(
            stuck.journal.hasPrefix(
                starts + "waited 30 s for the last session's units; left: graphical-session.target \n"))
    }

    // logind's SIGHUP after its SIGTERM killed sddm-helper, whose death SDDM read as a failed sign-in. SDDM starts with
    // SIGHUP ignored, which a helper it starts keeps through exec.
    @Test(.timeLimit(.minutes(1))) func sddmsHelpersOutliveTheHangUpOfAnEndedSession() throws {
        let script = answers.setUpScript
        #expect(script.contains("hang_up=/etc/systemd/system/sddm.service.d/osmates-hangup.conf\n"))
        #expect(script.contains("printf '%s' '\(OmarchyAnswers.sddmHangUp)' > \"$hang_up\"; } || fail hangup 1"))
        #expect(script.contains("[ -x /usr/bin/sddm ] && [ -x /usr/bin/nohup ]"))
        let lines = OmarchyAnswers.sddmHangUp.split(separator: "\n").map(String.init)
        #expect(lines == ["[Service]", "ExecStart=", "ExecStart=/usr/bin/nohup /usr/bin/sddm"])

        // SDDM's place: a program that starts a helper, which a hang-up reaches as logind sends it.
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-hangup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let daemon = folder.appending(path: "sddm")
        try Data("#!/bin/sh\n/bin/sh -c 'kill -HUP $$; echo survived'\n".utf8).write(to: daemon)
        chmod(daemon.path, 0o755)
        func start(_ command: [String]) throws -> (status: Int32, output: String) {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(filePath: command[0])
            process.arguments = Array(command.dropFirst())
            process.currentDirectoryURL = folder
            process.standardOutput = output
            try process.run()
            process.waitUntilExit()
            let read = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (process.terminationStatus, read)
        }
        let execStart = try #require(lines.last?.dropFirst("ExecStart=".count).split(separator: " ").map(String.init))
        let ignoring = try start(execStart.map { $0 == "/usr/bin/sddm" ? daemon.path : $0 })
        #expect(ignoring.status == 0 && ignoring.output == "survived\n", "\(ignoring)")
        let plain = try start([daemon.path])
        #expect(plain.output.isEmpty, "without nohup the helper ends with SIGHUP, status \(plain.status)")
    }

    // Omarchy's own switches, as its manual and shipped files have them: no lock screen, idle lock, lock key, Lock row
    // or sleep.
    @Test func setUpLeavesNothingThatLocksTheScreen() {
        let script = answers.setUpScript
        #expect(script.contains(#"as_user sh -c 'jq "$2" "$1" > "$1.new" && mv "$1.new" "$1"' sh"#))
        #expect(script.contains(#" sh "$home/.config/omarchy/shell.json" \"#))
        #expect(script.contains("'\(OmarchyAnswers.shellSettingsProgram)' > \"$console\" 2>&1 || fail lock $?"))
        #expect(script.contains(#"bindings="$home/.config/hypr/bindings.lua""#))
        #expect(script.contains(#"'printf "\n%s\n" "$2" >> "$1"' sh "$bindings" 'hl.unbind("SUPER + CTRL + L")'"#))
        #expect(script.contains(#"menu="$home/.config/omarchy/extensions/omarchy-menu.jsonc""#))
        #expect(script.contains(#"'  "system.lock": {"when": "false"},'"#))
        #expect(script.contains(#"grep -q '"system.lock"' "$menu" || fail menu 1"#))
        #expect(script.contains("sleep_off=/etc/systemd/sleep.conf.d/omarchy-sleep-disabled.conf\n"))
        #expect(
            script.contains(
                "'[Sleep]\nAllowSuspend=no\nAllowHibernation=no\nAllowSuspendThenHibernate=no\nAllowHybridSleep=no\n'"))
    }

    static let shippedSettings = """
        {
          "version": 1,
          "idle": {
            "screensaver": 150,
            "lock": 300
          },
          "bar": {
            "position": "top"
          }
        }

        """

    // The lock screen plugin goes into `disabledPlugins` once, beside what is there, and the rest of the file stays.
    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            (shippedSettings, ["omarchy.lock"]),
            (#"{"idle": {"lock": 300}, "disabledPlugins": ["omarchy.weather"]}"#, ["omarchy.weather", "omarchy.lock"]),
            (#"{"idle": {"lock": 0}, "disabledPlugins": ["omarchy.lock"]}"#, ["omarchy.lock"]),
        ])
    func theShellSettingsTurnTheLockScreenOff(_ settings: String, disabled: [String]) throws {
        let jq = Process()
        let input = Pipe()
        let output = Pipe()
        jq.executableURL = URL(filePath: "/usr/bin/jq")
        jq.arguments = [OmarchyAnswers.shellSettingsProgram]
        jq.standardInput = input
        jq.standardOutput = output
        try jq.run()
        try input.fileHandleForWriting.write(contentsOf: Data(settings.utf8))
        try input.fileHandleForWriting.close()
        let written = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        jq.waitUntilExit()
        #expect(jq.terminationStatus == 0)

        let before = try Self.object(settings)
        let after = try Self.object(written)
        #expect(after["disabledPlugins"] as? [String] == disabled)
        let idle = try #require(after["idle"] as? [String: Int])
        #expect(idle["lock"] == 0 && idle["screensaver"] == (before["idle"] as? [String: Int])?["screensaver"])
        #expect(Set(after.keys) == Set(before.keys).union(["disabledPlugins"]))
        #expect((after["bar"] as? [String: String]) == (before["bar"] as? [String: String]))
    }

    static let shippedMenu = """
        {
          // Extend the Quickshell Omarchy menu with JSONC.
          // "about": {"icon":"","label":"About","action":"omarchy-launch-or-focus-tui fastfetch"},
        }

        """

    // The row's entry goes after the opening brace of Omarchy's sample, which holds only comments, or of a file of its
    // own, and Omarchy's parser still reads the file: whole-line comments and a comma before a brace go first.
    @Test(.timeLimit(.minutes(1)), arguments: [shippedMenu, "{\n}\n"])
    func theLockRowEntryKeepsTheMenuReadable(_ menu: String) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-menu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "omarchy-menu.jsonc")
        try Data(menu.utf8).write(to: file)
        let awk = Process()
        let output = Pipe()
        awk.executableURL = URL(filePath: "/usr/bin/awk")
        awk.arguments = ["-v", "entry=\(OmarchyAnswers.lockRowOff)", OmarchyAnswers.menuEntryProgram, file.path]
        awk.standardOutput = output
        try awk.run()
        let written = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        awk.waitUntilExit()
        #expect(awk.terminationStatus == 0)

        var stripped = written
        for (pattern, template) in [(#"(?m)^\s*//[^\n]*(\n|$)"#, ""), (#",(\s*[}\]])"#, "$1")] {
            stripped = stripped.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        let entries = try Self.object(stripped)
        #expect(entries.count == 1)
        #expect((entries["system.lock"] as? [String: String]) == ["when": "false"])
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
