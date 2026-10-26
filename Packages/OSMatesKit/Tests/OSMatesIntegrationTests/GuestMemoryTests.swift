import Foundation
import OSMatesDomain
import Testing

// FX-20's probe: whether a Linux guest whose kernel has 4 KiB pages loses memory when it has read its disk through the
// raw block device and the Mac then pushes its memory out. Every Linux disk is attached cached; a control row attaches
// them as the framework does by default, `automatic`, where the loss was reported, and has to show it, or the probe is
// not enough. Overnight, on request only, while nobody uses the Mac, one machine at a time (ADR-0073).
extension IntegrationTests {
    @Suite(.enabled(if: IntegrationEnvironment.setting("OSMATES_MEMORY_PROBE") == "1")) struct GuestMemory {
        let environment = IntegrationEnvironment.current
        static let library = URL.applicationSupportDirectory.appending(
            path: "OSMates/Machines", directoryHint: .isDirectory)
        static let runs = IntegrationEnvironment.setting("OSMATES_MEMORY_PROBE_RUNS").flatMap(Int.init) ?? 8
        // Seconds nobody has used the Mac before a run; a dry run by hand may lower it.
        static let idle = IntegrationEnvironment.setting("OSMATES_MEMORY_PROBE_IDLE").flatMap(Double.init) ?? 600
        // The rows `OSMATES_MEMORY_PROBE_ROW` names, comma-separated, so that the VM lane can be let go between images.
        static let rows: [Row] =
            IntegrationEnvironment.setting("OSMATES_MEMORY_PROBE_ROW").map {
                $0.split(separator: ",").compactMap { Row(rawValue: String($0)) }
            } ?? Row.allCases
        // A row holds the VM lane at most 3 hours: no run starts that could end past it.
        static let stretch = Duration.seconds(3 * 3600)
        static let longestRun = Duration.seconds(15 * 60)

        enum Row: String, CaseIterable, Sendable, CustomTestStringConvertible {
            case debian = "debian-13"
            case ubuntu = "ubuntu-26.04"
            case fedora = "fedora-44"
            // The control row: Ubuntu's disks attached `automatic`, as before FX-20.
            case ubuntuAutomatic = "ubuntu-26.04-automatic"

            var image: String { self == .ubuntuAutomatic ? Row.ubuntu.rawValue : rawValue }
            var testDescription: String { rawValue }
        }

        enum Outcome: String, Codable {
            case clean, fault, corrupt, hung
            // The squeeze pushed out less than 3 GiB: does not count.
            case short
            // The Mac was not calm within an hour: does not count.
            case skipped
        }

        struct Run: Codable {
            var outcome: Outcome
            var kernel: String?
            var pageSize: Int?
            var squeeze: HostMemorySqueeze.Outcome?
            var faults: [String]
            var guestErrors: String?
        }

        struct Results: Codable {
            var row: String
            var macOS: String
            var date: Date
            var runs: [Run]
            // Why the row ended before its counted runs, if it did.
            var endedEarly: String?
        }

        static let prepare = """
            set -e
            umount /probe 2> /dev/null || true
            mkdir -p /probe
            mount -t tmpfs -o size=3g tmpfs /probe
            dd if=/dev/urandom of=/probe/data bs=1M count=2560 status=none
            mkdir /probe/files
            cd /probe/files && seq 1 200000 | xargs touch
            sha256sum /probe/data | cut -d' ' -f1 > /probe/data.sum
            ls /probe/files | sha256sum | cut -d' ' -f1 > /probe/files.sum
            dd if=/dev/vda of=/dev/null bs=1M count=4096 status=none
            echo "$(uname -r) $(getconf PAGESIZE)"
            """

        static let check = """
            [ "$(sha256sum /probe/data | cut -d' ' -f1)" = "$(cat /probe/data.sum)" ] && echo data-ok || echo data-bad
            [ "$(ls /probe/files | sha256sum | cut -d' ' -f1)" = "$(cat /probe/files.sum)" ] \\
                && echo files-ok || echo files-bad
            dmesg --level=emerg,alert,crit,err | tail -n 20
            """

        @Test(.timeLimit(.minutes(180)), arguments: rows)
        func keepsKernelMemoryWhileTheMacPagesItOut(row: Row) async throws {
            let environment = try #require(environment)
            // Room after the last run for the machine's delete and the results.
            let ends = ContinuousClock.now + Self.stretch - .seconds(600)
            let name = "probe-\(row.rawValue.replacing(".", with: ""))-\(UUID().uuidString.prefix(6).lowercased())"
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--image", row.image, "--memory", "8G", "--cpus", "2",
                        "--disk", "16G", "--json", timeout: .seconds(2700)
                    ).utf8))
            defer { environment.remove(name) }
            let defaults = URL(filePath: "/usr/bin/defaults")
            let (domain, key) = ("com.osmates.OSMates.Worker", "TestAutomaticDiskCaching")
            if row == .ubuntuAutomatic {
                try environment.run(defaults, "write", domain, key, "-array-add", machine.id.description)
            }
            defer {
                if row == .ubuntuAutomatic { _ = try? environment.run(defaults, "delete", domain, key) }
            }
            let bundle = MachineBundle(library: Self.library, id: machine.id)
            let spec = machine.spec(in: bundle)
            // The first boot runs cloud-init, which puts the kernel's console on hvc0 from the next.
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            try await environment.stopsAndWaits(name)

            let pressure = HostMemorySqueeze.Pressure()
            var runs: [Run] = []
            var retries = 0
            var endedEarly: String?
            while runs.filter({ $0.outcome != .short && $0.outcome != .skipped }).count < Self.runs {
                let left = ends - ContinuousClock.now - Self.longestRun
                guard left > .zero else {
                    endedEarly = "the VM lane's 3 hours"
                    break
                }
                guard
                    try await HostMemorySqueeze.waitForCalm(
                        idle: Self.idle, within: min(.seconds(3600), left), pressure: pressure)
                else {
                    runs.append(Run(outcome: .skipped, faults: []))
                    if runs.filter({ $0.outcome == .skipped }).count > 2 {
                        endedEarly = "three runs without a calm Mac"
                        break
                    }
                    continue
                }
                let run = try await probe(name, spec: spec, rootDisk: bundle.rootDisk, pressure: pressure)
                runs.append(run)
                if run.outcome == .short {
                    retries += 1
                    if retries > 2 {
                        endedEarly = "three short squeezes"
                        break
                    }
                }
                // The control row's job is to lose memory: only its final count below passes or fails it.
                if row != .ubuntuAutomatic, run.outcome == .fault || run.outcome == .corrupt || run.outcome == .hung {
                    Issue.record(
                        "\(row.rawValue) run \(runs.count): \(run.outcome) \(run.faults) \(run.guestErrors ?? "")")
                }
                // The Mac's memory settles before the next.
                try await Task.sleep(for: .seconds(120))
            }
            let results = Results(
                row: row.rawValue,
                macOS: (try? environment.run(URL(filePath: "/usr/bin/sw_vers"), "-buildVersion"))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown",
                date: .now, runs: runs, endedEarly: endedEarly)
            try write(results, in: environment)
            let counted = runs.filter { $0.outcome != .short && $0.outcome != .skipped }
            print(
                "GUEST-MEMORY \(row.rawValue): \(counted.count) counted, \(counted.filter { $0.outcome != .clean }.count) faulted"
            )
            if row == .ubuntuAutomatic, counted.count >= Self.runs {
                #expect(
                    counted.contains { $0.outcome != .clean },
                    "the control row did not lose memory: the probe does not reproduce the report, and FX-20 stays open"
                )
            }
        }

        // One run: a fresh start, the guest's data, 20 idle seconds, the squeeze, and the guest's check.
        func probe(
            _ name: String, spec: VirtualMachineSpec, rootDisk: URL, pressure: HostMemorySqueeze.Pressure
        ) async throws -> Run {
            let environment = try #require(environment)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            defer { environment.stop(spec) }
            let mark = try environment.lastEvent(of: name)
            let identity = try environment.guestOutput(name, "sh", "-c", Self.prepare).split(separator: " ")
            try await Task.sleep(for: .seconds(20))
            let pid = try HostMemorySqueeze.machineProcess(holding: rootDisk)
            let squeeze = try HostMemorySqueeze.squeeze(pid, pressure: pressure)
            var run = Run(
                outcome: .clean, kernel: identity.first.map(String.init),
                pageSize: identity.last.flatMap { Int($0) }, squeeze: squeeze, faults: [])
            if squeeze.pushedOut < HostMemorySqueeze.target {
                run.outcome = .short
            }
            let answered = try await environment.eventually(timeout: .seconds(120)) {
                (try? environment.guestOutput(name, "true")) != nil
            }
            if answered, let checked = try? environment.guestOutput(name, "sh", "-c", Self.check) {
                run.guestErrors = checked
                if !checked.contains("data-ok") || !checked.contains("files-ok") {
                    run.outcome = .corrupt
                }
            } else {
                run.outcome = .hung
            }
            run.faults = try environment.events(of: name, after: mark).filter {
                $0.contains("the guest's kernel") || $0.contains("the guest saw a disk error")
            }
            if !run.faults.isEmpty, run.outcome != .corrupt {
                run.outcome = .fault
            }
            return run
        }

        func write(_ results: Results, in environment: IntegrationEnvironment) throws {
            let folder = IntegrationEnvironment.repository.appending(
                path: ".cache/integration-attachments/guest-memory", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let stamp = ISO8601DateFormatter().string(from: results.date).replacing(":", with: "")
            try encoder.encode(results).write(to: folder.appending(path: "\(results.row)-\(stamp).json"))
        }
    }
}
