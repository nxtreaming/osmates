import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport
import OSMatesTesting
import Testing

// On a disk in many pieces, a snapshot, a running clone, a throwaway run and the deletions while the machine
// writes leave no reset, no write of a second on the guest's clock for what a hold or a delete up to its return causes,
// and none of 10 seconds while a copy's guest boots or the trash removes what a delete left, and compaction puts the
// disk back in few pieces (ADR-0053). Each is a step, from disk-fragment to disk-compact, whose bounds the step table
// gives (ADR-0055). osmatesd refuses the snapshot, the clone and the snapshot's deletion without --force, as the disk
// may stall Windows; the steps then force them.
extension IntegrationTests.Windows {
    // The disk steps' snapshots; disk-snapshot leaves one for disk-snapshot-delete.
    static let diskSnapshot = "disk-"

    // The running clone's copy, which disk-clone leaves for disk-clone-boot and disk-clone-delete.
    static func copy(of name: String) -> String {
        "\(name)-copy"
    }

    static func bounds(of step: String) throws -> DiskStepBounds {
        try #require(WindowsSuitePlan.steps.first { $0.id == step }?.writes, "\(step) has no bounds in the table")
    }

    // The suite's fragmenting, whatever the disk's extents, and a stop that has osmatesd count them, as it does after
    // each stop.
    func fragmentsTheDisk(_ run: WindowsRun) async throws {
        let extents = try await run.fragmentsTheDisk()
        #expect(extents > WindowsSuitePlan.fragmentedExtents, "\(extents) extents")
        try await run.stops()
        var counted: Int?
        _ = try await run.environment.eventually(timeout: .seconds(120)) {
            counted = try diskUsage(of: run)?.layout?.extents
            return (counted ?? 0) >= DiskUsage.stallingExtents
        }
        try await run.answers()
        run.note("\(extents) extents, \(counted.map(String.init) ?? "none") counted by osmatesd")
    }

    func diskUsage(of run: WindowsRun) throws -> DiskUsage? {
        let info = try run.environment.run(run.environment.cli, "vm", "info", run.name, "--json")
        return try run.decoder.decode(MachineInfo.self, from: Data(info.utf8)).disk
    }

