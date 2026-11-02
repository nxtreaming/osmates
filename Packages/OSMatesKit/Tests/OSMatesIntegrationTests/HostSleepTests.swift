import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// WE-08, ADR-0109: a Debian 13 library machine on Virtualization.framework through the Mac's sleep, which the Debug
// worker's TestHostSleep default feigns for its machine alone: the hold and its report before the answer, the guest
// still while held, the clock and the network after the wake, a stop that waits, a resume that ends the hold, and the
// keep-awake assertion. Real sleeps run at night through scripts/sleep-cycles.swift.
extension IntegrationTests {
    @Suite(.serialized) struct HostSleep {
        let environment = IntegrationEnvironment.current
        static let defaults = URL(filePath: "/usr/bin/defaults")
        static let feigned = (domain: "com.osmates.OSMates.Worker", key: "TestHostSleep")
        static let asleep = "the Mac is asleep"

        // Started, with its agent answering; the caller removes it.
        func machine(_ prefix: String, in environment: IntegrationEnvironment) throws -> (String, VirtualMachineID) {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "2G", "--disk", "8G",
                timeout: .seconds(2700))
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            return (name, try environment.info(of: name).status.id)
        }

        func feign(_ state: String, for id: VirtualMachineID, in environment: IntegrationEnvironment) throws {
            try environment.run(
                Self.defaults, "write", Self.feigned.domain, Self.feigned.key, "-dict-add", id.description, state)
        }

        func forget(in environment: IntegrationEnvironment) {
            _ = try? environment.run(Self.defaults, "delete", Self.feigned.domain, Self.feigned.key)
        }

        func worker(of name: String, in environment: IntegrationEnvironment) throws -> Int32 {
            try #require(try environment.info(of: name).status.workerProcessIdentifier)
        }

        func keepsAwake(_ pid: Int32, in environment: IntegrationEnvironment) throws -> Bool {
            let listing = try environment.run(URL(filePath: "/usr/bin/pmset"), "-g", "assertions")
            return !PowerAssertions.workerKeepsAwake(in: listing, for: pid).isEmpty
        }

        // The worker's answers to macOS since `date`, in milliseconds, with what it says of the hold.
        func answers(of name: String, since date: Date, in environment: IntegrationEnvironment) throws
            -> [(milliseconds: Int, outcome: String)]
        {
            try environment.workerLog(of: name, since: date).compactMap { line in
                line.firstMatch(of: /Answered the Mac's sleep after (\d+) ms: (.*)$/).map {
                    (Int($0.output.1) ?? .max, String($0.output.2))
                }
            }
        }

        // `vm info` dates the check in whole seconds; the one before the hold is older by the hold.
        func isChecked(_ readiness: GuestReadiness, since date: Date) -> Bool {
            readiness.checkedAt >= Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        }

        func isPausedAsleep(_ name: String, in environment: IntegrationEnvironment) throws -> Bool {
            let status = try environment.info(of: name).status
            return status.state == .paused && status.pauseReason == .hostAsleep
        }

        func isRunning(_ name: String, in environment: IntegrationEnvironment) throws -> Bool {
            try environment.info(of: name).status.state == .running
        }

