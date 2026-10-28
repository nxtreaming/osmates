import Darwin
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// Only cycles that start on a calm Mac count toward the 10 s gate (ADR-0064 point 23).
extension IntegrationTests.Windows {
    static let loopMemory: UInt64 = 8 << 30
    static let loopGate = 10.0

    struct LoopCycle: Codable {
        var index: Int
        var host: HostMemorySample
        var swapinsDuringSnapshot: UInt64
        var swapinsDuringRevert: UInt64
        var snapshotSeconds: Double
        // Until `snapshot revert` returned, with the new worker launched, and until the machine ran again.
        var revertCommandSeconds: Double
        var revertSeconds: Double
        var agentSeconds: Double
        // From the worker's lines: the memory written and the hold, the snapshot before the revert's hold, and the
        // restore in the new worker.
        var savedMebibytes: Int?
        var holdSeconds: Double?
        var beforeRevertHoldSeconds: Double?
        var restoredMebibytes: Int?
        var restoreSeconds: Double?

        var counts: Bool { host.counts }
    }

    struct LoopReport: Codable {
        var machine: String
        var memorySize: UInt64
        var policy: SnapshotPolicy
        var cycles: [LoopCycle]
    }

    func revertsToMemoryInARow(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let cycles = IntegrationEnvironment.setting("OSMATES_MEMORY_SNAPSHOT_CYCLES").flatMap { Int($0) } ?? 50
        try #require(cycles >= 1, "OSMATES_MEMORY_SNAPSHOT_CYCLES must be at least 1, not \(cycles)")
        let configuration = try MachineConfiguration.decode(Data(contentsOf: try run.bundle.configuration))
        #expect(
            configuration.snapshotPolicy == .standard,
            "the loop times the standard policy's revert, not \(configuration.snapshotPolicy)")
        let resized = configuration.memorySize != Self.loopMemory
        if resized {
            try await setsTheMemory(of: run, to: Self.loopMemory)
        }
        func snapshots() throws -> [SnapshotRecord] {
            try run.decoder.decode(
                [SnapshotDetails].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8)
            ).map(\.record)
        }
        let before = Set(try snapshots().map(\.id))
        var report = LoopReport(
            machine: name, memorySize: Self.loopMemory, policy: configuration.snapshotPolicy, cycles: [])
        var failure: (any Error)?
        do {
            try await opensNotepad(on: name, in: environment)
            for index in 1...cycles {
                report.cycles.append(try await revertsToMemory(run, cycle: index))
                if index % 10 == 0 {
                    try await environment.emptiesTheTrash(after: "cycle \(index) of memory-snapshot-loop")
                }
            }
        } catch {
            failure = error
        }
        _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
        for snapshot in (try? snapshots()) ?? [] where !before.contains(snapshot.id) {
            _ = try? environment.run(environment.cli, "snapshot", "delete", name, snapshot.id.uuidString)
        }
        if let data = try? JSONEncoder().encode(report) {
            Attachment.record(data, named: "memory-snapshot-loop.json")
        }
        Self.judges(report, of: cycles)
        if resized {
            do {
                try await setsTheMemory(of: run, to: configuration.memorySize)
            } catch {
                failure = failure ?? error
            }
        }
        try await environment.emptiesTheTrash(after: "memory-snapshot-loop")
        if let failure { throw failure }
    }

    // With the machine stopped, then at its desktop again; a failed cycle can leave it stopped.
    func setsTheMemory(of run: WindowsRun, to size: UInt64) async throws {
        let (environment, name) = (run.environment, run.name)
        if try status(of: name, in: environment)?.state.isFinal != true {
            try await environment.stopsAndWaits(name)
        }
        try environment.run(environment.cli, "vm", "set", name, "--memory", "\(size >> 20)M")
        try await run.startsAlone(name, "--wait", "agent")
        try await run.showsTheDesktop()
    }

    func opensNotepad(on name: String, in environment: IntegrationEnvironment) async throws {
        _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
        _ = try environment.exec(
            name, ["explorer.exe", "shell:AppsFolder\\Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"],
            options: ["--desktop"])
        _ = try await notepadsDocument(name, in: environment)
        _ = try await turnsNotepadsSpellCheckOff(name, in: environment)
    }

    // Into Notepad's document, emptied and focused first; returns what the focused Notepad then holds, and what the
    // focus action said.
    func typedInNotepad(_ text: String, on name: String, in environment: IntegrationEnvironment) async throws
        -> (text: String, focus: String)
    {
        let document = try await notepadsDocument(name, in: environment)
        _ = try environment.act(name, document.ref, "set-value", "")
        let focus = try environment.act(name, document.ref, "focus")
        try environment.run(environment.cli, "vm", "type", name, "--method", "keys", text)
        return (try await settledText(of: document, in: name, environment: environment), focus)
    }

    // One cycle: Notepad's text, the snapshot, a marker, the revert, the agent's answer, then the checks of
    // `memory-snapshot` and the snapshot deleted.
    func revertsToMemory(_ run: WindowsRun, cycle index: Int) async throws -> LoopCycle {
        let (environment, name) = (run.environment, run.name)
        let marker = "C:\\Users\\Public\\after-memory-snapshot-\(index).txt"
        let host = try HostMemorySample.read()
        let cycleStarted = Date.now
        let text = SeededText.printable(count: 100, seed: UInt64(6600 + 2 * index))
        let typed = try await typedInNotepad(text, on: name, in: environment).text
        #expect(typed == text, "cycle \(index), typed before the snapshot: \(Self.firstDifference(typed, text))")
        let size = try shownSize(of: name, in: environment)
        let generationBefore = try generation(of: name, in: environment)
        let uptime = try #require(Int64(powerLog("[Environment]::TickCount", of: name, in: environment)))
        let snapshotName = "memory-loop-\(run.id)-\(index)"
        let clock = ContinuousClock()

        let swapinsBeforeSnapshot = try HostMemorySample.read().swapins
        let saving = clock.now
        let created = try environment.run(
            environment.cli, "snapshot", "create", name, "--name", snapshotName, "--memory")
        let saved = clock.now - saving
        let swapinsAfterSnapshot = try HostMemorySample.read().swapins
        #expect(created.contains("memory"), "cycle \(index): \(created)")
        try environment.run(environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "echo after>\(marker)")

        try await run.keepsOneGuest(starting: name)
        let mark = try environment.lastEvent(of: name)
        let reverting = clock.now
        try environment.run(environment.cli, "snapshot", "revert", name, snapshotName)
        let returned = clock.now - reverting
        // The new worker splits the disk and reads the memory after the command returned.
        try #require(
            try await environment.eventually(timeout: .seconds(120), every: .milliseconds(100)) {
                try status(of: name, in: environment)?.state == .running
            }, "cycle \(index): the machine did not run again after its revert")
        let reverted = clock.now - reverting
        let swapinsAfterRevert = try HostMemorySample.read().swapins
        var answered = Duration.zero
        #expect(
            try await environment.eventually(timeout: .seconds(120)) {
                let listing = try environment.guestOutput(name, "cmd.exe", "/c", "dir /b C:\\Users\\Public")
                answered = clock.now - reverting
                return !listing.contains("after-memory-snapshot-\(index).txt")
            }, "cycle \(index): the restored guest's disk and memory")

        let resumed = try #require(Int64(powerLog("[Environment]::TickCount", of: name, in: environment)))
        let since = Int64((clock.now - reverting) / .milliseconds(1))
        #expect(
            resumed >= uptime && resumed - uptime < since + 30_000,
            "cycle \(index): uptime \(uptime) ms, then \(resumed) ms")
        let generationAfter = try generation(of: name, in: environment)
        #expect(
            generationAfter.count == 47 && generationAfter != generationBefore,
            "cycle \(index): the VM generation \(generationBefore), then \(generationAfter)")
        let kept = try await settledText(
            of: try await notepadsDocument(name, in: environment), in: name, environment: environment)
        #expect(kept == text, "cycle \(index), Notepad after the revert: \(Self.firstDifference(kept, text))")
        let more = SeededText.printable(count: 100, seed: UInt64(6601 + 2 * index))
        let (after, focus) = try await typedInNotepad(more, on: name, in: environment)
        if after != more {
            let went = recordsWhereTheKeysWent(name, after: mark, since: cycleStarted, in: environment)
            let difference = Self.firstDifference(after, more)
            Issue.record("cycle \(index), typed after the revert: \(difference); the focus action: \(focus); \(went)")
        }
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                let utc = try powerLog("[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()", of: name, in: environment)
                return abs((Int64(utc) ?? 0) - Int64(Date.now.timeIntervalSince1970 * 1000)) < 2000
            }, "cycle \(index): the guest's clock set again")
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                let address = try powerLog(
                    "(Get-NetIPAddress -AddressFamily IPv4 -InterfaceAlias Ethernet* -ErrorAction Stop).IPAddress",
                    of: name, in: environment)
                return !address.isEmpty && !address.hasPrefix("169.254.")
            }, "cycle \(index): the network after the link's bounce")
        #expect(try shownSize(of: name, in: environment) == size, "cycle \(index): the display's size")
        try environment.run(environment.cli, "snapshot", "delete", name, snapshotName)

        // The snapshot's worker logged its save and hold, and the revert turned it off.
        let lines = (try? environment.workersLog(of: name, since: cycleStarted)) ?? []
        let holds = lines.compactMap {
            $0.firstMatch(of: /The snapshot held \S+ for ([0-9.]+) s, ([0-9.]+) s of it saving its memory/)
                .flatMap { match in Double(match.1).map { (seconds: $0, saving: Double(match.2) ?? 0) } }
        }
        let restore = lines.lazy.compactMap {
            $0.firstMatch(of: /Restored \S+ from memory saved .+, (\d+) MiB, the GIC through its \S+, in ([0-9.]+) s/)
        }.first
        let cycle = LoopCycle(
            index: index, host: host,
            swapinsDuringSnapshot: swapinsAfterSnapshot &- swapinsBeforeSnapshot,
            swapinsDuringRevert: swapinsAfterRevert &- swapinsAfterSnapshot,
            snapshotSeconds: saved / .seconds(1), revertCommandSeconds: returned / .seconds(1),
            revertSeconds: reverted / .seconds(1),
            agentSeconds: answered / .seconds(1),
            savedMebibytes: lines.lazy.compactMap { $0.firstMatch(of: /Saved \S+'s memory, (\d+) MiB written/) }
                .first.flatMap { Int($0.1) },
            holdSeconds: holds.first { $0.saving > 0 }?.seconds,
            beforeRevertHoldSeconds: holds.first { $0.saving == 0 }?.seconds,
            restoredMebibytes: restore.flatMap { Int($0.1) }, restoreSeconds: restore.flatMap { Double($0.2) })
        print(
            "memory-snapshot-loop cycle \(index): snapshot \(saved), revert \(reverted) (the command \(returned)), "
                + "agent \(answered); "
                + "\(host.summary)\(cycle.counts ? "" : ", not counted")")
        return cycle
    }

    // Any functional error has failed the step already. The 10 s gate is judged once 9 in 10 cycles counted.
    static func judges(_ report: LoopReport, of planned: Int) {
        let all = report.cycles
        let counted = all.filter(\.counts)
        for (label, cycles) in [("all", all), ("counted", counted)] {
            print(
                "memory-snapshot-loop, \(label) \(cycles.count) of \(planned) cycles: snapshot "
                    + "\(spread(cycles.map(\.snapshotSeconds))); revert \(spread(cycles.map(\.revertSeconds))); "
                    + "agent \(spread(cycles.map(\.agentSeconds))).")
        }
        let needed = planned - planned / 10
        guard counted.count >= needed else {
            let excluded = all.filter { !$0.counts }.map {
                "cycle \($0.index): \($0.host.summary), \($0.swapinsDuringSnapshot) swap-ins during the snapshot and "
                    + "\($0.swapinsDuringRevert) during the revert"
            }
            withKnownIssue("ADR-0064 point 23: the 10 s gate needs a calmer Mac") {
                let counts = "\(counted.count) of \(all.count) cycles counted, \(needed) needed"
                Issue.record("the gate was not judged: \(counts); excluded \(excluded.joined(separator: "; "))")
            }
            return
        }
        for cycle in counted where cycle.snapshotSeconds >= loopGate || cycle.revertSeconds >= loopGate {
            let took = String(
                format: "%.2f s to snapshot and %.2f s to revert", cycle.snapshotSeconds, cycle.revertSeconds)
            Issue.record("cycle \(cycle.index) counted and took \(took); \(cycle.host.summary)")
        }
    }

    // Median, p95 and maximum, by nearest rank.
    static func spread(_ values: [Double]) -> String {
        let sorted = values.sorted()
        guard let largest = sorted.last else { return "none" }
        func rank(_ share: Double) -> Double {
            sorted[max(0, Int((share * Double(sorted.count)).rounded(.up)) - 1)]
        }
        return String(format: "median %.2f s, p95 %.2f s, max %.2f s", rank(0.5), rank(0.95), largest)
    }
}

