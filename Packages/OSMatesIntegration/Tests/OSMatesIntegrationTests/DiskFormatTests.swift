import Foundation
import OSMatesDomain
import Testing

// The numbers ADR-0124's disk format rule waits for: one machine per system, its RAW disk and an ASIF copy of it made
// before either runs, each measured from the same bytes. What the image takes on the Mac is `du`'s figure for it.
// On request only, with OSMATES_DISK_FORMATS=1, one machine at a time; the rows go to
// .cache/integration-attachments/disk-formats as CSV.
extension IntegrationTests {
    @Suite(.enabled(if: IntegrationEnvironment.setting("OSMATES_DISK_FORMATS") == "1")) struct DiskFormats {
        let environment = IntegrationEnvironment.current
        static let filled = (files: 16, mebibytes: 256)
        // 24 rounds of about 512 MiB, two rounds kept at a time; each call stays well inside a command's time limit.
        static let day = (calls: 6, rounds: 4)

        enum Format: String, CaseIterable {
            case raw = "RAW"
            case asif = "ASIF"
        }

        struct Row {
            var system: String
            var format: Format
            var guest: String
            var diskSize: UInt64
            var start: UInt64 = 0
            var written: UInt64 = 0
            var afterWrite: UInt64 = 0
            var afterDelete: UInt64 = 0
            var afterTrim: UInt64 = 0
            var trim = ""
            var dayWritten: UInt64 = 0
            var afterDay: UInt64 = 0
            var afterDayTrim: UInt64 = 0
            var sequential = 0.0
            var random = 0.0
            var sequentialRead = 0.0
            var randomRead = 0.0
            var discard = ""

            static let header =
                "system,format,guest,mac,date,disk_bytes,start_bytes,written_bytes,after_write_bytes,after_delete_bytes,"
                + "after_trim_bytes,given_back_bytes,trim,day_written_bytes,after_day_bytes,after_day_trim_bytes,"
                + "sequential_mb_s,random_iops,sequential_read_mb_s,random_read_iops,discard_max_bytes"

            func line(mac: String, date: String) -> String {
                let givenBack = Int64(afterWrite) - Int64(afterTrim)
                let fields: [String] = [
                    system, format.rawValue, guest, mac, date, "\(diskSize)", "\(start)", "\(written)", "\(afterWrite)",
                    "\(afterDelete)", "\(afterTrim)", "\(givenBack)", trim, "\(dayWritten)", "\(afterDay)",
                    "\(afterDayTrim)", String(format: "%.1f", sequential), String(format: "%.0f", random),
                    String(format: "%.1f", sequentialRead), String(format: "%.0f", randomRead), discard,
                ]
                return fields.map { $0.replacing(",", with: ";") }.joined(separator: ",")
            }
        }

        struct Machine {
            var name: String
            var id: VirtualMachineID
            var user: String
            var system: GuestOperatingSystem
            var bundle: MachineBundle

            var load: GuestDiskLoad { GuestDiskLoad(system: system) }
        }

        @Test(.timeLimit(.minutes(150)))
        func measuresDebian() async throws {
            let environment = try #require(environment)
            let name = "it-format-\(UUID().uuidString.prefix(8).lowercased())"
            let made = try PublishedJSON.decoder().decode(
                MachineDetails.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "2G", "--disk",
                        "16G", "--json", timeout: .seconds(2700)
                    ).utf8))
            defer { environment.remove(name) }
            let machine = Machine(
                name: name, id: made.id, user: made.account.user, system: .linux,
                bundle: MachineBundle(library: IntegrationTests.CloudImages.library, id: made.id))
            // The first boot grows the root file system and runs cloud-init.
            try await starts(machine, in: environment)
            try await environment.stopsAndWaits(name)
            try await measures(machine, guest: "debian-13", in: environment)
        }

        @Test(
            .enabled(
                if: MacOSBase.Settings.current.checksAMachine,
                "Set OSMATES_MACOS_IPSW and OSMATES_MACOS_BASE for a base's clone."),
            .timeLimit(.minutes(300)))
        func measuresMacOS() async throws {
            let environment = try #require(environment)
            let settings = MacOSBase.Settings.current
            let run = try await MacOSBase.run(try #require(settings.ipsw), in: environment)
            let (base, _) = try MacOSBase.resolve(try #require(settings.base), for: run, in: environment)
            let name = "it-format-mac-\(UUID().uuidString.prefix(6).lowercased())"
            defer { environment.remove(name) }
            let (made, _) = try MacOSBase.clone(base.name, as: name, in: environment)
            let machine = Machine(
                name: name, id: made.id, user: made.account.user, system: .macOS,
                bundle: MachineBundle(library: IntegrationTests.CloudImages.library, id: made.id))
            // The first start splits the clone from the base and may update the agent.
            try await starts(machine, in: environment)
            let build = try environment.guestOutput(name, "/usr/bin/sw_vers", "-buildVersion")
            try await environment.stopsAndWaits(name)
            try await measures(machine, guest: "macOS \(build)", in: environment)
        }

        func starts(_ machine: Machine, in environment: IntegrationEnvironment) async throws {
            try environment.run(environment.cli, "vm", "start", machine.name, "--wait", "agent", timeout: .seconds(900))
            if machine.system == .macOS {
                try #require(
                    try await environment.eventually(timeout: .seconds(600), every: .seconds(5)) {
                        (try? environment.guestOutput(machine.name, options: ["--desktop"], "/usr/bin/id", "-un"))
                            == machine.user
                    }, "\(machine.name)'s account did not log in")
                // Spotlight and the first login's agents write for a while after the desktop shows.
                try await Task.sleep(for: .seconds(120))
            } else {
                _ = try environment.guestOutput(
                    machine.name, "/bin/sh", "-c",
                    "cloud-init status --wait > /dev/null; systemctl stop fstrim.timer fstrim.service; true")
                try await Task.sleep(for: .seconds(30))
            }
        }

        func measures(_ machine: Machine, guest: String, in environment: IntegrationEnvironment) async throws {
            guard #available(macOS 27.0, *) else {
                Issue.record("the ASIF measurement needs DiskImageKit, macOS 27's")
                return
            }
            let (asif, took) = try await ASIFCopy.make(for: machine.id, in: machine.bundle, environment)
            print("Disk formats \(machine.system): the ASIF copy of the disk took \(took).")
            let diskSize = try #require(try environment.info(of: machine.name).configuration?.diskSize)
            var rows: [Row] = []
            for format in Format.allCases {
                if format == .asif {
                    try ASIFCopy.attach(asif, to: machine.id, environment)
                }
                defer {
                    if format == .asif { ASIFCopy.detach(environment) }
                }
                let image = format == .asif ? asif : machine.bundle.rootDisk
                var row = Row(system: "\(machine.system)", format: format, guest: guest, diskSize: diskSize)
                let bundleDisk = try IntegrationEnvironment.allocatedBytes(of: machine.bundle.rootDisk)
                // `diskutil image info` on an ASIF image leaves APFS objects in the kernel; the machine's own
                // attachment of the image is counted here, RAW's row being the control.
                let objects = KernelObjects.count()
                try await measure(&row, machine, image: image, in: environment)
                print(
                    "Disk formats \(machine.system) \(format.rawValue): kernel objects across the row: "
                        + KernelObjects.change(from: objects, to: KernelObjects.count()))
                if format == .asif {
                    #expect(
                        try IntegrationEnvironment.allocatedBytes(of: machine.bundle.rootDisk) == bundleDisk,
                        "the guest wrote to the bundle's disk, not to the ASIF copy")
                }
                print("DISK-FORMAT \(row.line(mac: "", date: ""))")
                rows.append(row)
            }
            try write(rows, system: machine.system, in: environment)
        }

        // Sizes after the guest syncs and the Mac has written what it took.
        func taken(_ image: URL, by machine: Machine, in environment: IntegrationEnvironment) async throws -> UInt64 {
            _ = try environment.guestOutput(machine.name, "/bin/sync")
            try await Task.sleep(for: .seconds(10))
            return try IntegrationEnvironment.allocatedBytes(of: image)
        }

        // fstrim on Linux, whose images mount without `discard`; on macOS APFS trims its free space when it mounts.
        func trims(_ machine: Machine, in environment: IntegrationEnvironment) async throws -> String {
            guard machine.system == .linux else {
                try await environment.stopsAndWaits(machine.name)
                try await starts(machine, in: environment)
                return "restart"
            }
            let trimmed = try environment.exec(machine.name, ["/usr/sbin/fstrim", "-v", "/"])
            guard trimmed.exitCode == 0 else {
                let said = String(decoding: trimmed.standardError, as: UTF8.self)
                return "fstrim failed: \(said.split(whereSeparator: \.isNewline).first ?? "")"
            }
            return "fstrim"
        }

        func measure(_ row: inout Row, _ machine: Machine, image: URL, in environment: IntegrationEnvironment)
            async throws
        {
            let name = machine.name
            let load = machine.load
            try await starts(machine, in: environment)
            try load.install(on: name, environment)
            _ = try environment.guestOutput(name, "/bin/rm", "-rf", load.measure)
            // Both rows start trimmed where the format lets them; a macOS guest trimmed at its boot.
            if machine.system == .linux {
                _ = try await trims(machine, in: environment)
            }

            row.start = try await taken(image, by: machine, in: environment)
            let fill = "\(load.measure)/fill"
            let filled = try environment.guestOutput(
                name, load.command("fill", fill, "\(Self.filled.files)", "\(Self.filled.mebibytes)"))
            row.written = UInt64(filled) ?? 0
            row.afterWrite = try await taken(image, by: machine, in: environment)
            let took = row.afterWrite - min(row.afterWrite, row.start)
            #expect(
                row.afterWrite >= row.start + row.written / 2,
                "\(row.format): the image took \(took) bytes of the \(row.written) the guest wrote")
            _ = try environment.guestOutput(name, "/bin/rm", "-rf", fill)
            try await Task.sleep(for: .seconds(30))
            row.afterDelete = try await taken(image, by: machine, in: environment)
            row.trim = try await trims(machine, in: environment)
            row.afterTrim = try await taken(image, by: machine, in: environment)

            let day = "\(load.measure)/day"
            for call in 0..<Self.day.calls {
                let wrote = try environment.guestOutput(
                    name, load.command("day", day, "\(call * Self.day.rounds)", "\(Self.day.rounds)"))
                row.dayWritten += UInt64(wrote) ?? 0
            }
            row.afterDay = try await taken(image, by: machine, in: environment)
            _ = try await trims(machine, in: environment)
            row.afterDayTrim = try await taken(image, by: machine, in: environment)

            let file = "\(load.measure)/bench.bin"
            var runs: [String: [Double]] = [:]
            for _ in 1...3 {
                for mode in ["sequential", "sequential-read", "rm", "random", "random-read", "rm"] {
                    guard mode != "rm" else {
                        _ = try environment.guestOutput(name, "/bin/rm", "-f", file)
                        continue
                    }
                    runs[mode, default: []].append(
                        Double(try environment.guestOutput(name, load.command(mode, file))) ?? 0)
                }
            }
            for (mode, values) in runs.sorted(by: { $0.key < $1.key }) {
                print("Disk formats \(machine.system) \(row.format.rawValue) \(mode): \(values)")
            }
            let median = { (mode: String) in runs[mode, default: [0, 0, 0]].sorted()[1] }
            (row.sequential, row.random) = (median("sequential"), median("random"))
            (row.sequentialRead, row.randomRead) = (median("sequential-read"), median("random-read"))
            if machine.system == .linux {
                row.discard = try environment.guestOutput(
                    name, "/bin/sh", "-c",
                    "cat /sys/block/$(lsblk -no PKNAME \"$(findmnt -no SOURCE /)\" | head -1)/queue/discard_max_bytes")
            }
            try await environment.stopsAndWaits(name)
        }

        // Counts of the kernel's APFS objects, which ioclasscount(1) reads without root.
        enum KernelObjects {
            static let classes = ["AppleAPFSContainer", "AppleAPFSVolume", "APFSOSNumberAtomic"]

            static func count() -> [String: Int] {
                let said = (try? IntegrationEnvironment.run(URL(filePath: "/usr/sbin/ioclasscount"), classes)) ?? ""
                var counts: [String: Int] = [:]
                for match in said.matches(of: /(\w+) = (\d+)/) {
                    counts[String(match.output.1)] = Int(match.output.2)
                }
                return counts
            }

            static func change(from before: [String: Int], to after: [String: Int]) -> String {
                classes.map { name in
                    guard let first = before[name], let last = after[name] else { return "\(name) unread" }
                    return "\(name) \(last - first >= 0 ? "+" : "")\(last - first)"
                }.joined(separator: ", ")
            }
        }

        func write(_ rows: [Row], system: GuestOperatingSystem, in environment: IntegrationEnvironment) throws {
            let folder = IntegrationEnvironment.repository.appending(
                path: ".cache/integration-attachments/disk-formats", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let mac =
                (try? environment.run(URL(filePath: "/usr/bin/sw_vers"), "-buildVersion"))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
            let date = ISO8601DateFormatter().string(from: .now)
            let text = ([Row.header] + rows.map { $0.line(mac: mac, date: date) }).joined(separator: "\n") + "\n"
            let file = folder.appending(path: "\(system)-\(date.replacing(":", with: "")).csv")
            try Data(text.utf8).write(to: file)
            print("Disk formats: the rows are in \(file.path).")
        }
    }
}