        // (a) Off, nothing; on, the worker's assertion while it runs, none while paused or stopped.
        @Test(.timeLimit(.minutes(20))) func keepsTheMacAwakeOnlyWhileItRuns() async throws {
            let environment = try #require(environment)
            let (name, _) = try machine("it-awake", in: environment)
            defer { environment.remove(name) }
            let pid = try worker(of: name, in: environment)
            try await Task.sleep(for: .seconds(10))
            let listing = try environment.run(URL(filePath: "/usr/bin/pmset"), "-g", "assertions")
            #expect(PowerAssertions.idleSleep(in: listing, for: pid).isEmpty, "off by default: \(listing)")

            func becomes(_ held: Bool, _ step: String) async throws {
                #expect(
                    try await environment.eventually(timeout: .seconds(2), every: .milliseconds(200)) {
                        try keepsAwake(pid, in: environment) == held
                    }, "\(step): the worker's assertion is \(held ? "held" : "gone")")
            }
            try environment.run(environment.cli, "vm", "set", name, "--keep-awake")
            try await becomes(true, "vm set --keep-awake")
            try environment.run(environment.cli, "vm", "pause", name)
            try await becomes(false, "vm pause")
            try environment.run(environment.cli, "vm", "resume", name)
            try await becomes(true, "vm resume")
            try environment.run(environment.cli, "vm", "set", name, "--no-keep-awake")
            try await becomes(false, "vm set --no-keep-awake")
            try environment.run(environment.cli, "vm", "set", name, "--keep-awake")
            try await becomes(true, "on again")
            try await environment.stopsAndWaits(name)
            #expect(environment.workers(of: try environment.info(of: name).status.id).isEmpty, "the worker exited")
            let after = try environment.run(URL(filePath: "/usr/bin/pmset"), "-g", "assertions")
            #expect(PowerAssertions.workerKeepsAwake(in: after, for: pid).isEmpty, "\(after)")
        }

        // (b) 10 feigned sleeps of 20 s and one of 45 s while the guest prints a numbered line every half second and
        // another program sleeps a minute.
        @Test(.timeLimit(.minutes(30))) func holdsTheMachineWhileTheMacSleeps() async throws {
            let environment = try #require(environment)
            let (name, id) = try machine("it-sleep", in: environment)
            defer { environment.remove(name) }
            defer { forget(in: environment) }
            let started = Date.now
            let stream = try GuestStream(machine: name, in: environment)
            defer { stream.stop() }
            let sleeper = try GuestStream(machine: name, ["sh", "-c", "sleep 60; echo done"], in: environment)
            try await Task.sleep(for: .seconds(3))

            for cycle in 1...11 {
                let held: Duration = cycle == 11 ? .seconds(45) : .seconds(20)
                let asked = Date.now
                try feign("asleep", for: id, in: environment)
                #expect(
                    try await environment.eventually(timeout: .seconds(5), every: .milliseconds(100)) {
                        try isPausedAsleep(name, in: environment)
                    }, "cycle \(cycle): paused, the Mac is asleep")
                try await Task.sleep(for: held)
                let woke = Date.now
                try feign("awake", for: id, in: environment)
                #expect(
                    try await environment.eventually(timeout: .seconds(2), every: .milliseconds(100)) {
                        try isRunning(name, in: environment)
                    }, "cycle \(cycle): running within 2 s of the wake")
                #expect(
                    try await environment.eventually(timeout: .seconds(10), every: .milliseconds(250)) {
                        let readiness = try environment.info(of: name).agent?.readiness
                        guard let readiness, readiness.clock.isSynced, readiness.network == .connected,
                            isChecked(readiness, since: woke), let last = stream.lines.last, last.arrived > woke
                        else { return false }
                        return abs(last.utc - last.arrived.timeIntervalSince1970) < 1
                    }, "cycle \(cycle): within 10 s the clock is synced, the stream within 1 s and the network up")
                let during = stream.lines.filter {
                    $0.arrived > asked.addingTimeInterval(1) && $0.arrived < woke
                }
                #expect(during.isEmpty, "cycle \(cycle): \(during.count) lines while held")
                if cycle == 11 {
                    let before = stream.lines.last { $0.arrived <= asked }
                    let after = stream.lines.first { $0.arrived >= woke }
                    if let before, let after {
                        print(
                            "HOST-SLEEP the guest's uptime grew \(after.uptime - before.uptime) s over a hold of "
                                + "\(after.arrived.timeIntervalSince(before.arrived)) s on the Mac")
                    }
                }
            }
            let answers = try answers(of: name, since: started, in: environment)
            #expect(answers.count == 11, "\(answers)")
            #expect(answers.allSatisfy { $0.milliseconds < 5000 && $0.outcome == "held" }, "\(answers)")
            #expect(try await sleeper.ended(within: .seconds(120)) == 0)
            #expect(sleeper.output.contains("done"))
            #expect(stream.isUnbroken, "the stream is unbroken: \(stream.summary)")
            let events = try environment.events(of: name)
            #expect(
                !events.contains { $0.contains("stopped answering") || $0.contains("is not responding") },
                "\(events)")
        }

        // (c) A guest whose default route went away before the sleep joins its network once after it.
        @Test(.timeLimit(.minutes(20))) func joinsTheNetworkThatDidNotComeBack() async throws {
            let environment = try #require(environment)
            let (name, id) = try machine("it-join", in: environment)
            defer { environment.remove(name) }
            defer { forget(in: environment) }
            let started = Date.now
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.info(of: name).agent?.readiness?.network == .connected
                }, "connected before the sleep")

            _ = try environment.guestOutput(name, "ip", "route", "del", "default")
            try feign("asleep", for: id, in: environment)
            try await Task.sleep(for: .seconds(20))
            let woke = Date.now
            try feign("awake", for: id, in: environment)

            #expect(
                try await environment.eventually(timeout: .seconds(40)) {
                    let events = try environment.events(of: name).joined(separator: "\n")
                    return events.contains("The network did not come back after the Mac woke (no internet:")
                        && events.contains("Joined the network again.")
                }, "the join's two details")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.info(of: name).agent?.readiness?.network == .connected
                }, "connected within 60 s")
            print("HOST-SLEEP connected again \(Date.now.timeIntervalSince(woke)) s after the wake")
            let joins = try environment.workerLog(of: name, since: started).filter {
                $0.contains("Joined the network again.")
            }
            #expect(joins.count == 1, "\(joins)")
            #expect(try environment.guestOutput(name, "ip", "route").contains("default"))
        }

        // (d) A stop asked just before the Mac sleeps waits for the wake and shuts the guest down.
        @Test(.timeLimit(.minutes(20))) func aStopWaitsThroughTheMacsSleep() async throws {
            let environment = try #require(environment)
            let (name, id) = try machine("it-stop", in: environment)
            defer { environment.remove(name) }
            defer { forget(in: environment) }

            try environment.run(environment.cli, "vm", "stop", name)
            // Debian can power off within a second of the press.
            try feign("asleep", for: id, in: environment)
            try await Task.sleep(for: .seconds(30))
            #expect(try environment.info(of: name).status.state == .stopping, "still stopping while held")
            try feign("awake", for: id, in: environment)

            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.info(of: name).status.state == .stopped
                }, "stopped through its guest")
            let detail = try environment.info(of: name).status.detail ?? ""
            #expect(!detail.contains("power cut"), "\(detail)")
        }

        // (e) The person's resume ends the hold, and the clock is set.
        @Test(.timeLimit(.minutes(20))) func resumeEndsTheHold() async throws {
            let environment = try #require(environment)
            let (name, id) = try machine("it-resume", in: environment)
            defer { environment.remove(name) }
            defer { forget(in: environment) }

            try feign("asleep", for: id, in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(5), every: .milliseconds(100)) {
                    try isPausedAsleep(name, in: environment)
                })
            try environment.run(environment.cli, "vm", "resume", name)
            #expect(try isRunning(name, in: environment))
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    try environment.info(of: name).agent?.readiness?.clock.isSynced == true
                }, "the clock is set after the resume")
            try feign("awake", for: id, in: environment)
            try await Task.sleep(for: .seconds(2))
            #expect(try isRunning(name, in: environment), "the wake after a resume changes nothing")
        }
    }
}

