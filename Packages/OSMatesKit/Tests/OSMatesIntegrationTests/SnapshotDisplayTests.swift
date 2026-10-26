import Foundation
import OSMatesDomain
import Testing

// ADR-0079 point 13: a Linux machine with a display saves and loads its memory on Virtualization.framework, whose
// restore refuses a guest that left its USB controller without a driver; such memory is refused before it is saved.
// A memory snapshot's disks boot on their own when its memory does not load.
extension IntegrationTests.Snapshots {
    func makeDisplayMachine(_ prefix: String) throws -> (name: String, id: VirtualMachineID) {
        let name = "it-\(prefix)-\(UUID().uuidString.prefix(8).lowercased())"
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let environment = try #require(environment)
        let machine = try decoder.decode(
            MachineConfiguration.self,
            from: Data(
                environment.run(
                    environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--display", "1280x800",
                    "--json"
                ).utf8))
        return (name, machine.id)
    }

    // A marker in /dev/shm lives only in memory, and the boot's identifier and the uptime go on.
    func expectMemoryReverted(_ name: String, to snapshot: String, in environment: IntegrationEnvironment) throws {
        let marker = UUID().uuidString
        _ = try environment.guestOutput(name, "sh", "-c", "echo \(marker) > /dev/shm/osmates-marker")
        let boot = try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id")
        let uptime = try #require(
            Double(try environment.guestOutput(name, "cut", "-d", " ", "-f", "1", "/proc/uptime")))
        try environment.run(environment.cli, "snapshot", "create", name, "--name", snapshot, "--memory")
        _ = try environment.guestOutput(name, "rm", "/dev/shm/osmates-marker")
        let mark = try environment.lastEvent(of: name)

        try environment.run(environment.cli, "snapshot", "revert", name, snapshot)