    // Without --force osmatesd refuses the step while its count says the disk may stall Windows; nothing is made.
    func refusesWithoutForce(_ run: WindowsRun, _ arguments: [String]) throws {
        let environment = run.environment
        guard let usage = try diskUsage(of: run), usage.mayStallWindows else {
            let extents = (try? diskUsage(of: run))?.layout.map { String($0.extents) } ?? "no"
            return run.note("not refused without --force: osmatesd counted \(extents) extents")
        }
        let refused = environment.failure(arguments)
        #expect(
            refused?.contains("while Windows runs can stall it") == true,
            "\(arguments.joined(separator: " ")) without --force: \(refused ?? "went ahead")")
    }

    func takesASnapshot(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        try await deletesSnapshots(try diskSnapshots(of: run), of: run)
        let snapshot = "\(Self.diskSnapshot)\(run.id)"
        try refusesWithoutForce(run, ["snapshot", "create", name, "--name", snapshot])
        try await checksADiskStep(
            run,
            DiskStep(name: "a snapshot", bounds: try Self.bounds(of: "disk-snapshot"), copies: true) {
                try environment.run(environment.cli, "snapshot", "create", name, "--name", snapshot, "--force")
            })
    }

    func clonesTheRunningMachine(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let copy = Self.copy(of: name)
        if try environment.virtualMachines().contains(where: { $0.name == copy }) {
            environment.delete(copy)
            try await environment.emptiesTheTrash(after: "deleting \(copy)")
        }
        try refusesWithoutForce(run, ["vm", "clone", name, copy])
        try await checksADiskStep(
            run,
            DiskStep(name: "a running clone's copy", bounds: try Self.bounds(of: "disk-clone"), copies: true) {
                try environment.run(environment.cli, "vm", "clone", name, copy, "--force")
            })
    }

    func bootsTheCopy(_ run: WindowsRun) async throws {
        let environment = run.environment
        let copy = try await hasACopy(run)
        // Before the step's window, which holds the start alone.
        try await run.keepsOneGuest(starting: copy)
        try await checksADiskStep(
            run,
            DiskStep(name: "the copy's start and stop", bounds: try Self.bounds(of: "disk-clone-boot")) {
                try environment.run(environment.cli, "vm", "start", copy, "--wait", "agent")
                try await environment.stopsAndWaits(copy)
            })
    }

    func deletesTheCopy(_ run: WindowsRun) async throws {
        let environment = run.environment
        let copy = try await hasACopy(run)
        try await checksADiskStep(
            run,
            DiskStep(name: "the copy's deletion", bounds: try Self.bounds(of: "disk-clone-delete")) {
                try environment.run(environment.cli, "vm", "delete", copy)
            })
    }

    func runsADesktopProgramInACopy(_ run: WindowsRun) async throws {
        // Before the step's window, which holds `osmates run` alone.
        try await run.keepsOneGuest(starting: nil)
        try await checksADiskStep(
            run,
            DiskStep(name: "osmates run --desktop", bounds: try Self.bounds(of: "disk-desktop-run"), copies: true) {
                try await checksADesktopRun(run.name, in: run.environment)
            })
    }

    func deletesASnapshot(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        var snapshots = try diskSnapshots(of: run)
        if snapshots.isEmpty {
            let taken = "\(Self.diskSnapshot)\(run.id)"
            try environment.run(environment.cli, "snapshot", "create", name, "--name", taken, "--force")
            run.note("it took \(taken) first")
            snapshots = [taken]
        }
        let snapshot = snapshots.removeLast()
        try await deletesSnapshots(snapshots, of: run)
        try refusesWithoutForce(run, ["snapshot", "delete", name, snapshot])
        try await checksADiskStep(
            run,
            DiskStep(name: "the snapshot's deletion", bounds: try Self.bounds(of: "disk-snapshot-delete")) {
                try environment.run(environment.cli, "snapshot", "delete", name, snapshot, "--force")
            })
    }

    // A compaction that left 15 GiB free took 4.0 extents a MiB, which `vm info` calls fragmented, and one that left 21
    // took 1.8 (ADR-0053). Leaves the machine running, its agent answering.
    func compactsTheDisk(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let disk = try run.bundle.rootDisk
        let data = try #require(try await IntegrationEnvironment.usage(of: disk).layout).compactedSize
        let room = try disk.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
        guard UInt64(max(room, 0)) >= data + DiskUsage.roomForFewPieces else {
            let more = DiskUsage.roomForFewPieces >> 30
            throw UnmetNeed(
                description: "disk-compact needs room for the disk's \(data >> 30) GiB of data and \(more) GiB more, "
                    + "so that the copy does not take the volume's last, small pieces; it has \(room >> 30) GiB free")
        }
        try await run.stops()
        // osmatesd counts a disk's pieces after a stop and after a compaction, off the request path.
        var info = ""
        #expect(
            try await environment.eventually(timeout: .seconds(120)) {
                info = try environment.run(environment.cli, "vm", "info", name)
                return info.contains("pieces on the Mac")
            }, "vm info before the compaction: \(info)")
        let compaction = try JSONDecoder().decode(
            DiskCompaction.self,
            from: Data(
                IntegrationEnvironment.run(
                    environment.cli, ["vm", "compact", name, "--json"], timeout: .seconds(3600)
                ).utf8))
        // A compacted disk is in as many pieces as a new file written in order on its volume, 1.3 to 2 a MiB on one
        // 84% full (ADR-0053), so the bound is the one `vm info` warns at.
        let compacted = try await IntegrationEnvironment.usage(of: disk)
        let free = try disk.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
        let summary = "\(compaction), \(compacted.allocated >> 20) MiB allocated, \(free >> 30) GiB free after"
        #expect(!compacted.isFragmented, "\(summary)")
        #expect(compaction.extentsBefore >= WindowsSuitePlan.fragmentedExtents)
        print("Disk writes: \(summary).")
        run.note(
            "\(compaction.extentsBefore) to \(compaction.extentsAfter) extents in "
                + IntegrationBase.duration(Double(compaction.elapsed.count) / 1000))
        #expect(
            try await environment.eventually(timeout: .seconds(120)) {
                info = try environment.run(environment.cli, "vm", "info", name)
                return !info.contains("pieces on the Mac")
            }, "vm info after the compaction: \(info)")
        try await run.answers()
        let scan = try environment.guestOutput(name, "chkdsk.exe", "C:", "/scan")
        #expect(scan.contains("found no problems"), "\(scan)")
    }

    // The copy disk-clone left, stopped, or a new one when there is none.
    func hasACopy(_ run: WindowsRun) async throws -> String {
        let (environment, name) = (run.environment, run.name)
        let copy = Self.copy(of: name)
        guard let listed = try environment.virtualMachines().first(where: { $0.name == copy }) else {
            try environment.run(environment.cli, "vm", "clone", name, copy, "--force")
            run.note("it cloned \(name) first")
            return copy
        }
        if !listed.state.isFinal {
            try await environment.stopsAndWaits(copy)
        }
        return copy
    }

    // Oldest first.
    func diskSnapshots(of run: WindowsRun) throws -> [String] {
        let listed = try run.environment.run(run.environment.cli, "snapshot", "list", run.name, "--json")
        return try run.decoder.decode([SnapshotDetails].self, from: Data(listed.utf8)).map(\.record)
            .filter { $0.name.hasPrefix(Self.diskSnapshot) }.sorted { $0.createdAt < $1.createdAt }.map(\.name)
    }

    // Before a step's window, which then holds nothing of their removal.
    func deletesSnapshots(_ snapshots: [String], of run: WindowsRun) async throws {
        guard !snapshots.isEmpty else { return }
        for snapshot in snapshots {
            try run.environment.run(run.environment.cli, "snapshot", "delete", run.name, snapshot, "--force")
        }
        try await run.environment.emptiesTheTrash(after: "deleting \(snapshots.joined(separator: ", "))")
    }

    // Once the host is quiet, with the step's own load: a window from a mark just before the step to its return and
    // the load's next pass, and for a step that deletes, one from there until the trash has removed what it left
    // (ADR-0053 point 10). The source's logs and the worker's holds are read first: PowerShell reads the logs and
    // `vm logs` the holds for up to a minute while the load runs, which would stand between the window's mark and the
    // step.
    func checksADiskStep(_ run: WindowsRun, _ step: DiskStep) async throws {
        let (environment, name) = (run.environment, run.name)
        let pieces = try await IntegrationEnvironment.extents(of: try run.bundle.rootDisk)
        let load = try await startsADiskLoad(in: name, environment)
        do {
            let mark = try marksTheSource(name, in: environment)
            let logged = try environment.holds(of: name).count
            try await environment.waitsForQuietWrites(before: step) { try writes(of: name, in: environment).writes }
            var timeline = StepTimeline(mark: try marksTheCounter(name, holds: logged, in: environment))
            let started = ContinuousClock.now
            try await step.perform()
            let returned = ContinuousClock.now
            var took = "\(returned - started)"
            try timeline.passes("the step returned", counter(of: name, in: environment))
            try await waitsForALoadPass(name, after: step.name, in: environment)
            let pass = try counter(of: name, in: environment)
            timeline.passes("the load's next pass", pass)
            var emptied: Double?
            if step.deletes {
                try await environment.emptiesTheTrash(after: step.name)
                took += ", and the trash \(ContinuousClock.now - returned) from its return,"
                let counted = try counter(of: name, in: environment)
                timeline.passes("the trash emptied", counted)
                emptied = counted
            }
            print(
                "Disk writes: \(step.name) took \(took) on a disk of \(pieces) extents; it started "
                    + "\(started - timeline.mark.asked) after the mark was asked for.")
            try await checksTheSource(
                name, since: mark, loaded: true, after: step.name, allowsResets: false, in: environment)
            try await checksTheClock(name, after: step.name, in: environment)
            let held = try checksTheCounter(name, since: timeline.mark, after: step.name, in: environment)
            var longest: [String] = []
            for window in step.bounds.windows(mark: timeline.mark.guest, pass: pass, emptied: emptied) {
                let write = try await checksTheWrites(name, in: window, on: timeline, of: step, in: environment)
                longest.append("\(write) ms in \(window.name) (\(window.limits))")
            }
            if step.copies {
                #expect(!held.isEmpty, "the worker logged no hold for \(step.name)")
            }
            let holds = held.map { "held \(StepTimeline.seconds($0)), " }.joined()
            run.note("\(pieces) extents, \(holds)longest write \(longest.joined(separator: ", "))")
        } catch {
            try? stopsTheDiskLoad(load, in: name, environment)
            throw error
        }
        try stopsTheDiskLoad(load, in: name, environment)
    }

    // The guest's counter at a step's mark and after each of its parts.
    struct StepTimeline {
        var mark: CounterMark
        var parts: [(name: String, counter: Double)] = []

        mutating func passes(_ part: String, _ counter: Double) {
            parts.append((part, counter))
        }

        func place(_ counter: Double) -> String {
            var place = "ending \(Self.seconds(counter - mark.guest)) after the mark"
            if let last = parts.last(where: { $0.counter <= counter }) {
                place += ", \(Self.seconds(counter - last.counter)) after \(last.name)"
            }
            if let next = parts.first(where: { $0.counter > counter }) {
                place += ", before \(next.name)"
            }
            return place
        }

        static func seconds(_ value: Double) -> String {
            "\((value * 10).rounded() / 10) s"
        }
    }

    // writes.txt and the writes in it, each placed on the guest's counter.
    func writes(of name: String, in environment: IntegrationEnvironment) throws -> (log: String, writes: [GuestWrite]) {
        let log = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command", "Get-Content C:\\osmates-load\\writes.txt")
        let writes = log.split(whereSeparator: \.isNewline).compactMap { line -> GuestWrite? in
            let fields = line.split(separator: " ")
            guard fields.count == 3, let took = Int(fields[1]), let at = Double(fields[2]) else { return nil }
            return GuestWrite(took: took, at: at)
        }
        return (log, writes)
    }

    // The longest write of each second in one of a step's windows, on the guest's counter, which a hold stands still.
    // Returns it, in milliseconds.
    @discardableResult
    func checksTheWrites(
        _ name: String, in window: DiskStepBounds.Window, on timeline: StepTimeline, of step: DiskStep,
        in environment: IntegrationEnvironment
    ) async throws -> Int {
        var log = ""
        var all: [GuestWrite] = []
        // A second's line is written once the next one starts.
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                (log, all) = try writes(of: name, in: environment)
                return (all.last?.at ?? 0) > window.span.upperBound
            }, "no write after \(window.name) of \(step.name)")
        let longest = try #require(window.longest(of: all), "no write in \(window.name) of \(step.name)")
        #expect(
            longest.took < window.bound,
            "a write of \(longest.took) ms on the guest's clock in \(window.name) of \(step.name), \(timeline.place(longest.at))"
        )
        print(
            "Disk writes: the longest write in \(window.name) of \(step.name) took \(longest.took) ms on the guest's "
                + "clock (\(window.limits)), \(timeline.place(longest.at)).")
        guard longest.took >= window.bound else { return longest.took }
        for write in all where window.span.contains(write.at) && write.took >= window.bound / 4 {
            print("Disk writes:   \(write.took) ms, \(timeline.place(write.at))")
        }
        Attachment.record(log, named: "\(name)-writes-\(step.name.filter(\.isLetter)).txt")
        return longest.took
    }

    // The guest's performance counter, which the load's Stopwatch reads, the host's clock before the call that read
    // it and once the call returned, and the machine's holds logged so far.
    struct CounterMark {
        var guest: Double
        var asked: ContinuousClock.Instant
        var answered: ContinuousClock.Instant
        var holds: Int
    }

    static let counter = """
        ([Diagnostics.Stopwatch]::GetTimestamp() / [Diagnostics.Stopwatch]::Frequency).ToString(\
        [Globalization.CultureInfo]::InvariantCulture)
        """

    func marksTheCounter(_ name: String, holds: Int, in environment: IntegrationEnvironment) throws -> CounterMark {
        let asked = ContinuousClock.now
        let guest = try counter(of: name, in: environment)
        return CounterMark(guest: guest, asked: asked, answered: .now, holds: holds)
    }

    func counter(of name: String, in environment: IntegrationEnvironment) throws -> Double {
        let guest = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.counter)
        return try #require(Double(guest), "\(guest)")
    }

    // The counter stands still through each hold the worker logged and runs with the host's otherwise. Each read of it
    // happened somewhere in the call that made it, which takes seconds while the guest's disk is busy. Returns the
    // holds since the mark, in seconds.
    @discardableResult
    func checksTheCounter(
        _ name: String, since mark: CounterMark, after step: String, in environment: IntegrationEnvironment
    ) throws -> [Double] {
        let asked = ContinuousClock.now
        let ran = try counter(of: name, in: environment) - mark.guest
        let answered = ContinuousClock.now
        let holds = Array(try environment.holds(of: name).dropFirst(mark.holds))
        let held = holds.reduce(0, +)
        let shortest = (asked - mark.answered) / .seconds(1)
        let longest = (answered - mark.asked) / .seconds(1)
        let host = "\(StepTimeline.seconds(shortest)) to \(StepTimeline.seconds(longest))"
        #expect(
            (shortest - held - 1...longest - held + 1).contains(ran),
            "the counter ran \(ran) s in \(host) with \(held) s held, after \(step)")
        print("Disk writes: after \(step) the guest's counter ran \(ran) s in the host's \(host), with \(held) s held.")
        return holds
    }

    // The agent sets the guest's clock after a hold that stood its counter still.
    func checksTheClock(_ name: String, after step: String, in environment: IntegrationEnvironment) async throws {
        var offset = Double.infinity
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                let guest = try environment.guestOutput(
                    name, "powershell.exe", "-NoProfile", "-Command",
                    "[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()")
                offset = abs((Double(guest) ?? 0) / 1000 - Date.now.timeIntervalSince1970)
                return offset < 2
            }, "the guest's clock is \(offset) s off after \(step)")
    }
}