// A `vm exec` whose lines a test reads as they arrive, each stamped with the Mac's time. The process is the test's
// alone; the pipe's handler reaches the lines under the lock.
final class GuestStream: @unchecked Sendable {
    struct Line: Sendable {
        var arrived: Date
        var sequence: Int
        var uptime: Double
        var utc: Double
    }

    private struct State {
        var buffer = Data()
        var text = ""
        var errors = ""
        var lines: [Line] = []
    }

    // A sequence number, the guest's uptime and its UTC time, every half second. Windows PowerShell's .NET has no
    // TickCount64; TickCount's 32 bits hold 24 days of uptime.
    static let linux = [
        "sh", "-c",
        #"i=0; while :; do i=$((i+1)); echo "$i $(cut -d' ' -f1 /proc/uptime) $(date -u +%s.%N)"; sleep 0.5; done"#,
    ]
    static let windows = [
        "powershell.exe", "-NoProfile", "-Command",
        "$i = 0; while ($true) { $i++; [Console]::Out.WriteLine(\"$i $(([Environment]::TickCount -band 0xFFFFFFFFL) "
            + "/ 1000) $([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000)\"); [Console]::Out.Flush(); "
            + "Start-Sleep -Milliseconds 500 }",
    ]

    private let process: Process
    private let state = Mutex(State())

    init(machine: String, _ arguments: [String] = linux, in environment: IntegrationEnvironment) throws {
        let process = Process()
        process.executableURL = environment.cli
        process.arguments = ["vm", "exec", machine, "--"] + arguments
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        self.process = process
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            }
            self?.receive(data, at: .now)
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            }
            self?.state.withLock { state in
                state.errors = String((state.errors + String(decoding: data, as: UTF8.self)).suffix(2000))
            }
        }
        try process.run()
    }

    private func receive(_ data: Data, at arrived: Date) {
        state.withLock { state in
            state.buffer += data
            while let end = state.buffer.firstIndex(of: UInt8(ascii: "\n")) {
                var content = state.buffer[..<end]
                // Windows PowerShell's WriteLine ends a line with CRLF.
                if content.last == UInt8(ascii: "\r") {
                    content.removeLast()
                }
                let line = String(decoding: content, as: UTF8.self)
                state.buffer.removeSubrange(...end)
                state.text += line + "\n"
                let fields = line.split(separator: " ")
                if fields.count == 3, let sequence = Int(fields[0]), let uptime = Double(fields[1]),
                    let utc = Double(fields[2])
                {
                    state.lines.append(Line(arrived: arrived, sequence: sequence, uptime: uptime, utc: utc))
                }
            }
        }
    }

    var lines: [Line] {
        state.withLock { $0.lines }
    }

    var output: String {
        state.withLock { $0.text }
    }

    // Numbered from the first without a gap; a stream that printed no line is broken too.
    var isUnbroken: Bool {
        let numbers = lines.map(\.sequence)
        guard let first = numbers.first else { return false }
        return numbers == Array(first..<first + numbers.count)
    }

    var summary: String {
        let (lines, errors) = state.withLock { ($0.lines, $0.errors) }
        let ended = process.isRunning ? "vm exec still runs" : "vm exec exited \(process.terminationStatus)"
        return "\(lines.count) lines, \(lines.first?.sequence ?? 0) to \(lines.last?.sequence ?? 0); \(ended); "
            + "its output ends \(String(output.suffix(200)).debugDescription); "
            + "its standard error ends \(String(errors.suffix(400)).debugDescription)"
    }

    // The exit status once the command ended, or nil after `limit`.
    func ended(within limit: Duration) async throws -> Int32? {
        let deadline = ContinuousClock.now + limit
        while process.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        return process.isRunning ? nil : process.terminationStatus
    }

    func stop() {
        if process.isRunning {
            process.terminate()
        }
    }
}
