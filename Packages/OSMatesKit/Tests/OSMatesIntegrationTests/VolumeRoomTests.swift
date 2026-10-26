import Darwin
import Foundation
import OSMatesDomain
import Testing

// A Virtualization.framework machine pauses before its volume fills, as no guest write may fail for room (ADR-0073).
// Each test fills a disk image volume of its own, never the Mac's.
extension IntegrationTests {
    @Suite struct VolumeRoom {
        let environment = IntegrationEnvironment.current
        static let gibibyte = 1 << 30

        // How late APFS charges a cached overwrite of blocks a clone shares to the volume's free space: the reserve's
        // second part has to cover 2 GB/s over that lag.
        @Test(.timeLimit(.minutes(10)))
        func chargesOverwritesOfSharedBlocks() async throws {
            let environment = try #require(environment)
            let unique = UUID().uuidString.prefix(8).lowercased()
            let volume = try ImageVolume.attach(
                size: "16g", named: "osmates-room-\(unique)",
                at: environment.workDirectory.appending(path: "room-\(unique).dmg"))
            defer { volume.eject() }
            let base = try volume.fill("base.img", bytes: 4 * Self.gibibyte)
            var delays: [Duration] = []
            for (index, pattern) in [Overwrite.sequential, .random].enumerated() {
                let clone = volume.mountPoint.appending(path: "clone-\(index).img")
                #expect(copyfile(base.path, clone.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0)
                delays.append(try Self.chargeDelay(overwriting: clone, pattern, on: volume))
            }
            let delay = try #require(delays.max())
            let charged = Double(2_000_000_000) * (delay / .seconds(1))
            print("VOLUME-ROOM charge delay \(delays.map { $0 / .seconds(1) }) s; 2 GB/s over it: \(charged) bytes")
            #expect(
                charged <= Double(HostRoom.sharedOverwrites),
                "APFS charged an overwrite \(delay) after it: the reserve's part for shared blocks is too small")
        }

        enum Overwrite {
            // 1 MiB writes in order.
            case sequential
            // 64 KiB writes at random offsets, each once.
            case random

            var chunk: Int { self == .sequential ? 1 << 20 : 64 << 10 }
        }

