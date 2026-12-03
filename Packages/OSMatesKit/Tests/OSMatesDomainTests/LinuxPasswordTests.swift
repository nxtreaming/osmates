import Foundation
import Testing

@testable import OSMatesDomain

// A Linux account's password reaches the guest as its SHA-512-crypt hash, in each installer's own way; the setup media
// never holds the password, SSH keeps to keys, and a server without one is set up as before (ADR-0215).
@Suite struct LinuxPasswordTests {
    static let password = "correct horse battery"
    static let hash = LinuxPassword.crypt(password)
    static let seed = AutoinstallAnswersTests.seed

    static func given(_ password: LinuxPassword?, adminGroup: String? = nil) -> CloudInitSeed {
        var seed = seed
        seed.password = password
        seed.adminGroup = adminGroup
        return seed
    }

    // Every file of a disc, with the base64 body of each MIME part decoded, so that no encoding hides the password.
    static func texts(_ files: [String: String]) -> [String] {
        let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")
        return files.values.flatMap { text -> [String] in
            let parts = text.components(separatedBy: "\n\n").compactMap { block in
                let body = block.split(separator: "\n").prefix { !$0.isEmpty && $0.allSatisfy(alphabet.contains) }
                return Data(base64Encoded: body.joined()).flatMap { String(data: $0, encoding: .utf8) }
            }
            return [text] + parts
        }
    }

    static func keepsThePasswordOut(_ files: [String: String]) {
        for text in texts(files) {
            #expect(!text.contains(password))
            #expect(!text.contains(Data(password.utf8).base64EncodedString()))
        }
    }

