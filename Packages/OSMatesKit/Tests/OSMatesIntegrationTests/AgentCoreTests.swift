import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// M1, the agent core: streamed programs, jobs, transfers, clones, throwaway runs, events and an MCP session that
// outlives what happens to its machines (ADR-0031 to ADR-0036), on a Debian machine from the library.
extension IntegrationTests {
    @Suite(.serialized) struct AgentCore {
        let environment = IntegrationEnvironment.current

        func machine(_ prefix: String, in environment: IntegrationEnvironment) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try IntegrationEnvironment.run(
                environment.cli,
                ["vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates"]
                    + IntegrationEnvironment.linuxEngineArguments)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            return name
        }

        func scratch(_ name: String, in environment: IntegrationEnvironment) throws -> URL {
            let url = environment.workDirectory.appending(path: name)
            try? FileManager.default.removeItem(at: url)
            return url
        }

        // A shell pipeline, so that 1 GiB never passes through the test's own memory.
        func shell(_ script: String) throws -> String {
            try IntegrationEnvironment.run(URL(filePath: "/bin/sh"), ["-c", script])
        }

        // A program's input and output stream both ways at once, with backpressure, and nothing is lost.
        @Test(.timeLimit(.minutes(10))) func streamsAGibibyteThroughAProgram() async throws {
            let environment = try #require(environment)
            let name = try machine("m1-stream", in: environment)
            defer { environment.remove(name) }
            let data = try environment.makeGibibyte(named: "m1-stream.bin")
            defer { try? FileManager.default.removeItem(at: data.url) }

            let started = ContinuousClock.now
            let returned = try environment.sha256(of: data.url, echoedBy: ["cat"], in: name)

            #expect(returned == data.sha256)
            #expect(ContinuousClock.now - started < .seconds(120))
        }

