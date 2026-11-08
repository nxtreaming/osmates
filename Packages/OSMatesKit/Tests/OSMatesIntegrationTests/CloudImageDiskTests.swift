import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// On Virtualization.framework: a Debian machine whose root disk is in many pieces takes snapshots, clones and
// their deletions while it writes, each step with the Windows suite's windows and bounds, and its disk is compacted
// (ADR-0053). Whether a pause stands the guest's counter still is measured first and picks the criterion. Each clone
// boots beside the machine only with OSMATES_TWO_GUESTS=1, since that step's check is the machine's writes while the
// clone boots (ADR-0055 point 11).
extension IntegrationTests.CloudImages {
    // Random 4 KiB writes with fsync, timed on CLOCK_MONOTONIC: the longest of each second, and any error.
    static let writeLoad = """
        import os, random, time
        path, log = '/var/tmp/osmates-load.bin', '/var/tmp/osmates-writes.log'
        fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
        os.ftruncate(fd, 256 << 20)
        block = os.urandom(4096)
        second, worst = int(time.time()), 0.0
        while True:
            start = time.monotonic()
            try:
                os.pwrite(fd, block, random.randrange(65536) * 4096)
                os.fsync(fd)
            except OSError as error:
                with open(log, 'a') as out:
                    out.write('ERROR %s\\n' % error)
                continue
            worst = max(worst, time.monotonic() - start)
            if int(time.time()) != second:
                with open(log, 'a') as out:
                    out.write('%d %d\\n' % (second, worst * 1000))
                second, worst = int(time.time()), 0.0
        """

    // Each step may wait up to 5 minutes for a quiet host.
    @Test(.timeLimit(.minutes(120)))
    func holdsADebianMachineOnAFragmentedDisk() async throws {
        let environment = try #require(environment)
        let name = "it-fx21-\(UUID().uuidString.prefix(8).lowercased())"
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let machine = try decoder.decode(
            MachineConfiguration.self,
            from: Data(
                environment.run(
                    environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "2G", "--disk", "8G",
                    "--json", timeout: .seconds(2700)
                ).utf8))
        let bundle = MachineBundle(library: Self.library, id: machine.id)
        defer { environment.remove(name) }

        // The first boot grows the root file system; then its disk is fragmented on the host.
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        let marker = try environment.guestOutput(
            name, "sh", "-c", "head -c 16777216 /dev/urandom > /var/tmp/marker && sync && sha256sum < /var/tmp/marker")
        try await environment.stopsAndWaits(name)
        try IntegrationEnvironment.fragment(bundle.rootDisk, rounds: 2, writes: 100_000)
        let fragmented = try await IntegrationEnvironment.usage(of: bundle.rootDisk)
        #expect(fragmented.isFragmented, "\(fragmented)")
        print("Disk writes: the Debian disk is in \(fragmented.layout?.extents ?? 0) extents.")
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")

        // Day 0: a pause of 10 seconds against the guest's CLOCK_MONOTONIC.
        let monotonic = ["python3", "-c", "import time; print(time.monotonic())"]
        let before = try #require(Double(try environment.guestOutput(name, monotonic[0], monotonic[1], monotonic[2])))
        let paused = ContinuousClock.now
        try environment.run(environment.cli, "vm", "pause", name)
        try await Task.sleep(for: .seconds(10))
        try environment.run(environment.cli, "vm", "resume", name)
        let after = try #require(Double(try environment.guestOutput(name, monotonic[0], monotonic[1], monotonic[2])))
        let host = ContinuousClock.now - paused
        let guest = Duration.seconds(after - before)
        let standsStill = host - guest > .seconds(8)
        print("Disk writes: across a pause of 10 s the host counted \(host), the guest's CLOCK_MONOTONIC \(guest).")

        let script = Data(Self.writeLoad.utf8).base64EncodedString()
        try environment.run(
            environment.cli, "vm", "exec", name, "--", "sh", "-c",
            "echo \(script) | base64 -d > /var/tmp/osmates-load.py && "
                + "systemd-run --unit osmates-load python3 /var/tmp/osmates-load.py")
        func writes() throws -> [GuestWrite] {
            try environment.guestOutput(name, "cat", "/var/tmp/osmates-writes.log").split(whereSeparator: \.isNewline)
                .compactMap { line in
                    let fields = line.split(separator: " ")
                    guard fields.count == 2, let second = Double(fields[0]), let longest = Int(fields[1]) else {
                        return nil
                    }
                    return GuestWrite(took: longest, at: second)
                }
        }
        if !IntegrationEnvironment.allowsTwoGuests {
            print("Disk writes: no clone boots beside the machine; OSMATES_TWO_GUESTS=1 adds that step.")
        }
        for cycle in 1...3 {
            let snapshot = "fx21-\(cycle)"
            let clone = "\(name)-\(cycle)"
            defer { environment.remove(clone) }
            let steps = [
                DiskStep(name: "snapshot \(cycle)", bounds: .held) {
                    try environment.run(environment.cli, "snapshot", "create", name, "--name", snapshot)
                },
                DiskStep(name: "clone \(cycle)'s copy", bounds: .held) {
                    try environment.run(environment.cli, "vm", "clone", name, clone)
                },
                IntegrationEnvironment.allowsTwoGuests
                    ? DiskStep(name: "clone \(cycle)'s start and stop", bounds: .booting) {
                        try environment.run(environment.cli, "vm", "start", clone, "--wait", "agent")
                        try await environment.stopsAndWaits(clone)
                    } : nil,
                DiskStep(name: "clone \(cycle)'s deletion", bounds: DiskStepBounds.held.deleting) {
                    try environment.run(environment.cli, "vm", "delete", clone)
                },
                DiskStep(name: "snapshot \(cycle)'s deletion", bounds: DiskStepBounds.held.deleting) {
                    try environment.run(environment.cli, "snapshot", "delete", name, snapshot)
                },
            ].compactMap(\.self)
            func second() throws -> Double {
                try #require(Double(try environment.guestOutput(name, "date", "+%s")))
            }
            for step in steps {
                if standsStill {
                    try await environment.waitsForQuietWrites(before: step, writes)
                }
                // The load logs every second, so the second after the step's return stands for its next pass.
                let mark = try second() - 1
                try await step.perform()
                let pass = try second() + 1
                var emptied: Double?
                if step.deletes {
                    try await environment.emptiesTheTrash(after: step.name)
                    emptied = try second() + 1
                }
                // A window's last second is written once the next one starts.
                try await Task.sleep(for: .seconds(2))
                let logged = try writes()
                for window in step.bounds.windows(mark: mark, pass: pass, emptied: emptied) {
                    let longest = window.longest(of: logged)?.took ?? 0
                    if standsStill {
                        #expect(
                            longest < window.bound,
                            "a write of \(longest) ms on the guest's clock in \(window.name) of \(step.name)")
                    }
                    print(
                        "Disk writes: the longest write in \(window.name) of \(step.name) took \(longest) ms on the guest's "
                            + "clock (\(window.limits)).")
                }
            }
        }
        try environment.run(environment.cli, "vm", "exec", name, "--", "systemctl", "stop", "osmates-load")

