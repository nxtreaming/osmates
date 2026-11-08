import Foundation
import OSMatesDomain
import Testing

// Ubuntu's cloud-init has growpart and resize_rootfs off, so the agent grows `/` there too (ADR-0088).
extension IntegrationTests.CloudImages {
    static let gibibyte: UInt64 = 1 << 30

    @Test(.timeLimit(.minutes(30)), arguments: ["debian-13", "ubuntu-26.04", "fedora-44"])
    func growsTheDiskAndTheRootFileSystem(from image: String) async throws {
        let environment = try #require(environment)
        let name = "it-grow-\(image.prefix { $0 != "-" })-\(UUID().uuidString.prefix(8).lowercased())"
        let copy = "\(name)-before"
        try environment.run(
            environment.cli, "vm", "create", name, "--image", image, "--memory", "2G", "--disk", "32G",
            timeout: .seconds(2700))
        defer {
            environment.remove(copy)
            environment.remove(name)
        }
        func rootSize() throws -> UInt64 {
            let size = try environment.guestOutput(name, "findmnt", "-bno", "SIZE", "/")
            let free = try environment.guestOutput(name, "df", "-B1", "--output=size", "/")
            print("Disk growth \(image): findmnt / \(size), df \(free.split(separator: "\n").last ?? "").")
            return try #require(UInt64(size))
        }

        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        let before = try rootSize()
        let agentGrows = image == "ubuntu-26.04"
        if agentGrows {
            _ = try environment.guestOutput(
                name, "/bin/sh", "-c",
                "printf 'growpart:\\n  mode: \"off\"\\nresize_rootfs: false\\n' > /etc/cloud/cloud.cfg.d/99-st01.cfg")
        }
        try environment.run(environment.cli, "snapshot", "create", name, "--name", "before")
        let running = environment.failure(["vm", "set", name, "--disk", "40G"])
        #expect(
            running?.contains("\(name) runs, and a disk grows only while its machine is stopped.") == true
                && running?.contains("To shut down \(name): osmates vm stop \(name)") == true,
            "\(running ?? "it grew a running machine's disk")")
        try await environment.stopsAndWaits(name)

        let started = ContinuousClock.now
        let grew: String
        if image == "debian-13" {
            // As an agent with the operator profile: the lease and its session's snapshot, then the job (ADR-0077).
            let session = try MCPSession(environment: environment, machine: name, profile: .operator)
            grew = MCPSession.text(
                of: try session.call("vm_grow_disk", ["vm": name, "size_gib": 40, "wait_seconds": 30]))
            session.close()
        } else {
            grew = try environment.run(environment.cli, "vm", "set", name, "--disk", "40G")
        }
        let took = ContinuousClock.now - started
        print("Disk growth \(image): \(grew.trimmingCharacters(in: .whitespacesAndNewlines)) (\(took) with the CLI)")
        #expect(grew.contains("Grew the disk of \(name) to 40 GiB"), "\(grew)")
        #expect(took < .seconds(10), "the job took \(took)")
        #expect(try environment.info(of: name).configuration?.partitionGrowth == .pending(40 * Self.gibibyte))
        let smaller = environment.failure(["vm", "set", name, "--disk", "32G"])
        #expect(smaller?.contains("A disk only grows: \(name)'s is 40 GiB.") == true, "\(smaller ?? "it shrank")")

        let mark = try environment.lastEvent(of: name)
        let startedAt = Date()
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(
            try await environment.eventually(timeout: .seconds(300), every: .seconds(2)) {
                try environment.event("the guest's / grew to", of: name, after: mark) != nil
            }, "\((try? environment.events(of: name, after: mark)) ?? [])")
        let answers = try environment.workerLog(of: name, since: startedAt).filter {
            $0.contains("The guest answered the disk growth")
        }
        print("Disk growth \(image): \(answers.joined(separator: "\n"))")
        if agentGrows {
            #expect(answers.contains { $0.contains(": grown, / ") }, "the agent's growpart and resize2fs: \(answers)")
        }
        let after = try rootSize()
        #expect(after >= before + Self.gibibyte * 72 / 10, "/ grew from \(before) to \(after)")
        let info = try environment.info(of: name)
        #expect(info.configuration?.diskSize == 40 * Self.gibibyte && info.configuration?.partitionGrowth == nil)
        #expect(info.disk?.size == 40 * Self.gibibyte)
        print("Disk growth \(image): / grew from \(before) to \(after) bytes.")

        try environment.run(environment.cli, "vm", "clone", name, copy, "--snapshot", "before")
        #expect(try environment.info(of: copy).configuration?.diskSize == 32 * Self.gibibyte)
        #expect(try environment.info(of: copy).disk?.size == 32 * Self.gibibyte)
        environment.delete(copy)

        try await environment.stopsAndWaits(name)
        try environment.run(environment.cli, "snapshot", "revert", name, "before")
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        let reverted = try environment.info(of: name)
        #expect(reverted.configuration?.diskSize == 32 * Self.gibibyte && reverted.disk?.size == 32 * Self.gibibyte)
        #expect(reverted.configuration?.partitionGrowth == nil)
        #expect(try rootSize() == before, "the revert gives back / as it was")
        try await environment.stopsAndWaits(name)
    }
}
