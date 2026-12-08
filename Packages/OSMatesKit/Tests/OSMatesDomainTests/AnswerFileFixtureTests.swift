import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// OSMATES_WRITE_ANSWER_FIXTURES=1 rewrites Fixtures/Answers; read every changed line before committing them.
@Suite struct AnswerFileFixtureTests {
    struct Generated: Sendable, CustomTestStringConvertible {
        var name: String
        var text: String

        init(_ name: String, _ text: String) {
            self.name = name
            self.text = text
        }

        var testDescription: String { name }
    }

    static let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/Answers")
    static let writes = ProcessInfo.processInfo.environment["OSMATES_WRITE_ANSWER_FIXTURES"] == "1"

    static let seed = CloudInitSeed(
        instanceID: "6f9619ff-8b86-d011-b42d-00c04fc964ff", hostname: "dev", user: "me",
        authorizedKeys: ["ssh-ed25519 AAAAC3Nza me@mac"], macAddress: MACAddress("02:05:a7:de:00:01")!,
        nameservers: [IPv4Address("192.168.50.1")!])
    static let installer = AutoinstallAnswersTests.seed
    static let omarchy = OmarchyAnswers(
        hostname: "arch", user: "me", uid: 501, authorizedKeys: ["ssh-ed25519 AAAAC3Nza me@mac"], diskSize: 64 << 30,
        rootPasswordHash: "$6$saltstring$root", userPasswordHash: "$6$saltstring$user")

    static func seed(_ change: (inout CloudInitSeed) -> Void) -> CloudInitSeed {
        var seed = seed
        change(&seed)
        return seed
    }

    static let files: [Generated] = {
        let server = KickstartAnswers(seed: installer)
        let workstation = KickstartAnswers(seed: installer, product: .fedoraWorkstation)
        let centOS = KickstartAnswers(seed: installer, product: .centOSStream)
        let agama = AgamaAnswers(seed: installer)
        let nuageinit = NuageinitSeed(
            instanceID: "6f9619ff-8b86-d011-b42d-00c04fc964ff", hostname: "bsd", user: "me",
            authorizedKeys: ["ssh-ed25519 AAAAC3Nza me@mac", "ssh-ed25519 AAAAC3Nzb work"],
            nameservers: [IPv4Address("192.168.50.1")!, IPv4Address("1.1.1.1")!])
        return [
            Generated("cloud-init/user-data", seed.userData),
            Generated("cloud-init/user-data-uid", seed { $0.uid = 501 }.userData),
            Generated("cloud-init/user-data-xfce", seed { $0.desktop = .xfce }.userData),
            Generated("cloud-init/user-data-gnome", seed { $0.desktop = .gnome }.userData),
            Generated("cloud-init/network-config", seed.networkConfig),
            Generated("cloud-init/osmates-install", CloudInitSeed.installScript(user: "me")),
            Generated("cloud-init/osmates-install-without-account", CloudInitSeed.installScript(user: nil)),
            Generated("cloud-init/osmates-console", CloudInitSeed.consoleScript),
            Generated("cloud-init/osmates-agent.openrc", CloudInitSeed.openRCScript),
            Generated("desktop/xfce-setup", LinuxDesktop.xfce.setUpScript),
            Generated("desktop/gnome-setup", LinuxDesktop.gnome.setUpScript),
            Generated("desktop/osmates-desktop-setup.service", LinuxDesktop.setUpUnit),
            Generated("desktop/desktop-session", LinuxDesktop.sessionScript),
            Generated("autoinstall/user-data", AutoinstallAnswers(seed: installer).files["user-data"] ?? ""),
            Generated("autoinstall/osmates-setup", AutoinstallAnswers.setUpScript),
            Generated("autoinstall/finish", AutoinstallAnswers.finishScript),
            Generated("kickstart/ks.cfg", server.kickstart),
            Generated("kickstart/ks-workstation.cfg", workstation.kickstart),
            Generated("kickstart/ks-centos-stream.cfg", centOS.kickstart),
            Generated("kickstart/osmates-setup", server.setUpScript),
            Generated("kickstart/osmates-setup-workstation", workstation.setUpScript),
            Generated("kickstart/finish", KickstartAnswers.finishScript),
            Generated("agama/autoinst.json", agama.profile),
            Generated("agama/osmates-setup", agama.setUpScript),
            Generated("omarchy/osmates-setup", omarchy.setUpScript),
            Generated("nuageinit/user-data", nuageinit.userData),
        ]
    }()

    @Test(arguments: files) func isWhatItsGeneratorWrites(_ generated: Generated) throws {
        let file = Self.folder.appending(path: generated.name)
        if Self.writes {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(generated.text.utf8).write(to: file)
        }
        #expect(
            try String(contentsOf: file, encoding: .utf8) == generated.text,
            "\(generated.name) is not what its generator writes")
    }

    // dash is the /bin/sh of Debian and Ubuntu guests, and refuses what only bash reads.
    static let scripts: [Generated] = {
        var withoutUID = omarchy
        withoutUID.uid = nil
        let desktops = [LinuxDesktop.xfce, .gnome].flatMap { desktop in
            desktop.files(user: "me").filter { $0.permissions == "0755" }.map {
                Generated("\(desktop.id) \($0.path)", $0.content)
            }
        }
        return [
            Generated("cloud-init install", CloudInitSeed.installScript(user: "me")),
            Generated("cloud-init install without an account", CloudInitSeed.installScript(user: nil)),
            Generated("cloud-init console", CloudInitSeed.consoleScript),
            Generated("installer error command", InstallerAnswers.errorCommand),
            Generated("installer set-up command", InstallerAnswers.setUpCommand),
            Generated("autoinstall set-up", AutoinstallAnswers.setUpScript),
            Generated("autoinstall finish", AutoinstallAnswers.finishScript),
            Generated("kickstart set-up", KickstartAnswers(seed: installer).setUpScript),
            Generated(
                "kickstart workstation set-up",
                KickstartAnswers(seed: installer, product: .fedoraWorkstation).setUpScript),
            Generated("kickstart finish", KickstartAnswers.finishScript),
            Generated("kickstart post", KickstartAnswers.setUpCommand),
            Generated("agama set-up", AgamaAnswers(seed: installer).setUpScript),
            Generated("agama post", AgamaAnswers.setUpCommand),
            Generated("agama pre", AgamaAnswers.profileWatchStart),
            Generated("agama watch", AgamaAnswers.profileWatch),
            Generated("omarchy set-up", omarchy.setUpScript),
            Generated("omarchy set-up without the Mac's user ID", withoutUID.setUpScript),
        ] + desktops
    }()

    @Test(arguments: scripts, ["/bin/sh", "/bin/dash"])
    func isValidShell(_ script: Generated, shell: String) async throws {
        #expect(try await HostTool.run(shell, ["-n", "-c", script.text]).status == 0)
    }
}
