import Darwin
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesPlatform

@Suite(.timeLimit(.minutes(1))) struct HostAddressMonitorTests {
    typealias Entry = HostAddressMonitor.Entry

    // Reads in turn, each a list or an errno; the last repeats.
    final class Reads: Sendable {
        let results: Locked<[Result<[Entry], HostAddressReadError>]>

        init(_ results: [Result<[Entry], HostAddressReadError>]) {
            self.results = Locked(results)
        }

        var reader: HostAddressMonitor.Reader {
            { () throws(HostAddressReadError) -> [Entry] in
                let next = self.results.withLock { results in
                    results.count > 1 ? results.removeFirst() : results[0]
                }
                return try next.get()
            }
        }
    }

    static let en0 = Entry(
        interface: "en0", flags: Int32(IFF_UP | IFF_BROADCAST), address: [192, 168, 50, 54], prefixLength: 24,
        broadcast: [192, 168, 50, 255])
    static let utun = Entry(
        interface: "utun3", flags: Int32(IFF_UP | IFF_POINTOPOINT), address: [10, 8, 0, 2], prefixLength: 32)

    static func monitor(_ reads: Reads, log: @escaping @Sendable (String) -> Void = { _ in }) -> HostAddressMonitor {
        HostAddressMonitor(reader: reads.reader, retryWait: .milliseconds(1), interval: .seconds(3600), log: log)
    }

    @Test func marksLoopbackAddresses() throws {
        let list = try HostAddressMonitor(log: { _ in }).read()
        #expect(list.contains { $0.address == IPAddress("127.0.0.1") && $0.isLoopback })
        #expect(list.contains { $0.address == IPAddress("::1") && $0.isLoopback })
    }

    @Test func clearsEmbeddedZones() throws {
        let zoned = Entry(
            interface: "en0", flags: Int32(IFF_UP),
            address: [0xFE, 0x80, 0, 0x11] + Array(repeating: 0, count: 11) + [1],
            prefixLength: 64)
        let list = try Self.monitor(Reads([.success([zoned])])).read()
        #expect(list.map(\.address) == [IPAddress("fe80::1")!])
    }

    @Test func readsTheReportedBroadcast() throws {
        let alias = Entry(
            interface: "bridge100", flags: Int32(IFF_UP | IFF_BROADCAST), address: [10, 77, 3, 1], prefixLength: 24,
            broadcast: [10, 77, 3, 127])
        let peer = Entry(
            interface: "utun3", flags: Int32(IFF_UP | IFF_POINTOPOINT), address: [10, 8, 0, 2], prefixLength: 32,
            broadcast: [10, 8, 0, 1])
        let list = try Self.monitor(Reads([.success([alias, peer])])).read()
        #expect(list.first?.broadcast == IPv4Address("10.77.3.127"))
        #expect(list.last?.broadcast == nil, "a point-to-point interface's is its peer")
        #expect(list.last?.isPointToPoint == true)
    }

    @Test func reportsOnlyChanges() {
        let reads = Reads([.success([Self.en0]), .success([Self.en0]), .success([Self.en0, Self.utun])])
        let monitor = Self.monitor(reads)
        let seen = Locked<[HostAddressRead]>([])
        monitor.start { read in seen.withLock { $0.append(read) } }
        for _ in 0..<3 { monitor.refresh() }
        monitor.stop()
        #expect(seen.value.map(\.interfaces.count) == [1, 2])
        #expect(seen.value.map(\.sequence) == [1, 3], "every read that succeeded takes a number")
    }

    // Snapshot A, then B on a notice and every tick: B goes on once, numbered after A.
    @Test func handsOnWhatDiffersFromTheSnapshotOnce() throws {
        let reads = Reads([.success([Self.en0]), .success([Self.en0, Self.utun])])
        let monitor = Self.monitor(reads)
        let snapshot = try monitor.snapshot()
        let seen = Locked<[HostAddressRead]>([])
        monitor.start { read in seen.withLock { $0.append(read) } }
        for _ in 0..<4 { monitor.refresh() }
        monitor.stop()
        #expect(snapshot.sequence == 1 && snapshot.interfaces.count == 1)
        #expect(seen.value.map(\.sequence) == [2])
        #expect(seen.value.first?.interfaces.count == 2)
        let unchanged = Self.monitor(Reads([.success([Self.en0])]))
        _ = try unchanged.snapshot()
        let none = Locked(0)
        unchanged.start { _ in none.withLock { $0 += 1 } }
        unchanged.refresh()
        unchanged.stop()
        #expect(none.value == 0, "the snapshot's list is the last one")
    }

    @Test func aFailedReadIsAnErrorNotAnEmptyList() {
        let monitor = Self.monitor(Reads([.failure(HostAddressReadError(code: ENOMEM))]))
        #expect(throws: HostAddressReadError(code: ENOMEM)) { try monitor.read() }
    }

    @Test func aSnapshotRetriesThenThrows() throws {
        let failure = HostAddressReadError(code: ENOBUFS)
        let recovers = Self.monitor(Reads([.failure(failure), .failure(failure), .success([Self.en0])]))
        #expect(try recovers.snapshot().interfaces.count == 1)
        let fails = Self.monitor(
            Reads([.failure(failure), .failure(failure), .failure(HostAddressReadError(code: EIO)), .success([])]))
        #expect(throws: HostAddressReadError(code: EIO)) { try fails.snapshot() }
    }

    @Test func aFailedRefreshKeepsTheLastList() {
        let failure = HostAddressReadError(code: ENOMEM)
        let reads = Reads([
            .success([Self.en0]), .failure(failure), .failure(failure), .success([Self.en0, Self.utun]),
        ])
        let lines = Locked<[String]>([])
        let monitor = Self.monitor(reads) { line in lines.withLock { $0.append(line) } }
        let seen = Locked<[HostAddressRead]>([])
        monitor.start { read in seen.withLock { $0.append(read) } }
        for _ in 0..<4 { monitor.refresh() }
        monitor.stop()
        #expect(seen.value.map(\.interfaces.count) == [1, 2], "the failures in between hand nothing on")
        #expect(lines.value.count == 2, "a streak's start and its end: \(lines.value)")
    }
}