        // A background job keeps running after the call, its output stays readable, and cancelling kills it.
        @Test(.timeLimit(.minutes(10))) func runsAndCancelsBackgroundJobs() async throws {
            let environment = try #require(environment)
            let name = try machine("m1-jobs", in: environment)
            defer { environment.remove(name) }

            let started = try environment.run(
                environment.cli, "vm", "exec", "--detach", name, "--", "sh", "-c", "echo first; sleep 300")
            let job = try #require(
                started.split(separator: " ").first { $0.hasPrefix("job-") }.map { String($0.dropLast()) })
            #expect(
                try await environment.eventually(timeout: .seconds(20)) {
                    try environment.run(environment.cli, "job", "output", job).contains("first")
                })
            #expect(try environment.guestOutput(name, "pgrep", "-f", "sleep 300").isEmpty == false)

            try environment.run(environment.cli, "job", "cancel", job)
            #expect(
                try await environment.eventually(timeout: .seconds(20)) {
                    try environment.run(environment.cli, "job", "status", job).contains("cancelled")
                })
            #expect(try environment.exec(name, ["pgrep", "-f", "sleep 300"]).exitCode == 1, "the program was killed")
            // A headless Linux machine has nobody at its screen, and chooses no architecture (ADR-0136).
            let desktop = environment.failure(["vm", "exec", name, "--desktop", "--", "true"])
            #expect(desktop?.contains("Nobody is signed in") == true, "\(desktop ?? "it ran")")
            let architecture = environment.failure(["vm", "exec", name, "--arch", "x64", "--", "true"])
            #expect(architecture?.contains("The guest cannot do that") == true, "\(architecture ?? "it ran")")
        }

        // Files and folders move both ways, checked at the other end. What comes to the Mac is
        // quarantined, links aside, and a pull into a folder that is there leaves the person's files as they are.
        @Test(.timeLimit(.minutes(10))) func copiesFilesAndFolders() async throws {
            let environment = try #require(environment)
            let name = try machine("m1-copy", in: environment)
            defer { environment.remove(name) }
            let folder = try scratch("m1-tree", in: environment)
            let pulled = try scratch("m1-pulled", in: environment)
            let big = try scratch("m1-big.bin", in: environment)
            let back = try scratch("m1-big.back", in: environment)
            defer {
                // The guest's read-only folder goes once writable.
                chmod(pulled.appending(path: "sub/ro").path, 0o755)
                for url in [folder, pulled, big, back] { try? FileManager.default.removeItem(at: url) }
            }
            try FileManager.default.createDirectory(
                at: folder.appending(path: "sub"), withIntermediateDirectories: true)
            try Data("a".utf8).write(to: folder.appending(path: "a.txt"))
            try Data("b".utf8).write(to: folder.appending(path: "sub/b.txt"))
            _ = try shell("head -c 268435456 /dev/urandom > '\(big.path)'")

            let pushed = try environment.run(
                environment.cli, "vm", "copy", folder.path, "\(name):/home/osmates/", "--owner", "osmates")
            #expect(pushed.contains("Verified"))
            #expect(
                try environment.guestOutput(name, "stat", "-c", "%U", "/home/osmates/m1-tree/sub/b.txt") == "osmates")
            _ = try environment.guestOutput(name, "ln", "-s", "b.txt", "/home/osmates/m1-tree/sub/link")
            try environment.run(environment.cli, "vm", "copy", "\(name):/home/osmates/m1-tree", pulled.path)
            #expect(try Data(contentsOf: pulled.appending(path: "sub/b.txt")) == Data("b".utf8))
            #expect(Quarantine.expectFromAGuest(pulled) == 5, "m1-tree, a.txt, sub, sub/b.txt and sub/link")
            #expect(QuarantineReading.isLink(pulled.appending(path: "sub/link")))

            try Data("#!/bin/sh\n".utf8).write(to: pulled.appending(path: "sub/mine.sh"))
            _ = try environment.guestOutput(
                name, "sh", "-c",
                "mkdir /home/osmates/m1-tree/sub/ro && echo r > /home/osmates/m1-tree/sub/ro/r.txt "
                    + "&& chmod 0555 /home/osmates/m1-tree/sub/ro")
            try environment.run(environment.cli, "vm", "copy", "\(name):/home/osmates/m1-tree/sub", pulled.path)
            #expect(try Data(contentsOf: pulled.appending(path: "sub/mine.sh")) == Data("#!/bin/sh\n".utf8))
            Quarantine.expectNone(pulled.appending(path: "sub/mine.sh"))
            let readOnly = try FileManager.default.attributesOfItem(atPath: pulled.appending(path: "sub/ro").path)
            #expect((readOnly[.posixPermissions] as? NSNumber)?.intValue == 0o555)
            #expect(QuarantineReading.isFromAGuest(pulled.appending(path: "sub/ro")))
            #expect(QuarantineReading.isFromAGuest(pulled.appending(path: "sub/ro/r.txt")))

            let started = ContinuousClock.now
            #expect(
                try environment.run(environment.cli, "vm", "copy", big.path, "\(name):/var/tmp/big.bin").contains(
                    "Verified"))
            #expect(
                try environment.run(environment.cli, "vm", "copy", "\(name):/var/tmp/big.bin", back.path).contains(
                    "Verified"))
            #expect(try Data(contentsOf: big) == Data(contentsOf: back))
            #expect(ContinuousClock.now - started < .seconds(60))
            #expect(QuarantineReading.isFromAGuest(back))
            Quarantine.expectNone(big)
        }

        // A clone of a running machine starts, once its source has stopped, with its own name, address and SMBIOS
        // UUID; an ephemeral one goes when it stops, and one owned by a process stops when the process exits.
        @Test(.timeLimit(.minutes(10))) func clonesRunningMachines() async throws {
            let environment = try #require(environment)
            let source = try machine("m1-source", in: environment)
            defer { environment.remove(source) }
            let clone = "\(source)-clone"
            defer { environment.remove(clone) }
            let sourceAddress = try environment.guestOutput(source, "hostname", "-I")
            let product = "/sys/class/dmi/id/product_uuid"
            let sourceProduct = try environment.guestOutput(source, "cat", product)

            try environment.run(environment.cli, "vm", "clone", source, clone)
            try await environment.stopsAndWaits(source)
            try environment.run(environment.cli, "vm", "start", clone, "--wait", "agent")
            #expect(try environment.guestOutput(clone, "hostname") == clone)
            let cloneAddress = try environment.guestOutput(clone, "hostname", "-I")
            #expect(sourceAddress != cloneAddress && !cloneAddress.isEmpty)
            // Virtualization gives the new machine identifier a UUID of its own.
            #expect(try environment.guestOutput(clone, "cat", product) != sourceProduct)
            try await environment.stopsAndWaits(clone)

            let owner = Process()
            owner.executableURL = URL(filePath: "/bin/sleep")
            owner.arguments = ["300"]
            try owner.run()
            let owned = "\(source)-owned"
            defer { environment.remove(owned) }
            try environment.run(
                environment.cli, "vm", "clone", source, owned, "--ephemeral", "--owner-pid",
                String(owner.processIdentifier))
            try environment.run(environment.cli, "vm", "start", owned)
            owner.terminate()
            #expect(
                try await environment.eventually(timeout: .seconds(90)) {
                    try !environment.run(environment.cli, "vm", "list").contains(owned)
                }, "the ephemeral clone stopped with its owner and was deleted")
        }

        // One command in a throwaway clone of a stopped source, with files in and out, its exit status, and no
        // clone left.
        @Test(.timeLimit(.minutes(10))) func runsInAThrowawayClone() async throws {
            let environment = try #require(environment)
            let source = try machine("m1-run", in: environment)
            defer { environment.remove(source) }
            let input = try scratch("m1-input.txt", in: environment)
            let output = try scratch("m1-output.txt", in: environment)
            defer { for url in [input, output] { try? FileManager.default.removeItem(at: url) } }
            try Data("from the Mac".utf8).write(to: input)
            try await environment.stopsAndWaits(source)

            let run = try IntegrationEnvironment.finished(
                environment.cli,
                [
                    "run", source, "--copy-in", "\(input.path):/root/in.txt", "--copy-out",
                    "/root/out.txt:\(output.path)", "--", "sh", "-c",
                    "tr a-z A-Z < /root/in.txt > /root/out.txt; exit 7",
                ])

            #expect(run.status == 7, "\(run.errors)")
            #expect(try String(contentsOf: output, encoding: .utf8) == "FROM THE MAC")
            #expect(QuarantineReading.isFromAGuest(output), "--copy-out arrives quarantined")
            #expect(
                try await environment.eventually(timeout: .seconds(90)) {
                    try !environment.run(environment.cli, "vm", "list").contains("\(source)-run-")
                })
            try environment.run(environment.cli, "vm", "start", source, "--wait", "agent")
            #expect(
                try environment.exec(source, ["test", "-e", "/root/out.txt"]).exitCode == 1, "the source is unchanged")
        }

        @Test(.timeLimit(.minutes(10))) func describesMachinesAndTheirEvents() async throws {
            let environment = try #require(environment)
            let name = try machine("m1-info", in: environment)
            defer { environment.remove(name) }

            let agent = try environment.appAgent(for: .linux)
            let info = try environment.run(environment.cli, "vm", "info", name)
            #expect(info.contains("Guest agent \(agent) answers: Debian"), "\(info)")
            let events = try environment.run(environment.cli, "vm", "events", name)
            #expect(events.contains("running") && events.contains("guest agent \(agent) connected"), "\(events)")
            #expect(!(try environment.run(environment.cli, "vm", "logs", name, "--source", "console")).isEmpty)
            #expect(!(try environment.run(environment.cli, "vm", "logs", name, "--source", "worker")).isEmpty)
        }

        @Test(.timeLimit(.minutes(10))) func anMCPSessionOutlivesRevertsAndDaemonRestarts() async throws {
            let environment = try #require(environment)
            let name = try machine("m1-session", in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }

            func call(_ tool: String, _ arguments: [String: Any], wait: Bool = true) throws -> [String: Any] {
                let result = try session.call(tool, arguments)
                guard wait, let job = (result["structuredContent"] as? [String: Any])?["job"] as? String,
                    (result["structuredContent"] as? [String: Any])?["state"] as? String == "running"
                else { return result }
                return try session.call("job_status", ["job": job, "wait_seconds": 30])
            }
            let text = MCPSession.text(of:)

            #expect(text(try call("vm_snapshot", ["vm": name, "name": "clean"])).contains("Took snapshot"))
            // An agent's snapshot carries its client, which the policy's Keep counts (ADR-0079).
            let decoder = PublishedJSON.decoder()
            let clean = try decoder.decode(
                [SnapshotDetails].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8)
            ).map(\.record).first { $0.name == "clean" }
            #expect(clean?.origin.kind == .agent, "\(String(describing: clean?.origin))")
            #expect(text(try call("vm_exec", ["vm": name, "argv": ["touch", "/root/later"]])).contains("status 0"))
            #expect(text(try call("vm_revert", ["vm": name, "snapshot": "clean"])).contains("Reverted"))
            // The reverted machine starts again, and a call waits for its agent.
            let after = try call("vm_exec", ["vm": name, "argv": ["test", "-e", "/root/later"]])
            #expect(text(after).contains("status 1"), "\(text(after))")

            try environment.killDaemon()
            let list = try call("vm_list", [:])
            #expect(text(list).contains(name), "\(text(list))")
            // The machine's worker rejoins the daemon that launchd starts.
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    text(try call("vm_exec", ["vm": name, "argv": ["true"]])).contains("status 0")
                })
        }
    }
}

