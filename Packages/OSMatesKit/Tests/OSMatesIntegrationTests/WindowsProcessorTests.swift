import Foundation
import OSMatesDomain
import Synchronization
import Testing

// What Windows makes of the engine's processors, and what vm_info tells of its activity (ADR-0076).
extension IntegrationTests.Windows {
    // One processor package of identical cores, a core for each vCPU, with each core's level 1 caches and one
    // level 2 they share, from the PPTT and SMBIOS's caches, whose level 1 sizes are the socket's totals, and a DBG2
    // but no IORT.
    func describesItsProcessors(_ run: WindowsRun) throws {
        let count = try run.configuration().cpuCount
        let caches = try VCPUCaches.current()
        let seen = try WindowsProcessors.read(run.name, in: run.environment)
        let every = count == 64 ? UInt64.max : UInt64(1) << count - 1
        #expect(seen.processors == 1 && seen.cores == count && seen.logicalProcessors == count, "\(seen)")
        #expect(seen.l2CacheSize == caches.l2.kibibytes, "\(seen) \(caches)")
        #expect(
            seen.caches.sorted()
                == [count * caches.l1Data.kibibytes, count * caches.l1Instruction.kibibytes, caches.l2.kibibytes]
                .sorted(),
            "\(seen) \(caches)")

        #expect(seen.packages == [every], "\(seen.relations)")
        let cores = seen.coreRelations
        #expect(cores.count == count, "\(seen.relations)")
        #expect(cores.allSatisfy { $0.flags == 0 && $0.efficiencyClass == 0 }, "\(seen.relations)")
        #expect(Set(cores.map(\.mask)) == Set((0..<count).map { UInt64(1) << $0 }), "\(seen.relations)")
        func cache(_ level: Int, _ type: Int, _ cache: VCPUCaches.Cache, _ mask: UInt64) -> WindowsProcessors.Cache {
            WindowsProcessors.Cache(
                level: level, type: type, size: cache.size, ways: cache.ways, lineSize: cache.lineSize, mask: mask)
        }
        let expected =
            cores.flatMap { [cache(1, 2, caches.l1Data, $0.mask), cache(1, 1, caches.l1Instruction, $0.mask)] }
            + [cache(2, 0, caches.l2, every)]
        let listed = seen.cacheRelations
        #expect(listed.count == expected.count && expected.allSatisfy(listed.contains), "\(seen.relations)")

