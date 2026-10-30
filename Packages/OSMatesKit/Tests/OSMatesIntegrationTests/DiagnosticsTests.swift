import Darwin
import Foundation
import OSMatesDomain
import OSMatesStorage
import Testing

// `osmates diagnostics` on a library Debian machine, one guest at a time: the worker's line and the agent's journal
// come in, a program's sudo lines and every image stay out, names are hidden and the console is escaped (ADR-0100).
extension IntegrationTests {
    @Suite(.serialized) struct Diagnostics {
        let environment = IntegrationEnvironment.current

        func machine(_ prefix: String, in environment: IntegrationEnvironment) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates",
                "--display", "1280x800")
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            return name
        }

        // The archive and the result `--json` prints.
        func collect(_ arguments: [String], in environment: IntegrationEnvironment) throws
            -> (ArchiveScan, DiagnosticsResult)
        {
            let folder = environment.workDirectory.appending(path: "diagnostics-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let output = try IntegrationEnvironment.run(
                environment.cli, ["diagnostics"] + arguments + ["--output", folder.path, "--json"])
            let result = try JSONDecoder().decode(DiagnosticsResult.self, from: Data(output.utf8))
            let scan = try ArchiveScan.scan(URL(filePath: result.fileName))
            #expect(scan.problems.isEmpty, "\(scan.problems)")
            return (scan, result)
        }

        func machineID(_ name: String, in environment: IntegrationEnvironment) throws -> VirtualMachineID {
            try #require(try environment.virtualMachines().first { $0.name == name }?.id)
        }

        @Test(.timeLimit(.minutes(15))) func collectsALinuxMachine() async throws {
            let environment = try #require(environment)
            let name = try machine("diag-linux", in: environment)
            defer { environment.remove(name) }
            let id = try machineID(name, in: environment)
            try environment.run(environment.cli, "vm", "exec", name, "--", "sudo", "true")
            let (scan, result) = try collect([name], in: environment)
            #expect(result.leftOut.allSatisfy { $0.what.contains("audit") }, "\(result.leftOut)")
            let log = try #require(scan.files["logs/osmates.log"])
            #expect(log.contains("Worker of machine-"), "the worker's check-in line")
            #expect(log.contains("(\(id)), OSMates "))
            #expect(scan.files["machines/\(id)/console.log"]?.isEmpty == false)
            let guest = try #require(scan.files["machines/\(id)/guest.log"])
            #expect(guest.contains("osmates-agent"), "\(guest.suffix(2000))")
            #expect(!guest.contains("sudo") && !guest.lowercased().contains("pam_unix"), "\(guest.suffix(2000))")
            let versions = try #require(scan.files["versions.json"])
            let macOS = try environment.run(URL(filePath: "/usr/bin/sw_vers"), "-productVersion")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let model = try environment.run(URL(filePath: "/usr/sbin/sysctl"), "-n", "hw.model")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(versions.contains("\"macOS\" : \"\(macOS)\"") && versions.contains("\"model\" : \"\(model)\""))
            let records = try environment.auditRecords(of: name)
            #expect(
                records.contains {
                    $0.op == "startProcess" && $0.detail["program"]?.string == "journalctl" && $0.by?.kind == .cli
                }, "the collection's journalctl as the person's")
        }

        @Test(.timeLimit(.minutes(15))) func leavesEveryImageOut() async throws {
            let environment = try #require(environment)
            let name = try machine("diag-image", in: environment)
            defer { environment.remove(name) }
            let id = try machineID(name, in: environment)
            try await environment.stopsAndWaits(name)
            let bundle = MachineBundle(library: FileMachineStore.defaultLibrary, id: id)
            #expect(FileManager.default.fileExists(atPath: bundle.thumbnail.path), "the bundle has its thumbnail")
            let (scan, _) = try collect([name, "--audit"], in: environment)
            #expect(scan.files.keys.allSatisfy { !$0.hasSuffix(".png") } && !scan.files.isEmpty)
        }

        @Test(.timeLimit(.minutes(15))) func hidesPersonalDetails() async throws {
            let environment = try #require(environment)
            let name = try machine("diag-names", in: environment)
            defer { environment.remove(name) }
            let (hidden, _) = try collect([name], in: environment)
            for (path, text) in hidden.files {
                #expect(!text.contains(name), "\(path) names the machine")
                #expect(!text.contains(NSHomeDirectory()), "\(path) has the home folder")
                #expect(!text.contains(" \(NSUserName()) ") && !text.contains("/\(NSUserName())/"), "\(path)")
            }
            let (kept, _) = try collect([name, "--keep-personal-details"], in: environment)
            #expect(kept.files.values.contains { $0.contains(name) })
        }

        // No guest: `--leave-out` and `--last` reach the manifest, and an existing file is refused before anything is
        // read.
        @Test(.timeLimit(.minutes(5))) func takesItsOptionsAndRefusesAnExistingFile() async throws {
            let environment = try #require(environment)
            let folder = environment.workDirectory.appending(path: "diagnostics-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let output = try IntegrationEnvironment.run(
                environment.cli,
                ["diagnostics", "--leave-out", "machines", "--last", "1h", "--output", folder.path, "--json"])
            let result = try JSONDecoder().decode(DiagnosticsResult.self, from: Data(output.utf8))
            let archive = URL(filePath: result.fileName)
            let scan = try ArchiveScan.scan(archive)
            let text = try #require(scan.files["manifest.json"])
            let manifest = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            let request = try #require(manifest["request"] as? [String: Any])
            #expect(request["parts"] as? [String] == ["logs", "reports", "panics"])
            #expect(request["windowSeconds"] as? Int == 3600)
            #expect(scan.files.keys.allSatisfy { !$0.hasPrefix("machines/") && $0 != "events.log" })

            let before = try Data(contentsOf: archive)
            let refused = try IntegrationEnvironment.finished(
                environment.cli, ["diagnostics", "--output", archive.path], timeout: .seconds(60))
            #expect(refused.status != 0 && refused.errors.contains("exists"), "\(refused.errors)")
            #expect(refused.took < .seconds(10), "refused before anything was read")
            #expect(try Data(contentsOf: archive) == before)
        }

        @Test(.timeLimit(.minutes(15))) func escapesTheConsole() async throws {
            let environment = try #require(environment)
            let name = try machine("diag-console", in: environment)
            defer { environment.remove(name) }
            let id = try machineID(name, in: environment)
            // The serial console that console.log holds: /dev/console is tty0, the framebuffer, the last console= of
            // the kernel's command line (ADR-0073).
            try environment.run(
                environment.cli, "vm", "exec", name, "--", "sh", "-c",
                #"printf 'esc \033[31mred\007 bell\r\n' > /dev/hvc0"#)
            let (scan, _) = try collect([name], in: environment)
            let console = try #require(scan.files["machines/\(id)/console.log"])
            #expect(console.unicodeScalars.allSatisfy { $0.value >= 0x20 || $0 == "\n" || $0 == "\t" || $0 == "\r" })
            #expect(console.contains("\\u{1b}[31mred\\u{7}"), "\(console.suffix(1000))")
        }
    }
}