// An `osmates mcp` process that a test talks to one request at a time, in the 2026-07-28 era.
final class MCPSession: @unchecked Sendable {
    // Used from one test at a time.
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var nextID = 1

    // Allows the test runner on `machine` first, as the person would, unless a test leaves that to the sheet
    // (ADR-0077). With `mac`, the session is on that paired Mac (ADR-0151 point 6).
    init(
        environment: IntegrationEnvironment, machine: String, allowing: Bool = true, profile: AgentProfile = .full,
        mac: String? = nil
    ) throws {
        if allowing {
            try environment.allowAgents(on: machine)
        }
        process.executableURL = environment.cli
        process.arguments = ["mcp", "--profile", profile.rawValue] + (mac.map { ["--mac", $0] } ?? [])
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    // A call with no answer ends the process, as `IntegrationEnvironment.run` ends a command: a time limit cannot end a
    // test that waits on a pipe.
    func call(_ tool: String, _ arguments: [String: Any]) throws -> [String: Any] {
        try answer(tool) { try send(tool, arguments) }
    }

    // The names tools/list gives.
    func toolNames() throws -> [String] {
        let result = try answer("tools/list") {
            try send(method: "tools/list", params: ["_meta": Self.meta])
        }
        return ((result["tools"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
    }

    private func answer(_ tool: String, sending: () throws -> Void) throws -> [String: Any] {
        let line = try line(tool, sending: sending)
        let message = try JSONSerialization.jsonObject(with: line) as? [String: Any]
        return try #require(message?["result"] as? [String: Any], "\(String(decoding: line, as: UTF8.self))")
    }

    // The response's line as `osmates mcp` wrote it, for comparing what the server lists (ADR-0102).
    func raw(_ method: String, _ params: [String: Any] = ["_meta": MCPSession.meta]) throws -> Data {
        try line(method) { try send(method: method, params: params) }
    }

    // A response's result as the transport wrote it: its keys are in order, so it follows "result":.
    static func result(in line: Data) throws -> Data {
        let key = Data("\"result\":".utf8)
        let start = try #require(line.range(of: key)?.upperBound, "\(String(decoding: line, as: UTF8.self))")
        return Data(line[start..<line.index(before: line.endIndex)])
    }

    private func line(_ tool: String, sending: () throws -> Void) throws -> Data {
        let timeout = IntegrationEnvironment.commandTimeout
        let started = ContinuousClock.now
        let deadline = DispatchWorkItem { [process] in process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + Double(timeout.components.seconds), execute: deadline)
        defer { deadline.cancel() }
        try sending()
        while true {
            if let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(buffer[..<newline])
                buffer = Data(buffer[(newline + 1)...])
                let message = try JSONSerialization.jsonObject(with: line) as? [String: Any]
                if message?["id"] as? Int == nextID {
                    return line
                }
                continue
            }
            let data = output.fileHandleForReading.availableData
            guard !data.isEmpty else {
                process.waitUntilExit()
                let ended = ContinuousClock.now - started >= timeout ? "did not answer \(tool) in \(timeout)" : nil
                throw CommandFailure(command: "osmates mcp", output: ended ?? "closed its output")
            }
            buffer.append(data)
        }
    }

    static var meta: [String: Any] {
        [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": [String: Any](),
        ]
    }

    // Writes a call without waiting for its answer, as an agent does that is killed before it comes.
    func send(_ tool: String, _ arguments: [String: Any]) throws {
        try send(method: "tools/call", params: ["name": tool, "arguments": arguments, "_meta": Self.meta])
    }

    private func send(method: String, params: [String: Any]) throws {
        guard process.isRunning else { throw CommandFailure(command: "osmates mcp", output: "has ended") }
        nextID += 1
        let request: [String: Any] = ["jsonrpc": "2.0", "id": nextID, "method": method, "params": params]
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: request) + Data("\n".utf8))
    }

    // The JSON-RPC id of the last call sent, which the audit trail records with it (ADR-0098).
    var lastID: Int { nextID }

    // The `<pid>` of the session the audit trail names `<pid>@<start>`.
    var processIdentifier: Int32 { process.processIdentifier }

    // SIGKILL, which lets the process send nothing more.
    func kill() {
        Darwin.kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
    }

    static func text(of result: [String: Any]) -> String {
        ((result["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined()
    }

    func close() {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
    }
}
