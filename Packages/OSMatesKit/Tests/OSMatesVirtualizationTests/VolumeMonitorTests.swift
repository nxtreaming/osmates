import Foundation
import OSMatesDomain
import OSMatesExpectations
import Synchronization
import Testing

@testable import OSMatesVirtualization

// The free space of a machine's volumes, read again and again on a queue of the monitor's own (ADR-0073).
@Suite(.timeLimit(.minutes(1))) struct VolumeMonitorTests {
    static let gibibyte: UInt64 = 1 << 30
    let disk = URL(filePath: "/v1/disk.img")
    let variables = URL(filePath: "/v1/efi-variables.fd")
    let data = URL(filePath: "/v2/data.img")

    // Each file's volume and free space, and the clock the monitor reads.
    final class Host: Sendable {
        let volumes = Mutex<[String: (volume: UInt64, available: UInt64)]>([:])
        let time = Mutex(ContinuousClock.now)
        let base = Mutex(HostRoom.reserve)
        let reports = Mutex<[VolumeMonitor.Report]>([])
        let reads = Mutex(0)

        func set(_ path: URL, volume: UInt64, available: UInt64) {
            volumes.withLock { $0[path.path] = (volume, available) }
        }

        func read(_ file: URL) -> (volume: UInt64, available: UInt64)? {
            reads.withLock { $0 += 1 }
            return volumes.withLock { $0[file.path] }
        }

        func advance(_ duration: Duration) {
            time.withLock { $0 += duration }
        }

        var all: [VolumeMonitor.Report] { reports.withLock { $0 } }
    }

    func monitor(_ files: [URL], on host: Host) -> VolumeMonitor {
        VolumeMonitor(
            files: files, read: host.read, base: { host.base.withLock { $0 } }, now: { host.time.withLock { $0 } },
            report: { report in host.reports.withLock { $0.append(report) } })
    }

    // Readings every 250 ms for `seconds`.
    func read(_ monitor: VolumeMonitor, on host: Host, for seconds: Double) {
        for _ in 0..<Int(seconds * 4) {
            host.advance(.milliseconds(250))
            monitor.readOnce()
        }
    }

    @Test func watchesAVolumeOnceForAllItsFiles() {
        let host = Host()
        host.set(disk, volume: 1, available: 3 * Self.gibibyte)
        host.set(variables, volume: 1, available: 3 * Self.gibibyte)
        let monitor = monitor([disk, variables], on: host)
        monitor.readOnce()
        #expect(
            host.all == [.hold(.volumeLow(path: disk.path, resumesAt: 6 << 30), free: 3 * Self.gibibyte)],
            "named by its first file")
    }

    @Test func namesTheVolumeThatRanLowFirst() {
        let host = Host()
        host.set(disk, volume: 1, available: 10 * Self.gibibyte)
        host.set(data, volume: 2, available: 3 * Self.gibibyte)
        let monitor = monitor([disk, data], on: host)
        monitor.readOnce()
        #expect(host.all == [.hold(.volumeLow(path: data.path, resumesAt: 6 << 30), free: 3 * Self.gibibyte)])
        host.set(disk, volume: 1, available: 3 * Self.gibibyte)
        read(monitor, on: host, for: 2.5)
        #expect(host.all.count == 1, "the second volume does not change the reason")
        host.set(data, volume: 2, available: 10 * Self.gibibyte)
        read(monitor, on: host, for: 3.25)
        #expect(host.all.last == .hold(.volumeLow(path: disk.path, resumesAt: 6 << 30), free: 3 * Self.gibibyte))
        host.set(disk, volume: 1, available: 10 * Self.gibibyte)
        read(monitor, on: host, for: 3.25)
        #expect(host.all.last == .hold(nil, free: nil))
        #expect(host.all.count == 3)
    }

    @Test func readsANewBaseOnceASecond() {
        let host = Host()
        host.set(disk, volume: 1, available: 10 * Self.gibibyte)
        let monitor = monitor([disk], on: host)
        monitor.readOnce()
        host.base.withLock { $0 = 20 << 30 }
        host.advance(.milliseconds(500))
        monitor.readOnce()
        #expect(host.all.isEmpty, "not read yet")
        host.advance(.milliseconds(500))
        monitor.readOnce()
        #expect(host.all == [.hold(.volumeLow(path: disk.path, resumesAt: 22 << 30), free: 10 * Self.gibibyte)])
    }

    @Test func refusesALiftUnderTheLastResort() {
        let host = Host()
        host.set(disk, volume: 1, available: 400 << 20)
        let monitor = monitor([disk], on: host)
        monitor.readOnce()
        #expect(!monitor.allowsLift)
        host.set(disk, volume: 1, available: 3 * Self.gibibyte)
        read(monitor, on: host, for: 1.25)
        #expect(monitor.allowsLift)
    }

    @Test func holdsAgainWhenALiftUsesUpTheRoom() {
        let host = Host()
        host.set(disk, volume: 1, available: 3 * Self.gibibyte)
        let monitor = monitor([disk], on: host)
        monitor.readOnce()
        monitor.setLifted(true)
        host.set(disk, volume: 1, available: 2 * Self.gibibyte)
        host.advance(.milliseconds(50))
        monitor.readOnce()
        #expect(!host.all.contains(.runningOut), "2 GiB, after a fall of 1 GiB")
        host.set(disk, volume: 1, available: 1 * Self.gibibyte)
        host.advance(.milliseconds(50))
        monitor.readOnce()
        host.advance(.milliseconds(50))
        monitor.readOnce()
        #expect(host.all.filter { $0 == .runningOut }.count == 1, "once a lift")
    }

    @Test func readsFasterWhileLifted() {
        let host = Host()
        host.set(disk, volume: 1, available: 10 * Self.gibibyte)
        let monitor = monitor([disk], on: host)
        monitor.start()
        defer { monitor.stop() }
        #expect(monitor.currentInterval == .milliseconds(250))
        monitor.setLifted(true)
        #expect(monitor.currentInterval == .milliseconds(50))
        monitor.setLifted(false)
        #expect(monitor.currentInterval == .milliseconds(250))
    }

    // Three reads of 100 ms polled every 10 ms, none while another runs, however long a loaded Mac takes for them.
    @Test func keepsOneReadInFlight() async throws {
        let inFlight = Mutex((now: 0, most: 0, reads: 0))
        let monitor = VolumeMonitor(
            files: [disk],
            read: { _ in
                inFlight.withLock {
                    $0.now += 1
                    $0.most = max($0.most, $0.now)
                }
                Thread.sleep(forTimeInterval: 0.1)
                inFlight.withLock {
                    $0.now -= 1
                    $0.reads += 1
                }
                return (1, 10 << 30)
            }, base: { HostRoom.reserve }, interval: .milliseconds(10), liftedInterval: .milliseconds(5),
            report: { _ in })
        monitor.start()
        try await eventually { inFlight.withLock { $0.reads } >= 3 }
        monitor.stop()
        #expect(inFlight.withLock { $0.most } == 1)
    }

    @Test func endsReportsAtItsStop() {
        let host = Host()
        host.set(disk, volume: 1, available: 3 * Self.gibibyte)
        let monitor = monitor([disk], on: host)
        monitor.stop()
        monitor.readOnce()
        #expect(host.all.isEmpty)
    }

    // statfs(2) of a real file.
    @Test func readsTheVolumeOfAFile() throws {
        let reading = try #require(VolumeMonitor.freeSpace(FileManager.default.temporaryDirectory))
        #expect(reading.available > 0)
        let again = try #require(VolumeMonitor.freeSpace(FileManager.default.temporaryDirectory.appending(path: ".")))
        #expect(again.volume == reading.volume)
    }
}