        // The longest time from a write to f_bavail falling by it, writing 4 GiB at 2 GB/s through the cache and
        // reading f_bavail every 50 ms for 10 s, without a sync until the end.
        static func chargeDelay(overwriting file: URL, _ pattern: Overwrite, on volume: ImageVolume) throws
            -> Duration
        {
            let descriptor = open(file.path, O_WRONLY)
            try #require(descriptor >= 0)
            defer { close(descriptor) }
            let size = 4 * gibibyte
            let chunk = pattern.chunk
            var offsets = Array(stride(from: 0, to: size, by: chunk))
            if pattern == .random {
                offsets.shuffle()
            }
            let buffer = [UInt8](repeating: 0x5A, count: chunk)
            let clock = ContinuousClock()
            let start = clock.now
            let before = UInt64(volume.freeSpace)
            var written: [(at: ContinuousClock.Instant, bytes: UInt64)] = []
            var readings: [(at: ContinuousClock.Instant, fall: UInt64)] = []
            var nextReading = start
            var done = 0
            // 2 GB/s: 64 KiB every 32.8 µs, 1 MiB every 524 µs.
            let pace = Duration.nanoseconds(Int64(Double(chunk) / 2e9 * 1e9))
            while clock.now - start < .seconds(10) {
                if done < offsets.count, clock.now >= start + pace * done {
                    let wrote = buffer.withUnsafeBytes {
                        pwrite(descriptor, $0.baseAddress, chunk, off_t(offsets[done]))
                    }
                    try #require(wrote == chunk, "pwrite: \(String(cString: strerror(errno)))")
                    done += 1
                    if done * chunk % (64 << 20) == 0 {
                        written.append((clock.now, UInt64(done * chunk)))
                    }
                }
                if clock.now >= nextReading {
                    let available = UInt64(volume.freeSpace)
                    readings.append((clock.now, before > available ? before - available : 0))
                    nextReading = clock.now + .milliseconds(50)
                }
                if done == offsets.count {
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
            #expect(fcntl(descriptor, F_FULLFSYNC) == 0)
            let synced = UInt64(volume.freeSpace)
            print(
                "VOLUME-ROOM \(pattern): \(done * chunk) bytes written, \(before - min(before, synced)) charged by the sync"
            )
            // Within 64 MiB of the bytes written, as APFS's metadata moves the volume's figure too.
            let tolerance: UInt64 = 64 << 20
            var longest = Duration.zero
            for write in written where write.bytes > tolerance {
                let charge = readings.first { $0.at >= write.at && $0.fall + tolerance >= write.bytes }
                longest = max(longest, (charge?.at ?? clock.now) - write.at)
            }
            return longest
        }

        // A machine of the Linux test guest whose data disk is on the image volume, booted with `options`.
        func boot(_ id: VirtualMachineID, data: URL, options: String, in environment: IntegrationEnvironment) throws
            -> VirtualMachineSpec
        {
            let log = environment.workDirectory.appending(path: "volume-room-\(id).console.log")
            try? FileManager.default.removeItem(at: log)
            var spec = VirtualMachineSpec(
                name: "volume-room", cpuCount: 2, memorySize: 1 << 30,
                boot: .linuxKernel(
                    LinuxKernelBoot(
                        kernel: environment.guest.appending(path: "Image"),
                        initialRamdisk: environment.guest.appending(path: "initramfs.cpio.gz"),
                        commandLine: "console=hvc0 \(options)")),
                disks: [DiskSpec(image: data)], serialConsoleLog: log)
            spec.id = id
            let url = environment.workDirectory.appending(path: "volume-room-\(id).json")
            try JSONEncoder().encode(spec).write(to: url)
            try environment.run(environment.cli, "vm", "start", url.path)
            return spec
        }

        func waitForConsole(
            _ spec: VirtualMachineSpec, _ marker: String, in environment: IntegrationEnvironment,
            timeout: Duration = .seconds(180)
        ) async throws -> Bool {
            try await environment.eventually(timeout: timeout) { environment.console(of: spec).contains(marker) }
        }

        // Fills the image volume until `left` bytes are free, with a 4 GiB file a test removes to give room back.
        func fill(_ volume: ImageVolume, leaving left: Int) throws -> (URL, URL) {
            let room = try volume.fill("room", bytes: 4 * Self.gibibyte)
            let rest = try volume.fill("rest", bytes: max(0, volume.freeSpace - left))
            return (room, rest)
        }

        // The guest writes 4 GiB, into new blocks or over blocks a snapshot shares, onto a volume with 7 GiB free:
        // the machine pauses before any write fails, stays paused, and goes on once a filler goes. The guest then
        // remounts its disk read-only, so that the stop after it leaves nothing for e2fsck to correct.
        func pausesBeforeAnyWriteFails(
            _ spec: VirtualMachineSpec, _ load: String, on volume: ImageVolume, room: URL,
            in environment: IntegrationEnvironment
        ) async throws {
            func state() -> VirtualMachineState? { try? environment.status(of: spec)?.state }
            func console() -> String { environment.console(of: spec) }
            #expect(
                try await environment.eventually(timeout: .seconds(120)) { state() == .paused },
                "\(console().suffix(2000))")
            let free = volume.freeSpace
            let detail = try environment.status(of: spec)?.detail ?? ""
            #expect(detail.contains("data.img is nearly full"), "\(detail)")
            #expect(free >= 2 * Self.gibibyte, "\(free) bytes free at the pause")
            let bursts = console().components(separatedBy: "\(load) ").count
            try await Task.sleep(for: .seconds(40))
            #expect(state() == .paused)
            #expect(console().components(separatedBy: "\(load) ").count == bursts, "no writer finished while paused")
            try FileManager.default.removeItem(at: room)
            let freed = ContinuousClock.now
            #expect(
                try await environment.eventually(timeout: .seconds(20)) { state() == .running },
                "running within 10 s of the volume having 6 GiB for 3 s")
            #expect(ContinuousClock.now - freed < .seconds(15))
            // The worker's log has each pause with the volume's free space; it is read while the worker runs.
            let pauses = try environment.workerLog(of: spec.name, since: .distantPast).compactMap {
                $0.firstMatch(of: /pauses for room with ([0-9]+) bytes free/).flatMap { Int($0.output.1) }
            }
            #expect(!pauses.isEmpty && pauses.allSatisfy { $0 >= 2 * Self.gibibyte }, "\(pauses)")
            for writer in 0..<4 {
                #expect(
                    try await waitForConsole(spec, "OSMATES-TEST-GUEST \(load) \(writer) done", in: environment),
                    "\(console().suffix(2000))")
            }
            #expect(
                try await waitForConsole(spec, "OSMATES-TEST-GUEST \(load) read-only", in: environment),
                "\(console().suffix(2000))")
            let text = console()
            for error in [" error, dev ", "Buffer I/O error", "EXT4-fs error"] {
                #expect(!text.contains(error), "the guest saw an I/O error: \(text.suffix(2000))")
            }
            #expect(try !environment.events(of: spec).contains { $0.contains("the guest saw a disk error") })
        }

        // After the writes: e2fsck finds the guest's file system clean, and every burst file has its SHA-256.
        func checkDisk(_ id: VirtualMachineID, data: URL, in environment: IntegrationEnvironment) async throws {
            let spec = try boot(id, data: data, options: "osmates.disk=check", in: environment)
            #expect(try await waitForConsole(spec, "OSMATES-TEST-GUEST check-burst", in: environment))
            let text = environment.console(of: spec)
            #expect(text.contains("OSMATES-TEST-GUEST check e2fsck=0 "), "\(text.suffix(2000))")
            #expect(text.contains("OSMATES-TEST-GUEST check-burst files=4 bad=0"), "\(text.suffix(2000))")
            environment.stop(spec)
        }

        // Every boot has the same identifier: the deferred stop ends the one running at the end, before the eject.
        @Test(.timeLimit(.minutes(30)))
        func pausesBeforeTheVolumeFills() async throws {
            let environment = try #require(environment)
            let unique = UUID().uuidString.prefix(8).lowercased()
            let volume = try ImageVolume.attach(
                size: "16g", named: "osmates-room-\(unique)",
                at: environment.workDirectory.appending(path: "room-\(unique).dmg"))
            defer { volume.eject() }
            let data = volume.mountPoint.appending(path: "data.img")
            FileManager.default.createFile(atPath: data.path, contents: nil)
            try FileHandle(forWritingTo: data).truncate(atOffset: 10 << 30)
            let id = VirtualMachineID()

            var spec = try boot(id, data: data, options: "osmates.disk=format", in: environment)
            defer { environment.stop(spec) }
            #expect(try await waitForConsole(spec, "OSMATES-TEST-GUEST disk mounted", in: environment))
            environment.stop(spec)
            let (room, _) = try fill(volume, leaving: 7 * Self.gibibyte)
            spec = try boot(id, data: data, options: "osmates.load=burst", in: environment)
            try await pausesBeforeAnyWriteFails(spec, "burst", on: volume, room: room, in: environment)
            environment.stop(spec)
            try await checkDisk(id, data: data, in: environment)
        }

        @Test(.timeLimit(.minutes(30)))
        func pausesBeforeOverwritesOfASnapshotFill() async throws {
            let environment = try #require(environment)
            let unique = UUID().uuidString.prefix(8).lowercased()
            let volume = try ImageVolume.attach(
                size: "16g", named: "osmates-room-\(unique)",
                at: environment.workDirectory.appending(path: "room-\(unique).dmg"))
            defer { volume.eject() }
            let data = volume.mountPoint.appending(path: "data.img")
            FileManager.default.createFile(atPath: data.path, contents: nil)
            try FileHandle(forWritingTo: data).truncate(atOffset: 10 << 30)
            let id = VirtualMachineID()

            var spec = try boot(id, data: data, options: "osmates.disk=format osmates.load=burst", in: environment)
            defer { environment.stop(spec) }
            #expect(try await waitForConsole(spec, "OSMATES-TEST-GUEST burst read-only", in: environment))
            environment.stop(spec)
            // A disk snapshot is a clone: every block the guest overwrites next takes new room.
            let snapshot = volume.mountPoint.appending(path: "data-snapshot.img")
            #expect(copyfile(data.path, snapshot.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0)
            let (room, _) = try fill(volume, leaving: 7 * Self.gibibyte)
            spec = try boot(id, data: data, options: "osmates.load=overwrite", in: environment)
            try await pausesBeforeAnyWriteFails(spec, "overwrite", on: volume, room: room, in: environment)
            environment.stop(spec)
            try await checkDisk(id, data: data, in: environment)
        }
    }
}