        #expect(seen.tables.contains("PPTT") && seen.tables.contains("DBG2"), "\(seen.tables)")
        #expect(!seen.tables.contains("IORT"), "\(seen.tables)")
        print(
            "Windows sees \(seen.cores) cores of \(seen.processors) processor, tables \(seen.tables.joined(separator: " "))."
        )
    }

    // While a thread spins on every vCPU vm_info's guest CPU is at least 70 percent and follows Windows' own
    // GetSystemTimes, it falls by 40 points once they stop, and a snapshot's hold reads as idle. The script marks its
    // phases on its output, which vm exec streams, so the readings are timed by when the marks arrive.
    func reportsActivity(_ run: WindowsRun) async throws {
        let (name, environment) = (run.name, run.environment)
        let count = try run.configuration().cpuCount
        let script = """
            \(WindowsProcessors.type)
            function Mark($m) { [Console]::Out.WriteLine('OSMATES-' + $m + ' ' + [OSMatesProcessors]::Times()); \
            [Console]::Out.Flush() }
            [OSMatesProcessors]::Spin(\(count), 40000); Mark BUSY
            Start-Sleep -Seconds 5; Mark BUSY5; Start-Sleep -Seconds 30; Mark BUSY35
            Start-Sleep -Seconds 15; Mark QUIET; Start-Sleep -Seconds 30; Mark QUIET30
            """
        let marks = Mutex<[String: (seen: ContinuousClock.Instant, times: [Double])]>([:])
        let pending = Mutex(Data())
        let output = Pipe()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            let now = ContinuousClock.now
            let lines = pending.withLock { buffer in
                buffer.append(data)
                var lines: [String] = []
                while let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    lines.append(String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self))
                    buffer.removeSubrange(buffer.startIndex...end)
                }
                return lines
            }
            for line in lines {
                guard let match = line.firstMatch(of: /OSMATES-(\w+) (\d+) (\d+) (\d+)/) else { continue }
                let times = [match.output.2, match.output.3, match.output.4].compactMap { Double($0) }
                marks.withLock { $0[String(match.output.1)] = (now, times) }
            }
        }
        let process = Process()
        process.executableURL = environment.cli
        process.arguments = ["vm", "exec", name, "--", "powershell.exe", "-NoProfile", "-Command", script]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            output.fileHandleForReading.readabilityHandler = nil
            if process.isRunning { process.terminate() }
        }

        typealias Reading = (at: ContinuousClock.Instant, answered: ContinuousClock.Instant, activity: MachineActivity?)
        var readings: [Reading] = []
        func read(for duration: Duration, every interval: Duration = .seconds(5), until done: () -> Bool = { false })
            async throws
        {
            let end = ContinuousClock.now + duration
            while ContinuousClock.now < end, !done() {
                let asked = ContinuousClock.now
                let activity = try environment.info(of: name).activity
                readings.append((asked, ContinuousClock.now, activity))
                try await Task.sleep(for: interval)
            }
        }
        try await read(for: .seconds(240)) { marks.withLock { $0["QUIET30"] != nil } || !process.isRunning }
        let seen = marks.withLock { $0 }
        try #require(seen["QUIET30"] != nil, "the script's marks: \(seen.keys.sorted())")
        let busyStart = try #require(seen["BUSY"]?.seen)

        // Windows' busy share between two marks: kernel time holds idle time.
        func guestShare(_ from: String, _ to: String) throws -> Double {
            let (first, last) = (try #require(seen[from]?.times), try #require(seen[to]?.times))
            try #require(first.count == 3 && last.count == 3)
            return 1 - (last[0] - first[0]) / ((last[1] - first[1]) + (last[2] - first[2]))
        }
        func activities(_ range: ClosedRange<Double>, after start: ContinuousClock.Instant) -> [MachineActivity] {
            readings.filter { range.contains(($0.at - start) / .seconds(1)) }.compactMap(\.activity)
        }
        func mean(_ values: [MachineActivity]) -> Double {
            values.compactMap(\.guestBusy).reduce(0, +) / Double(max(values.count, 1))
        }
        let busy = activities(15...35, after: busyStart)
        let quiet = activities(60...80, after: busyStart)
        try #require(busy.count >= 3 && quiet.count >= 3, "\(readings)")
        let (busyShare, quietShare) = (try guestShare("BUSY5", "BUSY35"), try guestShare("QUIET", "QUIET30"))

        // A snapshot with memory holds every vCPU at the gate while the memory is written and the disk copied. Each of
        // the meter's figures covers its `elapsed` up to when it was made, every 5 s; read every second, a new figure
        // was made after the reading before it was asked and before the reading that first shows it answered. Only
        // the figures whose time can overlap the hold, from the snapshot's start until `snapshot create` returns, are
        // the hold's: Windows' own work after it is not.
        let snapshot = "activity-\(UUID().uuidString.prefix(8).lowercased())"
        let snapshotStart = ContinuousClock.now
        let creating = Task.detached {
            _ = try environment.run(environment.cli, "snapshot", "create", name, "--name", snapshot, "--memory")
            return ContinuousClock.now
        }
        defer { _ = try? environment.run(environment.cli, "snapshot", "delete", name, snapshot) }
        let before = readings.count
        do {
            try await read(for: .seconds(20), every: .seconds(1))
        } catch {
            // The deferred delete needs the snapshot to exist.
            _ = try? await creating.value
            throw error
        }
        let snapshotEnd = try await creating.value
        var figures: [(after: ContinuousClock.Instant, by: ContinuousClock.Instant, activity: MachineActivity)] = []
        for index in readings.indices.dropFirst(max(before, 1)) {
            guard let activity = readings[index].activity, activity != readings[index - 1].activity else { continue }
            figures.append((readings[index - 1].at, readings[index].answered, activity))
        }
        let held = figures.filter { figure in
            let elapsed = Duration.milliseconds(figure.activity.elapsed.count)
            return figure.by > snapshotStart && figure.after - elapsed < snapshotEnd
        }.map(\.activity)
        let after = figures.filter { !held.contains($0.activity) }.compactMap(\.activity.guestBusy)

        print(
            "Windows' guest CPU: busy \(mean(busy)) against GetSystemTimes' \(busyShare), quiet \(mean(quiet)) against "
                + "\(quietShare), during a snapshot of \(snapshotEnd - snapshotStart) \(held.compactMap(\.guestBusy)), after it "
                + "\(after). Mac CPU busy \(busy.map(\.macCPU)), "
                + "watts busy \(busy.map(\.watts)) and quiet \(quiet.map(\.watts)).")
        Attachment.record(
            readings.map { "\($0.at) to \($0.answered) \(String(describing: $0.activity))" }.joined(separator: "\n"),
            named: "\(name)-activity.txt")
        #expect(mean(busy) >= 0.7 && abs(mean(busy) - busyShare) <= 0.1, "\(busy)")
        #expect(mean(quiet) <= mean(busy) - 0.4 && abs(mean(quiet) - quietShare) <= 0.15, "\(quiet)")
        #expect(!held.isEmpty && held.allSatisfy { ($0.guestBusy ?? 1) <= mean(quiet) + 0.1 }, "\(held)")
        #expect(
            (busy + quiet).allSatisfy { $0.guestCPUs == count && (4_000...7_000).contains($0.elapsed.count) },
            "\(readings)")
    }
}