        let log = try environment.guestOutput(name, "cat", "/var/tmp/osmates-writes.log")
        #expect(!log.contains("ERROR"), "\(log.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("ERROR") })")
        let longest = try writes().map(\.took).max() ?? 0
        let kernel = try environment.guestOutput(name, "dmesg")
        #expect(!kernel.contains("blocked for more than"), "a hung task")
        #expect(!kernel.contains("I/O error"), "an I/O error")
        let holds = try environment.holds(of: name)
        #expect(holds.count >= 6, "a hold for each snapshot and each clone: \(holds)")
        #expect(holds.allSatisfy { $0 < 60 }, "\(holds)")
        print("Disk writes: pauses of \(holds) s; the longest write took \(longest) ms on the guest's clock.")

        try await environment.stopsAndWaits(name)
        let compaction = try JSONDecoder().decode(
            DiskCompaction.self,
            from: Data(
                IntegrationEnvironment.run(environment.cli, ["vm", "compact", name, "--json"], timeout: .seconds(1800))
                    .utf8))
        let compacted = try await IntegrationEnvironment.usage(of: bundle.rootDisk)
        print("Disk writes: \(compaction).")
        #expect(compaction.extentsAfter < compaction.extentsBefore)
        #expect(!compacted.isFragmented, "\(compaction)")
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(try environment.guestOutput(name, "sh", "-c", "sha256sum < /var/tmp/marker") == marker)

        // A clone of the stopped machine shares its disk until its first start pays the split.
        try await environment.stopsAndWaits(name)
        let shared = "\(name)-shared"
        defer { environment.remove(shared) }
        let clone = try decoder.decode(
            MachineConfiguration.self,
            from: Data(environment.run(environment.cli, "vm", "clone", name, shared, "--json").utf8))
        let cloneDisk = MachineBundle(library: Self.library, id: clone.id).rootDisk
        #expect(try IntegrationEnvironment.fullClones(of: cloneDisk) == 2)
        try environment.run(environment.cli, "vm", "start", shared, "--wait", "agent")
        #expect(try IntegrationEnvironment.fullClones(of: cloneDisk) == 1)
        #expect(try IntegrationEnvironment.fullClones(of: bundle.rootDisk) == 1)
        let separation = try environment.run(environment.cli, "vm", "logs", shared, "--source", "worker")
        #expect(
            separation.contains("\(cloneDisk.lastPathComponent) shared its data with a clone; splitting it took"),
            "\(separation.suffix(2000))")
    }
}