// The Mac's load and memory at a moment, and its swap-ins since its boot, from vm_stat (ADR-0064 point 23).
struct HostMemorySample: Codable, Sendable {
    static let calmLoad = 8.0
    static let spareNeeded: UInt64 = 8 << 30

    var load: Double
    // Free, inactive, speculative and purgeable pages.
    var spareBytes: UInt64
    var swapUsedBytes: UInt64
    var swapins: UInt64

    var counts: Bool { load <= Self.calmLoad && spareBytes >= Self.spareNeeded }

    var summary: String {
        String(
            format: "load %.2f, %.1f GiB spare, %.1f GiB of swap", load, Double(spareBytes) / Double(1 << 30),
            Double(swapUsedBytes) / Double(1 << 30))
    }

    static func read() throws -> HostMemorySample {
        var loads = [Double](repeating: 0, count: 1)
        guard getloadavg(&loads, 1) == 1 else { throw CommandFailure(command: "getloadavg", output: "no load") }
        let load = loads[0]
        let pages = try HostMemorySqueeze.PageCounts.read()
        let spare =
            (pages["Pages free"] + pages["Pages inactive"] + pages["Pages speculative"] + pages["Pages purgeable"])
            * pages.pageSize
        return HostMemorySample(
            load: load, spareBytes: spare, swapUsedBytes: try HostMemorySqueeze.swapUsed(), swapins: pages["Swapins"])
    }
}
