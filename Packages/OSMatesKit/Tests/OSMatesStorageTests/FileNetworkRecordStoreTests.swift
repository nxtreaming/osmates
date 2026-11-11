import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesStorage

// The library's networks with fixed addresses, one file beside osmatesd's other records (ADR-0148 point 8, amended).
@Suite struct FileNetworkRecordStoreTests {
    let file = FileManager.default.temporaryDirectory.appending(
        path: "osmates-networks-\(UUID().uuidString)/networks.json")
    var store: FileNetworkRecordStore { FileNetworkRecordStore(file: file) }

    @Test func isEmptyUntilSaved() throws {
        #expect(try store.load() == NetworkRecords())
    }

    @Test func roundTripsAndReplacesTheWholeFile() throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let subnet = try #require(IPv4Subnet("192.168.70.0/24"))
        let fixed = FixedAddress(
            machine: VirtualMachineID(), macAddress: .randomLocallyAdministered(), address: IPv4Address(0xC0A8_460A))
        let records = NetworkRecords([NetworkRecord(name: "lab", mode: .hostOnly, subnet: subnet, addresses: [fixed])])

        try store.save(records)
        #expect(try store.load() == records)
        try store.save(NetworkRecords())
        #expect(try store.load() == NetworkRecords())
        #expect(
            FileNetworkRecordStore.defaultFile.deletingLastPathComponent()
                == FileWatchdogRestartStore.defaultFile.deletingLastPathComponent())
    }

    @Test func aFileThatDoesNotDecodeIsAnError() throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: file)

        #expect(throws: StorageError.self) { try store.load() }
    }
}
