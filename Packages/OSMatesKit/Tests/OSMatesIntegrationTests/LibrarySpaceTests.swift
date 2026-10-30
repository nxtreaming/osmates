import Darwin
import Foundation
import OSMatesDomain
import Testing

// ST-04 and ST-06 on a Debian 13 machine on Virtualization.framework: listings answer while the framework holds the
// disk, sizes add up as du counts them, and bundles stay out of Time Machine until the person includes them
// (ADR-0124). One guest at a time; the backup setting is put back however a test ends.
extension IntegrationTests {
    @Suite(.serialized) struct LibrarySpace {
        let environment = IntegrationEnvironment.current

        // A running Debian machine with a snapshot of its memory and one of its disk.
        func machineWithSnapshots(_ prefix: String, in environment: IntegrationEnvironment) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "warm", "--memory")
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "cold")
            return name
        }

        func bundle(of name: String, in environment: IntegrationEnvironment) throws -> URL {
            let id = try environment.info(of: name).status.id
            return IntegrationTests.CloudImages.library.appending(path: "\(id).osmate", directoryHint: .isDirectory)
        }

        // Shared or exclusive, from this process, as another app would.
        static func flockErrno(_ file: URL, _ operation: Int32) -> Int32 {
            let descriptor = open(file.path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { return errno }
            defer { close(descriptor) }
            return flock(descriptor, operation | LOCK_NB) == 0 ? 0 : errno
        }

        static func du(_ arguments: [String], _ folder: URL) throws -> UInt64 {
            let output = try IntegrationEnvironment.run(URL(filePath: "/usr/bin/du"), arguments + [folder.path])
            return try #require(output.split(whereSeparator: \.isWhitespace).first.flatMap { UInt64($0) })
        }

        static func within(_ value: UInt64, _ reference: UInt64, percent: Double = 1) -> Bool {
            Double(max(value, reference) - min(value, reference)) <= Double(reference) * percent / 100
        }

        static func decoded<Value: Decodable>(_ type: Value.Type, _ text: String) throws -> Value {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(type, from: Data(text.utf8))
        }

        @Test(.timeLimit(.minutes(15))) func listsAMachineWhoseDiskVirtualizationLocks() async throws {
            let environment = try #require(environment)
            let name = try machineWithSnapshots("space-lock", in: environment)
            defer { environment.remove(name) }
            let disk = try bundle(of: name, in: environment).appending(path: "disk.img")

            let shared = Self.flockErrno(disk, LOCK_SH)
            let exclusive = Self.flockErrno(disk, LOCK_EX)
            print("flock of a running machine's disk.img: shared \(shared), exclusive \(exclusive)")
            #expect(shared == EWOULDBLOCK && exclusive == EWOULDBLOCK, "the framework holds the disk")

            let listing = try environment.listing()
            let listed = try #require(listing.machines.first { $0.status.name == name })
            #expect(listed.status.state == .running && listed.space != nil)
            let info = try environment.info(of: name)
            #expect(info.space?.snapshots.count == 2 && info.snapshots.count == 2)
            let snapshots = try Self.decoded(
                [SnapshotDetails].self, environment.run(environment.cli, "snapshot", "list", name, "--json"))
            #expect(snapshots.count == 2 && snapshots.allSatisfy { $0.space != nil })
            #expect(try environment.run(environment.cli, "vm", "list").contains("GiB on the Mac"))

            try environment.allowAgents(on: name)
            let session = try MCPLines(cli: environment.cli)
            defer { session.close() }
            _ = try await session.initialize("2025-06-18")
            let list = MCPLines.text(of: try await session.call("vm_list", [:], modern: false))
            #expect(list.contains(name), "\(list)")
            let described = MCPLines.text(of: try await session.call("vm_info", ["vm": name], modern: false))
            #expect(described.contains("Its bundle takes"), "\(described)")
            let listedSnapshots = MCPLines.text(of: try await session.call("vm_snapshots", ["vm": name], modern: false))
            #expect(listedSnapshots.contains("files") && listedSnapshots.contains("warm"), "\(listedSnapshots)")
            #expect(Self.flockErrno(disk, LOCK_SH) == EWOULDBLOCK, "still running")
            try await environment.stopsAndWaits(name)
        }

        @Test(.timeLimit(.minutes(15))) func countsWhatAMachineAndItsSnapshotsTakeAsDuDoes() async throws {
            let environment = try #require(environment)
            let name = try machineWithSnapshots("space-du", in: environment)
            defer { environment.remove(name) }
            try await environment.stopsAndWaits(name)
            let folder = try bundle(of: name, in: environment)

            let info = try environment.info(of: name)
            let space = try #require(info.space)
            let listed = try #require(try environment.listing().machines.first { $0.status.name == name }?.space)
            let snapshots = try Self.decoded(
                [SnapshotDetails].self, environment.run(environment.cli, "snapshot", "list", name, "--json"))

            let duBundle = try Self.du(["-sk"], folder) * 1024
            let duLogical = try Self.du(["-Ask"], folder) * 1024
            print(
                "bundle: allocated \(space.bundle.allocated) du \(duBundle), logical \(space.bundle.logical) du -A \(duLogical)"
            )
            #expect(Self.within(space.bundle.allocated, duBundle) && Self.within(listed.bundle.allocated, duBundle))
            #expect(Self.within(space.bundle.logical, duLogical))
            for details in snapshots {
                let snapshot = folder.appending(path: "snapshots/\(details.record.id.uuidString)")
                let files = try #require(details.space)
                let du = try Self.du(["-sk"], snapshot) * 1024
                let duA = try Self.du(["-Ask"], snapshot) * 1024
                print(
                    "\(details.record.name): allocated \(files.allocated) du \(du), logical \(files.logical) du -A \(duA)"
                )
                #expect(Self.within(files.allocated, du) && Self.within(files.logical, duA), "\(details.record.name)")
                #expect(space.snapshot(details.record.id) == files)
            }
        }

        @Test(.timeLimit(.minutes(10))) func keepsNewMachinesOutOfTimeMachine() async throws {
            let environment = try #require(environment)
            let status = try environment.run(environment.cli, "status")
            guard !status.contains("Time Machine: machines are backed up.") else {
                print("Skipped: with backups on, switching them would clear an exclusion set on one bundle by hand.")
                return
            }
            defer { _ = try? environment.run(environment.cli, "backups", "exclude") }
            #expect(try environment.run(environment.cli, "status").contains("Time Machine: machines are left out."))
            let name = "space-tm-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(environment.cli, "vm", "create", name, "--memory", "1G", "--disk", "8G")
            defer { environment.remove(name) }
            let folder = try bundle(of: name, in: environment)
            func excluded(_ path: URL) throws -> Bool {
                try environment.run(URL(filePath: "/usr/bin/tmutil"), "isexcluded", path.path).contains("[Excluded]")
            }
            #expect(try excluded(folder) && excluded(folder.appending(path: "disk.img")))
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.run(URL(filePath: "/usr/bin/tmutil"), "status").contains("Running = 0")
                }, "no backup runs while machines are included")

            try environment.run(environment.cli, "backups", "include")
            #expect(try !excluded(folder) && !excluded(folder.appending(path: "disk.img")))
            #expect(try environment.run(environment.cli, "status").contains("Time Machine: machines are backed up."))
            let clone = "\(name)-copy"
            try environment.run(environment.cli, "vm", "clone", name, clone)
            defer { environment.remove(clone) }
            #expect(try !excluded(bundle(of: clone, in: environment)))

            try environment.run(environment.cli, "backups", "exclude")
            #expect(try excluded(folder) && excluded(bundle(of: clone, in: environment)))
        }
    }
}
