import Foundation
import OSMatesDomain
import Testing

// No public API makes a shortcut, so OSMATES_SHORTCUTS=1 says the person made the four (ADR-0180).
extension IntegrationEnvironment {
    static let runsShortcuts = setting("OSMATES_SHORTCUTS") == "1"
}

extension IntegrationTests {
    @Suite(
        .serialized,
        .enabled(
            if: IntegrationEnvironment.runsShortcuts,
            "It runs four shortcuts made by hand in Shortcuts.app: make them, then set OSMATES_SHORTCUTS=1."))
    struct Shortcuts {
        let environment = IntegrationEnvironment.current

        static let folder = "OSMates Checks"
        static let checks = ["Check Start", "Check Snapshot", "Check Suspend", "Check Shut Down"]
        static let shortcuts = URL(filePath: "/usr/bin/shortcuts")

        // Each finds the machine named in its input with Find Machines, so nothing rests on turning text into a machine.
        func run(_ check: String, on input: URL, in folder: URL, environment: IntegrationEnvironment) throws -> String {
            let output = folder.appending(path: "\(check).txt")
            try environment.run(
                Self.shortcuts, "run", check, "--input-path", input.path, "--output-path", output.path,
                timeout: .seconds(900))
            return (try? String(contentsOf: output, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? ""
        }

        func bootID(of name: String, in environment: IntegrationEnvironment) throws -> String {
            try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        @Test(.timeLimit(.minutes(30))) func runsTheSavedShortcuts() async throws {
            let environment = try #require(environment)
            let listed = try environment.run(Self.shortcuts, "list", "--folder-name", Self.folder)
            for check in Self.checks {
                #expect(
                    listed.split(separator: "\n").contains { $0 == check },
                    "Shortcuts has no “\(check)” in “\(Self.folder)”: docs/development/guest-tests.md#shortcuts")
            }
            // The intents run in the app that runs, so it is this build's.
            try environment.run(URL(filePath: "/usr/bin/open"), "-g", "-j", environment.app.path)

            let name = "shortcuts-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "2G", "--disk", "8G",
                timeout: .seconds(2700))
            defer { environment.remove(name) }
            let started = Date.now.addingTimeInterval(-1)
            let folder = environment.workDirectory.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let input = folder.appending(path: "machine.txt")
            try Data(name.utf8).write(to: input)

            // Open Window off, Wait Until Its Guest Agent Answers.
            _ = try run("Check Start", on: input, in: folder, environment: environment)
            #expect(try environment.info(of: name).status.state == .running)
            let boot = try bootID(of: name, in: environment)

            let snapshot = try run("Check Snapshot", on: input, in: folder, environment: environment)
            let records = try PublishedJSON.decoder().decode(
                [SnapshotDetails].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8)
            ).map(\.record)
            #expect(records.count == 1 && records.first?.name == snapshot && records.first?.includesMemory == true)

            _ = try run("Check Suspend", on: input, in: folder, environment: environment)
            #expect(try environment.info(of: name).status.state == .suspended)
            _ = try run("Check Start", on: input, in: folder, environment: environment)
            #expect(try bootID(of: name, in: environment) == boot, "the machine continued where it was")

            _ = try run("Check Shut Down", on: input, in: folder, environment: environment)
            #expect(try environment.info(of: name).status.state == .stopped)

            // The intents send the machine's identifier, which a request's record keeps as its name.
            let id = try environment.info(of: name).status.id
            let calls = try environment.auditRecords(since: started).filter { record in
                record.type == .call && (record.machine?.id == id || record.machine?.name == id.description)
                    && ["start", "snapshot", "suspendMachine", "stop"].contains(record.op ?? "")
            }
            #expect(calls.count == 5, "\(calls)")
            #expect(calls.allSatisfy { $0.by == AuditActor(kind: .app, session: "shortcuts") }, "\(calls)")
        }
    }
}