        #expect(try environment.guestOutput(name, "cat", "/dev/shm/osmates-marker") == marker, "\(snapshot)")
        #expect(try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id") == boot, "\(snapshot)")
        let later = try #require(Double(try environment.guestOutput(name, "cut", "-d", " ", "-f", "1", "/proc/uptime")))
        #expect(later >= uptime, "\(snapshot): \(uptime) s before, \(later) s after")
        #expect(try environment.event("The saved memory did not load", of: name, after: mark) == nil, "\(snapshot)")
    }

    @Test(.timeLimit(.minutes(20)))
    func revertsAMachineWithADisplayToItsMemory() async throws {
        let environment = try #require(environment)
        let (name, _) = try makeDisplayMachine("display-memory")
        defer { environment.remove(name) }
        try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
        try expectMemoryReverted(name, to: "closed", in: environment)

        // The revert started a new worker; this one has the window open, and then the display another size.
        try await environment.stopsAndWaits(name)
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                (try? environment.run(environment.cli, "vm", "start", name, "--wait", "agent")) != nil
            })
        try expectMemoryReverted(name, to: "open", in: environment)
        try environment.run(environment.cli, "vm", "resize", name, "1024x768")
        try expectMemoryReverted(name, to: "resized", in: environment)
        let screen = environment.workDirectory.appending(path: "\(name).png")
        try environment.run(environment.cli, "vm", "screenshot", name, "--output", screen.path)
        let png = try Data(contentsOf: screen)
        #expect(png[16..<20].reduce(0) { $0 << 8 | Int($1) } == 1024, "the snapshot's display came back")
    }

    @Test(.timeLimit(.minutes(15)))
    func refusesTheMemoryOfAGuestThatLeftItsUSBControllerWithoutADriver() async throws {
        let environment = try #require(environment)
        let (name, _) = try makeDisplayMachine("usb-driver")
        defer { environment.remove(name) }
        try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
        let drivers = "/sys/bus/pci/drivers/xhci_hcd"
        let controller = try environment.guestOutput(
            name, "sh", "-c", "basename \"$(ls -d \(drivers)/0000:* | head -n 1)\"")

        _ = try environment.guestOutput(name, "sh", "-c", "echo \(controller) > \(drivers)/unbind")
        let refusal = environment.failure(["snapshot", "create", name, "--name", "unbound", "--memory"])
        #expect(
            refusal?.contains(
                "\(name)'s memory cannot be saved: \(SavedMemoryRefusal.controllersWithoutDriver([controller]))")
                == true, "\(refusal ?? "it was saved")")
        #expect(try listed(name, in: environment).isEmpty, "nothing was saved")

        _ = try environment.guestOutput(name, "sh", "-c", "echo \(controller) > \(drivers)/bind")
        try environment.run(environment.cli, "snapshot", "create", name, "--name", "bound", "--memory")
        #expect(try listed(name, in: environment).map(\.includesMemory) == [true])
    }

    // The seed's first-boot script rewrote GRUB's menu and froze it into place, and the guest itself reads the new one.
    func waitForTheSeed(_ name: String, in environment: IntegrationEnvironment) throws {
        _ = try environment.guestOutput(
            name, "sh", "-c", "cloud-init status --wait > /dev/null; grep -q console=hvc0 /boot/grub/grub.cfg")
    }

    // GRUB booted the seed's menu from the disk, not the image's (ADR-0073 point 7).
    func expectTheSeedsMenu(_ name: String, in environment: IntegrationEnvironment, _ comment: String) throws {
        let arguments = try environment.guestOutput(name, "cat", "/proc/cmdline").split(separator: " ")
        #expect(
            arguments.filter { $0.hasPrefix("console=") } == ["console=hvc0", "console=tty0"],
            "\(comment): \(arguments)")
    }

    // Right after the first boot: the snapshot's disk boots without its memory, which is spoilt here as a macOS update
    // may make it unreadable. Three machines, one after another.
    @Test(.timeLimit(.minutes(30)))
    func bootsAMemorySnapshotsDisksWhenItsMemoryDoesNotLoad() async throws {
        let environment = try #require(environment)
        for round in 1...3 {
            let (name, id) = try makeDisplayMachine("cold-\(round)")
            defer { environment.delete(name) }
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            try waitForTheSeed(name, in: environment)
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "first-boot", "--memory")
            let snapshot = try #require(try listed(name, in: environment).first)
            let bundle = MachineBundle(library: IntegrationTests.CloudImages.library, id: id)
            let state = try FileHandle(forWritingTo: bundle.snapshot(snapshot.id).savedState.virtualizationState)
            try state.write(contentsOf: Data(count: 1 << 16))
            try state.close()
            let mark = try environment.lastEvent(of: name)

            try environment.run(environment.cli, "snapshot", "revert", name, "first-boot")

            // Without the freeze of the seed and of the flush, one such boot in four sat at GRUB's prompt, and the
            // others booted the image's menu.
            #expect(
                try await environment.eventually(timeout: .seconds(120), every: .seconds(2)) {
                    try environment.info(of: name).agent?.guest != nil
                }, "round \(round): the disk did not boot to the agent")
            #expect(
                try environment.event("The machine started from its disk instead", of: name, after: mark) != nil,
                "round \(round)")
            try expectTheSeedsMenu(name, in: environment, "round \(round)")
        }
    }

    // The person's pause holds the guest, so its snapshot is taken without the agent's flush: only the seed's freeze
    // put the new menu where GRUB reads it.
    @Test(.timeLimit(.minutes(15)))
    func bootsTheSeedsMenuFromADiskSnapshotTakenWithoutAFlush() async throws {
        let environment = try #require(environment)
        let (name, _) = try makeDisplayMachine("seed-menu")
        defer { environment.delete(name) }
        try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
        try waitForTheSeed(name, in: environment)
        try environment.run(environment.cli, "vm", "pause", name)
        try environment.run(environment.cli, "snapshot", "create", name, "--name", "paused")
        #expect(try listed(name, in: environment).first?.isCrashConsistent == true, "nothing flushed it")

        try environment.run(environment.cli, "snapshot", "revert", name, "paused")

        #expect(
            try await environment.eventually(timeout: .seconds(120), every: .seconds(2)) {
                try environment.info(of: name).agent?.guest != nil
            }, "the disk did not boot to the agent")
        try expectTheSeedsMenu(name, in: environment, "paused")
    }
}
