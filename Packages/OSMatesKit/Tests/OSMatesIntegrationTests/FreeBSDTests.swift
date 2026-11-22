import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

// FreeBSD 15.1 from the catalog on the engine: nuageinit makes the account from the seed at the first boot, and the
// machine has no guest agent, so the test signs in with ssh and its own key (ADR-0207).
extension IntegrationTests {
    @Suite(.serialized) struct FreeBSDOnTheEngine {
        let environment = IntegrationEnvironment.current
        static let library = URL.applicationSupportDirectory.appending(
            path: "OSMates/Machines", directoryHint: .isDirectory)
        static let ssh = URL(filePath: "/usr/bin/ssh")

        @Test(.timeLimit(.minutes(45)))
        func createsSignsInAndStops() async throws {
            let environment = try #require(environment)
            let folder = FileManager.default.temporaryDirectory.appending(
                path: "osmates-freebsd-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let key = folder.appending(path: "key")
            try environment.run(URL(filePath: "/usr/bin/ssh-keygen"), "-q", "-t", "ed25519", "-N", "", "-f", key.path)

            let name = "it-freebsd-\(UUID().uuidString.prefix(6).lowercased())"
            let machine = try PublishedJSON.decoder().decode(
                MachineDetails.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--image", GuestImage.freeBSDID, "--memory", "2G",
                        "--disk", "16G", "--user", "osmates", "--ssh-key", key.path + ".pub", "--json",
                        timeout: .seconds(2700)
                    ).utf8))
            defer { environment.remove(name) }
            #expect(machine.operatingSystem == .freeBSD && machine.engine == .hypervisor)
            let bundle = MachineBundle(library: Self.library, id: machine.id)
            for file in [bundle.firmwareCode, bundle.variableStore, bundle.seed, bundle.rootDisk] {
                #expect(FileManager.default.fileExists(atPath: file.path), "missing \(file.lastPathComponent)")
            }

            try environment.run(environment.cli, "vm", "start", name)
            // The console, read while the machine exists, of a run that ends early or whose sign-in fails.
            var kept = false
            func keepConsole() {
                guard !kept else { return }
                kept = true
                let console = (try? Self.console(of: name, in: environment)) ?? "the console was not read"
                Attachment.record(console, named: "\(name)-console.txt")
            }
            var stopped = false
            defer {
                if !stopped { keepConsole() }
            }
            // The first boot may upgrade the base packages and restart once; the last lease is the one sshd serves.
            var address: String?
            let reachedLogin = try await environment.eventually(timeout: .seconds(1500), every: .seconds(10)) {
                let console = try Self.console(of: name, in: environment)
                address = Self.lastLease(in: console)
                return address != nil && console.contains("\nlogin:")
            }
            if !reachedLogin { keepConsole() }
            #expect(reachedLogin, "\(name) reached no login prompt")
            let host = try #require(address, "the console shows no DHCP lease")
            func signedIn(_ command: String) throws -> IntegrationEnvironment.Finished {
                try IntegrationEnvironment.finished(
                    Self.ssh,
                    [
                        "-i", key.path, "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no", "-o",
                        "UserKnownHostsFile=/dev/null", "-o", "ConnectTimeout=10", "osmates@\(host)", command,
                    ], timeout: .seconds(60))
            }
            var system = ""
            let signsIn = try await environment.eventually(timeout: .seconds(600), every: .seconds(10)) {
                let ran = try signedIn("uname -sr")
                system = ran.output
                return ran.worked
            }
            if !signsIn { keepConsole() }
            #expect(signsIn, "ssh with the person's key: \(system)")
            #expect(system.hasPrefix("FreeBSD 15.1-RELEASE"), "\(system)")
            #expect(try signedIn("id -Gn").output.split(separator: " ").contains("wheel"))
            #expect(try signedIn("su -m root -c 'id -u'").output.trimmingCharacters(in: .whitespacesAndNewlines) == "0")
            #expect(try signedIn("hostname").output.trimmingCharacters(in: .whitespacesAndNewlines) == name)
            #expect(try signedIn("ifconfig -l").output.contains("vtnet0"))
            // growfs filled the 16 GiB disk at the first boot.
            let blocks = try signedIn("df -k / | tail -1 | awk '{print $2}'").output
            #expect(
                (Int(blocks.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 12 << 20, "/ has \(blocks) KiB")
            #expect(try signedIn("grep -c freebsd: /etc/passwd").output.hasPrefix("0"), "no default account")

            let refusal = try IntegrationEnvironment.finished(environment.cli, ["ssh", name, "--", "true"])
            #expect(!refusal.worked && (refusal.errors + refusal.output).contains("runs FreeBSD"))
            let exec = try IntegrationEnvironment.finished(environment.cli, ["vm", "exec", name, "--", "true"])
            #expect(!exec.worked && exec.took < .seconds(30), "\(exec.errors)")
            #expect(exec.errors.contains("without OSMates' guest agent"), "\(exec.errors)")

            // Shut Down presses the power button, which acpi_button turns into a shutdown.
            try await environment.stopsAndWaits(name)
            stopped = true
            try environment.run(environment.cli, "vm", "delete", name)
        }

        static func console(of name: String, in environment: IntegrationEnvironment) throws -> String {
            try environment.run(
                environment.cli, "vm", "logs", name, "--source", "console", "--bytes",
                "\(VirtualMachineSupervisor.maximumLog)")
        }

        // dhclient(8) prints "bound to <address> -- renewal in <seconds> seconds."
        static func lastLease(in console: String) -> String? {
            console.components(separatedBy: "bound to ").dropFirst().last.flatMap { rest in
                rest.split(separator: " ").first.map(String.init)
            }.flatMap { IPv4Address($0)?.description }
        }
    }
}
