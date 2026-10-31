import Darwin
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// osmatesd's audit trail on a library Debian machine, one guest at a time: what agents and the command line did stays
// readable after the machine and a throwaway clone are deleted, no agent or guest reaches it, a changed or deleted line
// of a kept copy is named (ADR-0098), and its newest records page first (ADR-0107). The suite reads the trail and
// copies its files into a temporary folder; it never changes the trail.
extension IntegrationTests {
    @Suite(.serialized) struct Audit {
        let environment = IntegrationEnvironment.current

        func machine(_ prefix: String, starting: Bool = true, in environment: IntegrationEnvironment) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates",
                "--display", "1280x800")
            if starting {
                try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            }
            return name
        }

        static func marker() -> String {
            String(UUID().uuidString.filter(\.isHexDigit).prefix(10).lowercased())
        }

        func text(_ result: [String: Any]) -> String {
            MCPSession.text(of: result)
        }

        // A tool waits at most 30 s and longer work follows with job_status, as an agent's does.
        func finished(_ result: [String: Any], in session: MCPSession) throws -> [String: Any] {
            var result = result
            for _ in 0..<10 {
                guard let state = result["structuredContent"] as? [String: Any], state["state"] as? String == "running",
                    let job = state["job"] as? String
                else { break }
                result = try session.call("job_status", ["job": job, "wait_seconds": 30])
            }
            return result
        }

        // The call a tool's request was recorded as, and the result that refers to it.
        func expectCallAndResult(_ tool: String, _ id: Int, in records: [AuditRecord]) {
            let call = records.first { $0.type == .call && $0.tool == AuditToolCall(name: tool, call: "\(id)") }
            #expect(call != nil, "\(tool) #\(id)")
            if let call {
                #expect(records.contains { $0.type == .result && $0.ref == call.seq }, "the result of \(tool) #\(id)")
            }
        }

        @Test(.timeLimit(.minutes(15))) func keepsAMachinesRecordsAfterItsDeletion() async throws {
            let environment = try #require(environment)
            let name = try machine("audit-keep", in: environment)
            var deleted = false
            defer {
                if !deleted { environment.remove(name) }
            }
            let marker = Self.marker()
            let folder = environment.workDirectory.appending(path: "audit-push-\(marker)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appending(path: "pushed.txt")
            let contents = Data("pushed-\(marker)\n".utf8)
            try contents.write(to: file)

            let session = try MCPSession(environment: environment, machine: name, allowing: false)
            try environment.allowAgents(on: name, folders: [folder])
            var ids: [(String, Int)] = []
            let exec = try session.call("vm_exec", ["vm": name, "argv": ["/bin/echo", "audit-\(marker)"]])
            #expect(text(exec).contains("audit-\(marker)"), "\(text(exec))")
            ids.append(("vm_exec", session.lastID))
            // The trail keeps the path, so it holds no marker.
            let written = try session.call(
                "vm_write_file", ["vm": name, "path": "/tmp/written.txt", "content": "secret-\(marker)"])
            #expect(written["isError"] == nil, "\(text(written))")
            ids.append(("vm_write_file", session.lastID))
            _ = try session.call("type_text", ["vm": name, "text": "typed-\(marker)"])
            ids.append(("type_text", session.lastID))
            let pushing = try session.call(
                "vm_push", ["vm": name, "host_path": file.path, "guest_path": "/tmp/pushed.txt", "wait_seconds": 30])
            #expect(pushing["isError"] == nil, "\(text(pushing))")
            ids.append(("vm_push", session.lastID))
            let pushed = try finished(pushing, in: session)
            #expect(
                (pushed["structuredContent"] as? [String: Any])?["state"] as? String != "running", "\(text(pushed))")
            // SF-13: a pull under host_transfer arrives quarantined, as a download does.
            let pulledFile = folder.appending(path: "pulled.txt")
            let pulling = try session.call(
                "vm_pull",
                ["vm": name, "guest_path": "/tmp/written.txt", "host_path": pulledFile.path, "wait_seconds": 30])
            #expect(pulling["isError"] == nil, "\(text(pulling))")
            ids.append(("vm_pull", session.lastID))
            let pulled = try finished(pulling, in: session)
            #expect(
                (pulled["structuredContent"] as? [String: Any])?["state"] as? String != "running", "\(text(pulled))")
            #expect(try String(contentsOf: pulledFile, encoding: .utf8) == "secret-\(marker)")
            #expect(QuarantineReading.isFromAGuest(pulledFile))
            _ = try session.call("vm_stop", ["vm": name, "wait_seconds": 120])
            ids.append(("vm_stop", session.lastID))
            session.close()
            try await environment.stopsAndWaits(name)
            // Linux machines sign in with SSH keys: osmatesd refuses the password after the router recorded the call.
            let password = try IntegrationEnvironment.finished(
                environment.cli, ["vm", "password", name], input: "pw-\(marker)\n")
            #expect(password.status != 0, "\(password.output)")
            try environment.run(environment.cli, "vm", "delete", name)
            deleted = true

            let records = try environment.auditRecords(of: name)
            // A machine's records name the agent's session, whose own records `--session` shows.
            let agent = try #require(records.first { $0.type == .call && $0.by?.kind == .agent }?.by?.session)
            #expect(
                try environment.auditRecords(session: agent).contains {
                    $0.type == .session && $0.by?.kind == .agent && $0.op == "open"
                })
            for (tool, id) in ids {
                expectCallAndResult(tool, id, in: records)
            }
            #expect(
                records.contains {
                    $0.op == "exec" && $0.detail["program"] == "/bin/echo" && $0.detail["argc"] == 2
                })
            #expect(
                records.contains {
                    $0.op == "writeFile" && $0.detail["bytes"] == AuditValue("secret-\(marker)".utf8.count)
                })
            #expect(
                records.contains {
                    $0.op == "perform" && $0.detail["typedCharacters"] == AuditValue("typed-\(marker)".count)
                })
            let digest = try environment.run(URL(filePath: "/usr/bin/shasum"), "-a", "256", file.path)
                .split(separator: " ").first.map(String.init)
            #expect(
                records.contains {
                    $0.type == .job && $0.op == "transfer" && $0.detail["sha256"]?.string == digest
                }, "the push's SHA-256")
            let deletion = try #require(records.first { $0.type == .call && $0.op == "deleteMachine" })
            #expect(deletion.by?.kind == .cli && deletion.by?.session != nil)
            #expect(records.contains { $0.type == .event && $0.op == "deleted" })
            let passwordCall = try #require(records.first { $0.type == .call && $0.op == "setPassword" })
            #expect(passwordCall.by?.kind == .cli)
            let refusal = records.first { $0.type == .result && $0.ref == passwordCall.seq }?.outcome
            #expect(
                refusal?.result == .failed && refusal?.error != nil && refusal?.text == nil,
                "\(String(describing: refusal))")

            let machines = try environment.auditMachines()
            #expect(machines.contains { $0.names.contains(name) && $0.deleted != nil })
            for secret in ["audit-\(marker)", "secret-\(marker)", "typed-\(marker)", "pw-\(marker)"] {
                #expect(try !environment.trailContains(secret), "\(secret) is in the trail")
            }
        }

        @Test(.timeLimit(.minutes(20))) func keepsAThrowawayClonesRecords() async throws {
            let environment = try #require(environment)
            let name = try machine("audit-run", starting: false, in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            try environment.allowAgentsToMakeMachines()
            _ = try session.call("vm_run", ["source": name, "argv": ["uname", "-a"], "wait_seconds": 30])
            let id = session.lastID

            var run: AuditRecord?
            #expect(
                try await environment.eventually(timeout: .seconds(900)) {
                    run = try environment.auditRecords(of: name).first { $0.type == .job && $0.op == "run" }
                    return run != nil
                }, "the run's end")
            let end = try #require(run)
            #expect(end.detail["exitCode"] == 0 && end.outcome?.result == .ok)
            let records = try environment.auditRecords(of: name)
            let call = try #require(
                records.first { $0.type == .call && $0.tool == AuditToolCall(name: "vm_run", call: "\(id)") })
            #expect(end.ref == call.seq)

            let clone = try #require(end.detail["clone"]?.string)
            let cloneRecords = try environment.auditRecords(of: clone)
            let created = try #require(cloneRecords.first { $0.op == "created" })
            #expect(created.detail["ephemeral"] == true && created.detail["origin"]?.string?.hasPrefix(name) == true)
            #expect(cloneRecords.contains { $0.op == "state" })
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.auditRecords(of: clone).contains { $0.op == "deleted" }
                }, "the clone's deletion")
        }

        @Test(.timeLimit(.minutes(10))) func refusesTheTrailToAgentsAndGuests() async throws {
            let environment = try #require(environment)
            let name = try machine("audit-reach", in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            #expect(try !session.toolNames().contains { $0.contains("audit") })

            let support = URL.applicationSupportDirectory.appending(path: "OSMates", directoryHint: .isDirectory)
            let audit = support.appending(path: "Audit", directoryHint: .isDirectory)
            for host in [audit.appending(path: "x.jsonl"), support.appending(path: "Permissions.json")] {
                let pulled = try session.call(
                    "vm_pull", ["vm": name, "guest_path": "/etc/hostname", "host_path": host.path, "wait_seconds": 30])
                #expect(text(pulled).contains("OSMates' own folders"), "\(text(pulled))")
            }
            let diff = try session.call(
                "vm_workspace_diff", ["vm": name, "output_path": audit.appending(path: "diff.patch").path])
            #expect(text(diff).contains("OSMates' own folders"), "\(text(diff))")
            let permissions =
                try JSONSerialization.jsonObject(
                    with: Data(try environment.run(environment.cli, "agents", "list", "--json").utf8)) as? [String: Any]
            #expect((permissions?["questions"] as? [Any])?.isEmpty == true, "no question was asked")

            #expect(throws: CommandFailure.self) {
                try environment.run(environment.cli, "vm", "set", name, "--share", "a=\(audit.path)")
            }

            let files = try environment.trailFiles()
            #expect(files.count >= 1)
            for (index, file) in files.enumerated() {
                let flags = try environment.run(URL(filePath: "/usr/bin/stat"), "-f", "%Sf", file.path)
                #expect(
                    flags.contains(index == files.count - 1 ? "uappnd" : "uchg"), "\(file.lastPathComponent): \(flags)")
            }
        }

        // The trail's newest records first through the command line, as Activity reads them: a page in descending seq
        // order that matches the oldest-first listing, and Today's whole range, each timed (ADR-0107 point 8).
        @Test(.timeLimit(.minutes(10))) func pagesTheNewestRecordsFirst() async throws {
            let environment = try #require(environment)
            let name = try machine("audit-newest", starting: false, in: environment)
            environment.remove(name)
            let today = Calendar.current.startOfDay(for: .now).formatted(.iso8601)

            func timed(_ arguments: String...) throws -> (lines: [String], took: Duration) {
                let start = ContinuousClock.now
                let output = try IntegrationEnvironment.run(environment.cli, arguments)
                return (output.split(separator: "\n").map(String.init), ContinuousClock.now - start)
            }
            func seq(_ line: String) throws -> UInt64 {
                try AuditLine.parse(Data(line.utf8)).get().record.seq
            }

            let newest = try timed("audit", "show", "--newest-first", "--limit", "1000", "--json")
            let seqs = try newest.lines.map(seq)
            #expect(!seqs.isEmpty && seqs == seqs.sorted(by: >), "descending seq order")
            let forward = try timed("audit", "show", "--since", today, "--json")
            let backward = try timed("audit", "show", "--newest-first", "--since", today, "--json")
            let shared = try Set(forward.lines.map(seq)).intersection(backward.lines.map(seq))
            #expect(
                try backward.lines.filter { shared.contains(try seq($0)) }.reversed()
                    == forward.lines.filter { shared.contains(try seq($0)) }, "the same records, the other way")
            let oldestFirst = try forward.lines.map(seq)
            if oldestFirst.count >= 1000, let last = seqs.last {
                #expect(oldestFirst.contains(last), "the 1000th newest is in today's listing")
            }
            #expect(try backward.lines.last.map(seq) == oldestFirst.first, "the listing ends at today's first record")
            let files = try environment.trailFiles()
            let size = try files.reduce(UInt64(0)) {
                $0 + UInt64(try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
            print(
                "audit newest page: \(newest.took), today newest first: \(backward.took) (\(backward.lines.count) "
                    + "records), today oldest first: \(forward.took); the trail: \(files.count) files, \(size) bytes")
            #expect(newest.took < .milliseconds(300), "the newest page took \(newest.took)")
            #expect(backward.took < .seconds(3), "today's listing took \(backward.took)")
        }

        @Test(.timeLimit(.minutes(10))) func namesAChangedOrDeletedLine() async throws {
            let environment = try #require(environment)
            let runner = IntegrationEnvironment.runner
            // New machines take lifecycle only, and an ad hoc runner 24 hours at most: a grant, its replacement and
            // the revocation are three changes.
            let changes = {
                for replacing in [[], ["--replace"]] {
                    try IntegrationEnvironment.run(
                        environment.cli, ["agents", "allow", runner, "--new-machines", "--for", "24h"] + replacing)
                }
                try environment.run(environment.cli, "agents", "revoke", runner, "--new-machines")
            }
            try changes()
            try environment.killDaemon()
            try changes()
            try environment.killDaemon()
            try changes()

            let files = try environment.trailFiles()
            try #require(files.count >= 3)
            let closed = Array(files.suffix(3).prefix(2))
            let copies = FileManager.default.temporaryDirectory.appending(
                path: "osmates-audit-copy-\(Self.marker())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: copies) }
            let originals = try closed.map { try Data(contentsOf: $0) }
            func write(_ first: Data) throws {
                try first.write(to: copies.appending(path: closed[0].lastPathComponent))
                try originals[1].write(to: copies.appending(path: closed[1].lastPathComponent))
            }
            func verify() throws -> (status: Int32, report: [String: Any]) {
                let ended = try IntegrationEnvironment.finished(
                    environment.cli, ["audit", "verify", "--against", copies.path, "--json"])
                let report = try JSONSerialization.jsonObject(with: ended.outputData) as? [String: Any] ?? [:]
                return (ended.status, report)
            }
            func copyProblems(_ report: [String: Any]) -> [[String: Any]] {
                ((report["copies"] as? [[String: Any]]) ?? []).flatMap { ($0["problems"] as? [[String: Any]]) ?? [] }
            }
            var lines = originals[0].split(separator: 0x0A, omittingEmptySubsequences: false).map(Data.init)
            try #require(lines.count >= 7, "the first closed file has at least six lines")
            let name = closed[0].lastPathComponent

            var changed = lines
            let at = try #require(changed[4].range(of: Data("\"time\":\"".utf8))).upperBound + 3
            changed[4][at] = changed[4][at] == UInt8(ascii: "1") ? UInt8(ascii: "2") : UInt8(ascii: "1")
            try write(Data(changed.joined(separator: [0x0A])))
            let (status, report) = try verify()
            #expect(status == 1)
            let kinds = copyProblems(report).filter { $0["file"] as? String == name && $0["line"] as? Int == 5 }
                .compactMap { $0["kind"] as? String }
            #expect(kinds.contains("changed") && kinds.contains("differsFromTrail"), "\(report)")

            var deleted = lines
            deleted.remove(at: 4)
            try write(Data(deleted.joined(separator: [0x0A])))
            let missing = copyProblems(try verify().report)
            #expect(
                missing.contains { $0["kind"] as? String == "missing" && $0["line"] as? Int == 5 }, "\(missing)")

            lines.removeLast(2)
            try write(Data(lines.joined(separator: [0x0A])) + Data([0x0A]))
            let last = copyProblems(try verify().report)
            #expect(
                last.contains {
                    $0["kind"] as? String == "missing" && $0["file"] as? String == name
                        && ($0["detail"] as? String)?.contains(closed[1].lastPathComponent) == true
                }, "\(last)")

            try write(originals[0])
            #expect(try verify().status == 0)

            let trail = try IntegrationEnvironment.finished(environment.cli, ["audit", "verify", "--json"])
            #expect(trail.status == 0, "\(trail.output)")
            let checked = try JSONSerialization.jsonObject(with: trail.outputData) as? [String: Any]
            let verification = checked?["trail"] as? [String: Any]
            if SystemLogAccess.isAdministrator {
                #expect((verification?["headsMatched"] as? Int ?? 0) > 1, "heads from the unified log matched")
            }
        }
    }
}

