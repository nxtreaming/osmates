import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Before a machine starts, each engine gives every writable disk that shares its data one of its own (ADR-0053).
@Suite(.timeLimit(.minutes(1))) struct DiskImageCopierTests {
    static let root = URL(filePath: "/dev.osmate/disk.img")
    static let data = URL(filePath: "/dev.osmate/data.img")
    static let iso = URL(filePath: "/dev.osmate/install.iso")
    static let readOnly = URL(filePath: "/dev.osmate/tools.img")

    static func spec(_ disks: [DiskSpec]) -> VirtualMachineSpec {
        VirtualMachineSpec(
            name: "dev", cpuCount: 2, memorySize: 2 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/dev.osmate/nvram.bin"))), disks: disks)
    }

    @Test func separatesOnlyWritableDisks() async {
        let copier = FakeDiskImageCopier(shared: [Self.root, Self.iso, Self.readOnly])
        var spec = Self.spec([DiskSpec(image: Self.root), DiskSpec(image: Self.readOnly, readOnly: true)])
        spec.discDrives = [DiscDrive(disc: Self.iso)]

        let outcomes = await copier.separateDisks(of: spec)

        #expect(copier.separated == [Self.root])
        #expect(outcomes.map(\.image) == [Self.root])
    }

    @Test func goesOnPastADiskItCannotSeparate() async throws {
        let copier = FakeDiskImageCopier(shared: [Self.data], failing: [Self.root])
        let spec = Self.spec([DiskSpec(image: Self.root), DiskSpec(image: Self.data)])

        let outcomes = await copier.separateDisks(of: spec)

        #expect(outcomes.map(\.image) == [Self.root, Self.data])
        #expect(throws: FakeDiskImageCopier.Refused.self) { try outcomes[0].outcome.get() }
        #expect(try outcomes[1].outcome.get() == .milliseconds(1))
        #expect(copier.separated == [Self.data])
    }
}
