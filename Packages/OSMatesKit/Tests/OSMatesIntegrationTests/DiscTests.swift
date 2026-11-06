import Foundation
import OSMatesDomain
import Testing

// ADR-0152, probe V1: a disc on Virtualization.framework is a USB disk on the xHCI controller its run started with. A
// library Debian machine without a display takes one only from its start; one that started with a disc changes it
// while it runs; a resume puts the disc back as a new USB disk. A clone of the macOS base mounts it at /Volumes.
extension IntegrationTests {
    @Suite(.serialized) struct Discs {
        let environment = IntegrationEnvironment.current

        func images(_ name: String, in environment: IntegrationEnvironment) throws -> (URL, URL, URL) {
            let folder = environment.workDirectory.appending(path: "\(name)-discs", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return (
                folder, try environment.discImage(labelled: "OSMDISC1", in: folder),
                try environment.discImage(labelled: "OSMDISC2", in: folder)
            )
        }

        @Test(.timeLimit(.minutes(30)))
        func changesDiscsOnDebian() async throws {
            let environment = try #require(environment)
            let name = "it-disc-\(UUID().uuidString.prefix(6).lowercased())"
            let (folder, first, second) = try images(name, in: environment)
            defer { try? FileManager.default.removeItem(at: folder) }
            try environment.run(
                environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "2G", "--disk", "8G",
                timeout: .seconds(2700))
            defer { environment.remove(name) }
            func labels() throws -> String {
                try environment.guestOutput(name, "lsblk", "-o", "NAME,FSTYPE,LABEL")
            }
            // The disks with the label and their sequence numbers: the guest's kernel never gives one twice in a boot,
            // so a disc attached again is told from the one before whatever its name.
            func discs(labelled label: String) throws -> [(device: String, sequence: String)] {
                let script =
                    "for d in $(blkid -c /dev/null -o device -t LABEL=\(label)); do "
                    + "echo \"$d $(cat /sys/class/block/${d#/dev/}/diskseq)\"; done"
                return try environment.guestOutput(name, "sh", "-c", script).split(whereSeparator: \.isNewline)
                    .compactMap {
                        let parts = $0.split(separator: " ")
                        return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
                    }
            }

            // (1) Started empty and without a display: no controller for a disc in this run, which a shut-down and a
            // start would give it, so the same command works later (75).
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let refused = try IntegrationEnvironment.finished(
                environment.cli, ["vm", "disc", "insert", name, first.path])
            #expect(
                refused.status == 75 && refused.errors.contains("takes a disc at its start"),
                "\(refused.status): \(refused.errors)")

            // (2) Recorded while shut down, there at the next start. --drive and --force parse, and the drive reaches
            // osmatesd as given: a library machine has one.
            try await environment.stopsAndWaits(name)
            let noDrive = try IntegrationEnvironment.finished(
                environment.cli, ["vm", "disc", "insert", name, first.path, "--drive", "2", "--force"])
            #expect(
                noDrive.status == 65 && noDrive.errors.contains("has no disc drive 2"),
                "\(noDrive.status): \(noDrive.errors)")
            try environment.run(environment.cli, "vm", "disc", "insert", name, first.path)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try await environment.eventually(timeout: .seconds(10)) { try labels().contains("OSMDISC1") })
            let read =
                "d=$(blkid -L OSMDISC1) && mkdir -p /mnt/disc && mount -o ro $d /mnt/disc && cat /mnt/disc/hello.txt"
            #expect(try environment.guestOutput(name, "sh", "-c", read).contains("OSMDISC1 hello"))

            // (3) Unmounted, then ejected: the device goes.
            _ = try environment.guestOutput(name, "umount", "/mnt/disc")
            try environment.run(environment.cli, "vm", "disc", "eject", name)
            #expect(try await environment.eventually(timeout: .seconds(10)) { try !labels().contains("OSMDISC1") })

            // (4) A disc while it runs: the run started with one, so it has the controller.
            try environment.run(environment.cli, "vm", "disc", "insert", name, second.path)
            #expect(try await environment.eventually(timeout: .seconds(10)) { try labels().contains("OSMDISC2") })

