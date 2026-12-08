import Foundation
import OSMatesDomain
import Testing

// Every disk of a Virtualization.framework machine is cached with full synchronisation (ADR-0073 point 9): a machine
// turned off 20 times while its guest writes boots clean each time, with the person's file and setting, and every
// round its guest flushed before the cut. OSMATES_DISK_FORMAT=asif runs the cuts on an ASIF copy of the root disk
// (ADR-0124). The macOS machine is a clone of the base OSMATES_MACOS_BASE names, as the macOS suite takes it.
extension IntegrationTests {
    @Suite struct ForcedStops {
        let environment = IntegrationEnvironment.current
        static let cuts = 20
        static let onASIF = IntegrationEnvironment.setting("OSMATES_DISK_FORMAT") == "asif"
        static let zone = "Pacific/Chatham"
        static let keptFile = "osmates-keep.bin"

        struct Machine {
            var name: String
            var id: VirtualMachineID
            var user: String
            var system: GuestOperatingSystem

            var home: String { system == .macOS ? "/Users/\(user)" : "/home/\(user)" }
            var load: GuestDiskLoad { GuestDiskLoad(system: system) }
        }

        // What a boot must keep, read before the first cut.
        struct Kept {
            var fileDigest: String
            var failedUnits: Set<String> = []
            var panics = 0
        }