enum SystemLogAccess {
    // Administrators read the unified log, as `log show` needs.
    static var isAdministrator: Bool {
        var groups = [gid_t](repeating: 0, count: 64)
        let count = getgroups(Int32(groups.count), &groups)
        return count > 0 && groups.prefix(Int(count)).contains(80)
    }
}

extension IntegrationEnvironment {
    static let auditFolder = URL.applicationSupportDirectory.appending(
        path: "OSMates/Audit", directoryHint: .isDirectory)

    // A machine's records, deleted or not, as `osmates audit show --json` prints the trail's lines.
    func auditRecords(of machine: String) throws -> [AuditRecord] {
        try records(run(cli, "audit", "show", machine, "--json"))
    }

    func auditRecords(session: String) throws -> [AuditRecord] {
        try records(run(cli, "audit", "show", "--session", session, "--json"))
    }

    // Every record from the second of `date` on, those that name no machine among them.
    func auditRecords(since date: Date) throws -> [AuditRecord] {
        try records(run(cli, "audit", "show", "--since", date.formatted(.iso8601), "--json"))
    }

    private func records(_ output: String) throws -> [AuditRecord] {
        try output.split(separator: "\n").map { line in try AuditLine.parse(Data(line.utf8)).get().record }
    }

    func auditMachines() throws -> [AuditMachineListing] {
        let decoder = JSONDecoder()
        return try decoder.decode([AuditMachineListing].self, from: Data(run(cli, "audit", "machines", "--json").utf8))
    }

    // The trail's files in seq order, read as the person who owns them.
    func trailFiles() throws -> [URL] {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.auditFolder.path(percentEncoded: false))
        return AuditFile.ordered(names.filter { AuditFile.firstSeq(of: $0) != nil })
            .map { Self.auditFolder.appending(path: $0) }
    }

    func trailContains(_ text: String) throws -> Bool {
        try trailFiles().contains { try Data(contentsOf: $0).range(of: Data(text.utf8)) != nil }
    }
}

// What `osmates audit machines --json` prints of a machine.
struct AuditMachineListing: Decodable {
    var id: String
    var names: [String]
    var isEphemeral: Bool
    var deleted: String?
}