            // (5) Mounted, then suspended: the resume attaches the disc as a new USB disk (probe V1), so the guest
            // loses the mount from before and reads the disc once it mounts the new device.
            let mounted = try #require(try discs(labelled: "OSMDISC2").first)
            let read2 = "mount -o ro \(mounted.device) /mnt/disc && cat /mnt/disc/hello.txt"
            #expect(try environment.guestOutput(name, "sh", "-c", read2).contains("OSMDISC2 hello"))
            try environment.run(environment.cli, "vm", "suspend", name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            var restored: (device: String, sequence: String)?
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    restored = try discs(labelled: "OSMDISC2").first { $0.sequence != mounted.sequence }
                    return restored != nil
                }, "no new disk with OSMDISC2 after the resume")
            let device = try #require(restored).device
            let again =
                "! mountpoint -q /mnt/disc || umount -l /mnt/disc; "
                + "mount -o ro \(device) /mnt/disc && cat /mnt/disc/hello.txt"
            #expect(try environment.guestOutput(name, "sh", "-c", again).contains("OSMDISC2 hello"))

            // (6) A disc on another volume cannot be cloned beside the machine: a change to it leaves the disc in, and
            // one recorded while shut down leaves the drive empty at the start.
            let disk = try environment.run(
                URL(filePath: "/usr/bin/hdiutil"), "attach", "-nomount", "ram://16384"
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            defer { _ = try? environment.run(URL(filePath: "/usr/bin/hdiutil"), "detach", disk, "-force") }
            try environment.run(URL(filePath: "/usr/sbin/diskutil"), "erasevolume", "APFS", "OSMRAM", disk)
            let elsewhere = URL(filePath: "/Volumes/OSMRAM/osmdisc1.iso")
            try FileManager.default.copyItem(at: first, to: elsewhere)
            let change = try IntegrationEnvironment.finished(
                environment.cli, ["vm", "disc", "insert", name, elsewhere.path])
            #expect(
                change.status == 65 && change.errors.contains("another volume"), "\(change.status): \(change.errors)")
            #expect(try environment.info(of: name).discDrives?.first?.disc?.lastPathComponent == "osmdisc2.iso")
            #expect(try labels().contains("OSMDISC2"), "the old disc stayed in")
            try await environment.stopsAndWaits(name)
            try environment.run(environment.cli, "vm", "disc", "insert", name, elsewhere.path)
            let before = try environment.lastEvent(of: name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try environment.info(of: name).discDrives == [DiscDrive()])
            #expect(
                try environment.events(of: name, after: before).contains {
                    $0.contains("disc drive 1 is empty") && $0.contains("another volume")
                })
        }

        // A spec file's machine has no bundle: the clones of its discs, at its start and at a live insert, are in
        // OSMates' caches, which no share reaches, and go when it stops.
        @Test(.timeLimit(.minutes(10)))
        func clonesASpecFileMachinesDiscsWhereNoShareReaches() async throws {
            let environment = try #require(environment)
            let name = "it-sdisc-\(UUID().uuidString.prefix(6).lowercased())"
            let (folder, first, second) = try images(name, in: environment)
            defer { try? FileManager.default.removeItem(at: folder) }
            var machine = try environment.makeMachine(named: name)
            machine.spec.discDrives = [DiscDrive(disc: first)]
            try JSONEncoder().encode(machine.spec).write(to: machine.url)
            let clones = URL.cachesDirectory.appending(
                path: "OSMates/Discs/\(machine.spec.id.description)", directoryHint: .isDirectory)
            func cloned() -> [String] {
                (try? FileManager.default.contentsOfDirectory(atPath: clones.path(percentEncoded: false))) ?? []
            }

            try environment.start(machine)
            defer { _ = try? environment.run(environment.cli, "vm", "stop", name, "--force") }
            #expect(try await environment.eventually { try environment.status(of: machine.spec)?.state == .running })
            #expect(cloned().count == 1, "\(cloned())")
            try environment.run(environment.cli, "vm", "disc", "insert", name, second.path)
            #expect(cloned().count == 1, "the first disc's clone went: \(cloned())")
            let share = try IntegrationEnvironment.finished(
                environment.cli,
                ["vm", "set", name, "--share", "c=\(clones.deletingLastPathComponent().path(percentEncoded: false))"])
            #expect(
                share.status != 0 && share.errors.contains("OSMates' own files"), "\(share.status): \(share.errors)")
            try environment.run(environment.cli, "vm", "stop", name, "--force")
            #expect(try await environment.eventually { cloned().isEmpty })
        }

        @Test(
            .timeLimit(.minutes(30)),
            .enabled(if: MacOSBase.Settings.current.base != nil, "Set OSMATES_MACOS_BASE to the macOS suite's base."))
        func changesDiscsOnMacOS() async throws {
            let environment = try #require(environment)
            let base = try #require(MacOSBase.Settings.current.base)
            let name = "it-mdisc-\(UUID().uuidString.prefix(6).lowercased())"
            let (folder, first, _) = try images(name, in: environment)
            defer { try? FileManager.default.removeItem(at: folder) }
            _ = try MacOSBase.clone(base, as: name, in: environment)
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(900))
            // Unconfirmed: macOS may refuse the agent's read on a removable volume (Removable Volumes).
            func mounted() throws -> Bool {
                let info = try environment.exec(name, ["/usr/sbin/diskutil", "info", "/Volumes/OSMDISC1"])
                return info.exitCode == 0
                    && String(decoding: info.standardOutput, as: UTF8.self).contains("OSMDISC1")
            }
            func read() throws -> GuestCommandResult {
                try environment.exec(name, ["/bin/cat", "/Volumes/OSMDISC1/hello.txt"])
            }
            func reads(_ result: GuestCommandResult) -> Bool {
                result.exitCode == 0
                    && String(decoding: result.standardOutput, as: UTF8.self).contains("OSMDISC1 hello")
            }
            // What the guest shows of its disks, the cat's error and privacy's word on it, for a read that failed.
            func evidence(_ result: GuestCommandResult) -> String {
                let shown = [
                    ["/usr/sbin/diskutil", "list"], ["/sbin/mount"], ["/bin/ls", "-la", "/Volumes"],
                    [
                        "/usr/bin/log", "show", "--last", "2m", "--style", "compact", "--predicate",
                        "subsystem == \"com.apple.TCC\" AND eventMessage CONTAINS \"RemovableVolumes\"",
                    ],
                ].map { command in
                    let output = (try? environment.exec(name, command)).map {
                        String(decoding: $0.standardOutput + $0.standardError, as: UTF8.self)
                    }
                    return "\(command.joined(separator: " ")): \((output ?? "-").suffix(1500))"
                }
                return "cat exit \(result.exitCode.map { String($0) } ?? "-"): "
                    + "\(String(decoding: result.standardError, as: UTF8.self))\n" + shown.joined(separator: "\n")
            }
            func expectsTheDisc(_ moment: String) async throws {
                #expect(
                    try await environment.eventually(timeout: .seconds(20)) { try mounted() },
                    "\(moment): /Volumes/OSMDISC1 is mounted: \((try? read()).map(evidence) ?? "-")")
                let result = try read()
                if !reads(result) {
                    let refused = String(decoding: result.standardError, as: UTF8.self).contains("not permitted")
                    let why = refused ? "macOS refused the agent's read (Removable Volumes)" : "no read"
                    Issue.record("\(moment): \(why): \(evidence(result))")
                }
            }

            try environment.run(environment.cli, "vm", "disc", "insert", name, first.path)
            try await expectsTheDisc("the first insert")
            _ = try environment.guestOutput(name, "/usr/sbin/diskutil", "eject", "/Volumes/OSMDISC1")
            try environment.run(environment.cli, "vm", "disc", "eject", name)
            #expect(try environment.info(of: name).discDrives == [DiscDrive()])
            #expect(try !mounted())

            try environment.run(environment.cli, "vm", "disc", "insert", name, first.path)
            try await expectsTheDisc("the second insert")
            try environment.run(environment.cli, "vm", "suspend", name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(900))
            try await expectsTheDisc("after the resume")
        }
    }
}