    // The SHA-crypt specification's vector for a number of rounds, which names them in the hash.
    @Test func hashesAtTheRoundsItIsGiven() {
        #expect(
            SHA512Crypt.hash("Hello world!", salt: "saltstringsaltstring", rounds: 10000)
                == "$6$rounds=10000$saltstringsaltst$OW1/O6BYHV6BcXZu8QVeXbDWra3Oeqh0sbHbbMCVNSnCM/UrjmM0Dp8vOuZeHBy/"
                + "YTBmSK6H9qs/y3RnOaw5v.")
    }

    @Test func anAccountsHashHasTheRoundsCloudInitDocuments() {
        let fields = Self.hash.split(separator: "$")
        #expect(fields.count == 4 && fields[0] == "6" && fields[1] == "rounds=500000", "\(Self.hash)")
        #expect(fields[2].count == SHA512Crypt.saltLength && fields[3].count == 86)
        #expect(SHA512Crypt.hash(Self.password, salt: String(fields[2]), rounds: LinuxPassword.rounds) == Self.hash)
        #expect(LinuxPassword.crypt(Self.password) != Self.hash, "a new salt each time")
        #expect(LinuxPassword.hash(Self.hash).cryptHash == Self.hash && LinuxPassword.kept.cryptHash == nil)
    }

    // MARK: - cloud-init

    @Test func aCloudImagesSeedCarriesTheHashUnlockedWithTheAdminGroup() throws {
        let seed = Self.given(.hash(Self.hash), adminGroup: "sudo")
        let users = try #require(seed.userData.range(of: "\nusers:\n"))
        let expected = """
            users:
              - name: "me"
                shell: "/bin/bash"
                sudo: "ALL=(ALL) NOPASSWD:ALL"
                lock_passwd: false
                hashed_passwd: "\(Self.hash)"
                groups: ["sudo"]
                uid: 501
                ssh_authorized_keys: ["ssh-ed25519 AAAA me@mac"]
            write_files:

            """
        #expect(seed.userData[users.upperBound...].hasPrefix(expected.dropFirst("users:\n".count)))
        Self.keepsThePasswordOut(seed.files)
    }

    // The person's part comes first, and OSMates' part, in base64, still carries only the hash.
    @Test func withThePersonsUserDataTheHashIsInOSMatesPart() throws {
        var seed = Self.given(.hash(Self.hash), adminGroup: "wheel")
        seed.personsUserData = try GuestUserData(content: Data("#cloud-config\npackages: [htop]\n".utf8))
        let parts = Self.texts(["user-data": seed.userData])
        let osmates = try #require(parts.first { $0.contains("merge_how") })
        #expect(osmates.contains("    hashed_passwd: \"\(Self.hash)\"\n    groups: [\"wheel\"]\n"))
        Self.keepsThePasswordOut(seed.files)
    }

    // A seed written again, or a clone's, leaves the password the guest has unlocked and carries no hash.
    @Test func aLaterSeedKeepsThePasswordWithoutItsHash() {
        let seed = Self.given(.kept, adminGroup: "sudo")
        #expect(seed.userData.contains("    lock_passwd: false\n    groups: [\"sudo\"]\n    uid: 501\n"))
        #expect(!seed.userData.contains("hashed_passwd") && !seed.userData.contains("$6$"))
    }

    // Today's account, word for word: locked, no group of OSMates' choice, and SSH as the image has it.
    @Test func withoutAPasswordTheAccountIsAsBefore() {
        let seed = Self.given(nil, adminGroup: "sudo")
        #expect(seed.userData.contains("    lock_passwd: true\n    uid: 501\n"))
        #expect(!seed.userData.contains("hashed_passwd") && !seed.userData.contains("groups:"))
        #expect(!seed.userData.contains("ssh_pwauth"))
        #expect(seed.userData == Self.seed.userData)
    }

    // A disk image's sshd may take a password, so its seed turns cloud-init's ssh_pwauth off; a catalog image keeps its
    // own setting, and a seed without a password has the key nowhere.
    @Test func aDiskImagesSeedWithAPasswordTurnsSSHPasswordsOff() throws {
        var seed = Self.given(.hash(Self.hash))
        seed.refusesSSHPasswords = true
        #expect(seed.userData.contains("\nssh_pwauth: false\n"))
        seed.password = .kept
        #expect(seed.userData.contains("\nssh_pwauth: false\n"))
        seed.personsUserData = try GuestUserData(content: Data("#cloud-config\npackages: [htop]\n".utf8))
        let osmates = try #require(Self.texts(["user-data": seed.userData]).first { $0.contains("merge_how") })
        #expect(osmates.contains("\nssh_pwauth: false\n"))

        var plain = Self.given(nil)
        plain.refusesSSHPasswords = true
        #expect(Self.texts(plain.files).allSatisfy { !$0.contains("ssh_pwauth") })
        #expect(!Self.given(.hash(Self.hash), adminGroup: "sudo").userData.contains("ssh_pwauth"))
    }

    @Test func anImageOfAnUnknownSystemGetsNoGroup() {
        let seed = Self.given(.hash(Self.hash))
        #expect(seed.userData.contains("    hashed_passwd: \"\(Self.hash)\"\n    uid: 501\n"))
        #expect(!seed.userData.contains("groups:"))
    }

    // MARK: - Ubuntu's autoinstall

    @Test func autoinstallGivesTheInstalledSystemTheHash() throws {
        let answers = AutoinstallAnswers(seed: Self.given(.hash(Self.hash), adminGroup: "sudo"))
        let userData = try #require(answers.files["user-data"])
        #expect(userData.contains("        lock_passwd: false\n        hashed_passwd: \"\(Self.hash)\"\n"))
        #expect(userData.contains("        groups: [\"sudo\"]\n"))
        #expect(userData.contains("    allow-pw: false\n"), "SSH keeps to keys")
        #expect(!userData.contains("identity:"))
        Self.keepsThePasswordOut(answers.files)
        let plain = try #require(AutoinstallAnswers(seed: Self.seed).files["user-data"])
        #expect(plain.contains("        lock_passwd: true\n") && !plain.contains("hashed_passwd"))
        #expect(plain.contains("    allow-pw: false\n"))
    }

    // MARK: - Anaconda's kickstart

    @Test func theKickstartGivesTheAccountTheHashAndWheel() throws {
        let answers = KickstartAnswers(seed: Self.given(.hash(Self.hash), adminGroup: "wheel"))
        let kickstart = try #require(answers.files["ks.cfg"])
        #expect(
            kickstart.contains(
                "\nuser --name='me' --uid=501 --shell=/bin/bash --groups='wheel' --iscrypted --password='\(Self.hash)'\n"
            ))
        #expect(kickstart.contains("\nrootpw --lock\n"))
        #expect(answers.setUpScript.contains(InstallerAnswers.sshdSetUp))
        #expect(answers.setUpScript.contains(#"restorecon -F "$sshd_settings""#))
        Self.keepsThePasswordOut(answers.files)
        let plain = KickstartAnswers(seed: Self.seed)
        #expect(try #require(plain.files["ks.cfg"]).contains("\nuser --name='me' --uid=501 --shell=/bin/bash --lock\n"))
        #expect(!plain.setUpScript.contains("sshd_settings"))
    }

    @Test func theSSHSettingsKeepSSHToKeys() {
        #expect(LinuxPassword.sshdSettingsPath == "/etc/ssh/sshd_config.d/10-osmates.conf")
        #expect(LinuxPassword.sshdSettings == "PasswordAuthentication no\nKbdInteractiveAuthentication no\n")
        #expect(InstallerAnswers.sshdSetUp.contains(#"> "$target$sshd_settings"; } || fail ssh $?"#))
    }

    // MARK: - Agama

    @Test func agamasProfileTakesTheHashAsHashed() throws {
        let answers = AgamaAnswers(seed: Self.given(.hash(Self.hash)))
        let profile = try JSONSerialization.jsonObject(with: Data(answers.profile.utf8)) as? [String: Any]
        let user = try #require(profile?["user"] as? [String: Any])
        #expect(user["password"] as? String == Self.hash && user["hashedPassword"] as? Bool == true)
        #expect(answers.setUpScript.contains(InstallerAnswers.sshdSetUp))
        Self.keepsThePasswordOut(answers.files)
        let plain = try JSONSerialization.jsonObject(with: Data(AgamaAnswers(seed: Self.seed).profile.utf8))
        #expect(((plain as? [String: Any])?["user"] as? [String: Any])?["password"] as? String == "!")
        #expect(!AgamaAnswers(seed: Self.seed).setUpScript.contains(InstallerAnswers.sshdSetUp))
    }

    // MARK: - Omarchy

    // The person's hash is the account's; root's random one stays the console sign-in's, which the set-up locks.
    @Test func omarchysCredentialsTakeThePersonsHash() throws {
        let answers = OmarchyAnswers(
            hostname: "om", user: "me", diskSize: 64 << 30, rootPasswordHash: "$6$root$x", userPasswordHash: Self.hash)
        let credentials = try JSONSerialization.jsonObject(with: Data(answers.credentials.utf8)) as? [String: Any]
        let user = try #require((credentials?["users"] as? [[String: Any]])?.first)
        #expect(user["enc_password"] as? String == Self.hash && user["sudo"] as? Bool == true)
        #expect(credentials?["root_enc_password"] as? String == "$6$root$x")
        Self.keepsThePasswordOut(answers.files)
    }

    // The lock screen is Omarchy's own, nothing locks or sleeps by itself, and SSH keeps to keys.
    @Test func omarchysSetUpLeavesTheLockScreenOn() {
        let script = OmarchyAnswers(
            hostname: "om", user: "me", diskSize: 64 << 30, rootPasswordHash: "$6$root$x", userPasswordHash: Self.hash
        ).setUpScript
        #expect(!script.contains("disabledPlugins") && !script.contains("hl.unbind") && !script.contains("system.lock"))
        #expect(!script.contains("usermod -p"), "the account keeps its password")
        #expect(script.contains("passwd -l root"))
        #expect(
            script.contains(OmarchyAnswers.stayAwakePath) && OmarchyAnswers.shellSettingsProgram == ".idle.lock = 0")
        #expect(script.contains("\ntarget=\n" + InstallerAnswers.sshdSetUp))
        #expect(script.contains(OmarchyAnswers.sleepOffPath))
    }

    // MARK: - SSH

    static var setUpsWithAPassword: [(String, [String: String])] {
        var withUserData = given(.hash(hash), adminGroup: "wheel")
        withUserData.personsUserData = try? GuestUserData(content: Data("#cloud-config\npackages: [htop]\n".utf8))
        var desktop = given(.hash(hash), adminGroup: "sudo")
        desktop.desktop = .xfce
        let seed = given(.hash(hash), adminGroup: "wheel")
        var diskImage = given(.hash(hash))
        diskImage.refusesSSHPasswords = true
        return [
            ("cloud image", given(.hash(hash), adminGroup: "sudo").files),
            ("disk image", diskImage.files),
            ("cloud image with the person's user-data", withUserData.files),
            ("seed written again", given(.kept, adminGroup: "sudo").files),
            ("Debian desktop", desktop.files),
            ("Ubuntu Server", AutoinstallAnswers(seed: given(.hash(hash), adminGroup: "sudo")).files),
            ("Fedora Server", KickstartAnswers(seed: seed).files),
            ("Fedora Workstation", KickstartAnswers(seed: seed, product: .fedoraWorkstation).files),
            ("CentOS Stream", KickstartAnswers(seed: seed, product: .centOSStream).files),
            ("openSUSE", AgamaAnswers(seed: given(.hash(hash))).files),
            (
                "Omarchy",
                OmarchyAnswers(
                    hostname: "om", user: "me", diskSize: 64 << 30, rootPasswordHash: "$6$root$x",
                    userPasswordHash: hash
                ).files
            ),
        ]
    }

    // No set-up turns SSH's password logins on, in any file of its disc (ADR-0215).
    @Test(arguments: setUpsWithAPassword)
    func noSetUpLetsSSHTakeThePassword(_ setUp: String, files: [String: String]) {
        let enabling = [
            #"ssh_pwauth:\s*true"#, #"allow-pw:\s*true"#, #"PasswordAuthentication\s+yes"#,
            #"KbdInteractiveAuthentication\s+yes"#,
        ].joined(separator: "|")
        for text in Self.texts(files) {
            #expect(text.range(of: enabling, options: [.regularExpression, .caseInsensitive]) == nil, "\(setUp)")
        }
    }

    // MARK: - Requests

    @Test func aDesktopNeedsAPasswordAndAServerDoesNot() throws {
        let host = HostCapacity(
            processorCount: 10, memorySize: 32 << 30,
            virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)))
        for id in ["debian-13-desktop", "omarchy", "fedora-44-workstation-iso"] {
            let template = try #require(MachineTemplate.named(id))
            var request = MachineRequest(template: template, name: "desk")
            #expect(
                request.problems(template: template, host: host) == [
                    MachineRequestProblem(.password, .passwordRequired)
                ], "\(id)")
            request.password = Self.password
            #expect(request.problems(template: template, host: host).isEmpty, "\(id)")
        }
        for id in ["debian-13", "ubuntu-26.04", "fedora-44", "ubuntu-26.04-server-iso", "opensuse-leap-16.0-iso"] {
            let template = try #require(MachineTemplate.named(id))
            var request = MachineRequest(template: template, name: "srv")
            #expect(request.problems(template: template, host: host).isEmpty, "\(id)")
            request.password = ""
            #expect(request.problems(template: template, host: host).isEmpty, "\(id): empty is none")
        }
    }

    // OSMates types no Linux password, so any printable character goes, within what the hash covers.
    @Test func aLinuxPasswordHasNoControlCharacterAndFitsTheHash() throws {
        let host = HostCapacity(
            processorCount: 10, memorySize: 32 << 30,
            virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)))
        let template = try #require(MachineTemplate.named("debian-13"))
        var request = MachineRequest(template: template, name: "srv")
        for password in ["tab\there", "line\nbreak", "nul\u{0}", "del\u{7F}", "c1\u{85}"] {
            request.password = password
            #expect(
                request.problems(template: template, host: host) == [
                    MachineRequestProblem(.password, .passwordHasControlCharacter)
                ], "\(password.debugDescription)")
        }
        request.password = String(repeating: "é", count: 128)
        #expect(request.problems(template: template, host: host).isEmpty, "256 bytes")
        request.password = String(repeating: "é", count: 128) + "a"
        #expect(
            request.problems(template: template, host: host) == [
                MachineRequestProblem(.password, .passwordTooLong(maximum: 256))
            ])
        request.password = "Grüße, 世界 ✓"
        #expect(request.problems(template: template, host: host).isEmpty)
    }
}