        @Test(.timeLimit(.minutes(150)))
        func debianBootsCleanAfterForcedStops() async throws {
            let environment = try #require(environment)
            let name = "it-cuts-\(UUID().uuidString.prefix(8).lowercased())"
            let made = try PublishedJSON.decoder().decode(
                MachineDetails.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "2G", "--disk",
                        "8G", "--json", timeout: .seconds(2700)
                    ).utf8))
            defer { environment.remove(name) }
            let machine = Machine(name: name, id: made.id, user: made.account.user, system: .linux)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(900))
            _ = try environment.guestOutput(name, "/bin/sh", "-c", "cloud-init status --wait > /dev/null; true")
            try await cuts(machine, in: MachineBundle(library: IntegrationTests.CloudImages.library, id: made.id))
        }

        @Test(
            .enabled(
                if: MacOSBase.Settings.current.checksAMachine,
                "Set OSMATES_MACOS_IPSW and OSMATES_MACOS_BASE for a base's clone."),
            .timeLimit(.minutes(300)))
        func macOSBootsCleanAfterForcedStops() async throws {
            let environment = try #require(environment)
            let settings = MacOSBase.Settings.current
            let run = try await MacOSBase.run(try #require(settings.ipsw), in: environment)
            let (base, _) = try MacOSBase.resolve(try #require(settings.base), for: run, in: environment)
            let name = "it-cuts-mac-\(UUID().uuidString.prefix(6).lowercased())"
            defer { environment.remove(name) }
            let (made, _) = try MacOSBase.clone(base.name, as: name, in: environment)
            let machine = Machine(name: name, id: made.id, user: made.account.user, system: .macOS)
            try await starts(machine, in: environment)
            try await cuts(machine, in: MachineBundle(library: IntegrationTests.CloudImages.library, id: made.id))
        }

        // Started with its agent and, on macOS, the account's desktop session, which logs in by itself.
        func starts(_ machine: Machine, in environment: IntegrationEnvironment) async throws {
            try environment.run(environment.cli, "vm", "start", machine.name, "--wait", "agent", timeout: .seconds(900))
            guard machine.system == .macOS else { return }
            try #require(
                try await environment.eventually(timeout: .seconds(600), every: .seconds(5)) {
                    (try? environment.guestOutput(machine.name, options: ["--desktop"], "/usr/bin/id", "-un"))
                        == machine.user
                }, "\(machine.name)'s account did not log in")
        }

        func cuts(_ machine: Machine, in bundle: MachineBundle) async throws {
            let environment = try #require(environment)
            let name = machine.name
            try machine.load.install(on: name, environment)
            var kept = try await keeps(machine, in: environment)
            defer {
                if Self.onASIF { ASIFCopy.detach(environment) }
            }
            if Self.onASIF {
                guard #available(macOS 27.0, *) else {
                    Issue.record("the ASIF disk needs DiskImageKit, macOS 27's")
                    return
                }
                try await environment.stopsAndWaits(name)
                let (image, took) = try await ASIFCopy.make(for: machine.id, in: bundle, environment)
                print("Forced stops \(machine.system): the ASIF copy of the disk took \(took).")
                try ASIFCopy.attach(image, to: machine.id, environment)
                try await starts(machine, in: environment)
            }
            try checksABoot(of: machine, keeping: kept, in: environment)
            if machine.system == .linux {
                kept.failedUnits = try failedUnits(on: name, in: environment)
            } else {
                kept.panics = try panics(on: name, in: environment)
            }

            for cut in 1...Self.cuts {
                let mark = try environment.lastEvent(of: name)
                let before = try machine.load.acked(on: name, environment)
                #expect(before.whole, "before cut \(cut): the last round's file is torn")
                _ = try environment.detach(name, machine.load.command("cut", machine.load.folder, machine.load.run))
                try #require(
                    try await environment.eventually(timeout: .seconds(120)) {
                        try machine.load.done(on: name, environment) >= before.round + 3
                    }, "before cut \(cut): the guest's writes did not start")
                try await Task.sleep(for: .milliseconds(Int.random(in: 1000...8000)))
                let flushed = try machine.load.done(on: name, environment)
                try environment.run(environment.cli, "vm", "stop", name, "--force")
                try #require(
                    try await environment.eventually(timeout: IntegrationEnvironment.powerOffBound) {
                        try environment.info(of: name).status.state == .stopped
                    }, "cut \(cut): \(name) did not stop")

                let booting = ContinuousClock.now
                try await starts(machine, in: environment)
                let booted = ContinuousClock.now - booting
                try checksABoot(of: machine, keeping: kept, in: environment, cut: cut)
                let after = try machine.load.acked(on: name, environment)
                #expect(after.whole, "cut \(cut): the last round's file is torn")
                #expect(
                    after.round >= flushed,
                    "cut \(cut): the guest flushed round \(flushed) before the cut, and round \(after.round) came back")
                let faults = try environment.events(of: name, after: mark).filter {
                    $0.contains("the guest's kernel") || $0.contains("the guest saw a disk error")
                }
                #expect(faults.isEmpty, "cut \(cut): \(faults)")
                print(
                    "Forced stops \(machine.system): cut \(cut) after \(flushed - before.round) flushed rounds of this "
                        + "boot; round \(after.round) of \(flushed) came back; the next boot took \(booted).")
            }
            try await environment.stopsAndWaits(name)
        }

        // The person's file in their home, and a setting they changed: the time zone on Linux, the scroll bars in
        // Appearance on macOS, which cfprefsd writes to the file read back here.
        func keeps(_ machine: Machine, in environment: IntegrationEnvironment) async throws -> Kept {
            let name = machine.name
            let file = "\(machine.home)/\(Self.keptFile)"
            let digest = machine.system == .macOS ? "/usr/bin/shasum -a 256" : "sha256sum"
            let written = try environment.guestOutput(
                name, options: ["--user", machine.user], "/bin/sh", "-c",
                "head -c 16777216 /dev/urandom > \(file) && sync && \(digest) < \(file) | cut -d' ' -f1")
            if machine.system == .macOS {
                _ = try environment.guestOutput(
                    name, options: ["--desktop"], "/usr/bin/defaults", "write", "-g", "AppleShowScrollBars", "-string",
                    "Always")
                #expect(
                    try await environment.eventually(timeout: .seconds(60)) {
                        scrollBars(of: machine, in: environment) == "Always"
                    }, "cfprefsd did not write the setting to its file")
            } else {
                _ = try environment.guestOutput(name, "/usr/bin/timedatectl", "set-timezone", Self.zone)
            }
            _ = try environment.guestOutput(name, "/bin/sync")
            return Kept(fileDigest: written)
        }

        func scrollBars(of machine: Machine, in environment: IntegrationEnvironment) -> String? {
            try? environment.guestOutput(
                machine.name, options: ["--user", machine.user], "/usr/bin/plutil", "-extract", "AppleShowScrollBars",
                "raw", "-o", "-", "\(machine.home)/Library/Preferences/.GlobalPreferences.plist")
        }

        func checksABoot(
            of machine: Machine, keeping kept: Kept, in environment: IntegrationEnvironment, cut: Int = 0,
            sourceLocation: SourceLocation = #_sourceLocation
        ) throws {
            let name = machine.name
            let when = cut == 0 ? "before the cuts" : "after cut \(cut)"
            let file = "\(machine.home)/\(Self.keptFile)"
            let digest = machine.system == .macOS ? "/usr/bin/shasum -a 256" : "sha256sum"
            let read = try environment.guestOutput(
                name, options: ["--user", machine.user], "/bin/sh", "-c", "\(digest) < \(file) | cut -d' ' -f1")
            #expect(read == kept.fileDigest, "\(when): the person's file changed", sourceLocation: sourceLocation)
            if machine.system == .macOS {
                #expect(
                    scrollBars(of: machine, in: environment) == "Always", "\(when): the setting went",
                    sourceLocation: sourceLocation)
                let verified = try environment.exec(
                    name, ["/usr/sbin/diskutil", "verifyVolume", "/System/Volumes/Data"])
                #expect(
                    verified.exitCode == 0,
                    "\(when): \(String(decoding: verified.standardOutput + verified.standardError, as: UTF8.self))",
                    sourceLocation: sourceLocation)
                if cut > 0 {
                    #expect(
                        try panics(on: name, in: environment) == kept.panics, "\(when): a panic report",
                        sourceLocation: sourceLocation)
                }
                return
            }
            let report = try environment.guestOutput(name, "/bin/sh", "-c", Self.linuxBoot)
            let lines = report.split(whereSeparator: \.isNewline).map(String.init)
            func field(_ key: String) -> String? {
                lines.first { $0.hasPrefix("\(key) ") }.map { String($0.dropFirst(key.count + 1)) }
            }
            #expect(
                ["running", "degraded"].contains(field("state")), "\(when): \(report)", sourceLocation: sourceLocation)
            #expect(field("root") == "rw", "\(when): / is not writable: \(report)", sourceLocation: sourceLocation)
            #expect(field("fs") == "clean", "\(when): \(report)", sourceLocation: sourceLocation)
            #expect(field("errors") == "", "\(when): ext4 recorded errors: \(report)", sourceLocation: sourceLocation)
            #expect(
                !lines.contains { $0.hasPrefix("kernel ") }, "\(when): \(report)", sourceLocation: sourceLocation)
            #expect(field("zone") == Self.zone, "\(when): the time zone went", sourceLocation: sourceLocation)
            if cut > 0 {
                let failed = Set((field("failed") ?? "").split(separator: " ").map(String.init))
                #expect(
                    failed.isSubset(of: kept.failedUnits), "\(when): failed units \(failed)",
                    sourceLocation: sourceLocation)
            }
        }

        static let linuxBoot = """
            PATH=/usr/sbin:/usr/bin:/sbin:/bin
            echo "state $(timeout 300 systemctl is-system-running --wait)"
            echo "failed $(systemctl --failed --plain --no-legend | awk '{print $1}' | sort | tr '\\n' ' ' | sed 's/ $//')"
            echo "root $(findmnt -no OPTIONS / | cut -d, -f1)"
            device=$(findmnt -no SOURCE /)
            echo "fs $(tune2fs -l "$device" | sed -n 's/^Filesystem state: *//p')"
            echo "errors $(tune2fs -l "$device" | sed -n 's/^FS Error count: *//p')"
            echo "zone $(timedatectl show -p Timezone --value)"
            dmesg --level=emerg,alert,crit,err \\
                | grep -E 'EXT4-fs error|I/O error|Remounting filesystem read-only|corrupt|Buffer I/O' \\
                | head -n 5 | sed 's/^/kernel /'
            true
            """

        func failedUnits(on name: String, in environment: IntegrationEnvironment) throws -> Set<String> {
            let listed = try environment.guestOutput(
                name, "/bin/sh", "-c", "systemctl --failed --plain --no-legend | awk '{print $1}'")
            return Set(listed.split(whereSeparator: \.isNewline).map(String.init))
        }

        func panics(on name: String, in environment: IntegrationEnvironment) throws -> Int {
            Int(
                try environment.guestOutput(
                    name, "/bin/sh", "-c", "find /Library/Logs/DiagnosticReports -name '*.panic' | wc -l | tr -d ' '"))
                ?? 0
        }
    }
}
