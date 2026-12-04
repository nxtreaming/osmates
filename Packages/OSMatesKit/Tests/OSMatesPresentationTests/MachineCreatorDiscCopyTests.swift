import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Linux from an ISO reads the ISO where it is, except on Apple Virtualization from another volume, whose creation
// copies it into the machine: the form says so and counts its room, and Create hands the file (ADR-0204).
extension MachineCreatorModelTests {
    static let externalISO = URL(filePath: "/Volumes/T7/ubuntu-26.04.1-desktop-arm64.iso")
    static let externalVolume = "7A1B2C3D-0000-4000-8000-0000000000E7"

    func externalISOModel(on volume: String = externalVolume) async throws -> MachineCreatorModel {
        let model = try await makeModel(discVolume: { _ in volume })
        await model.loadVolumes()
        try choose(MachineTemplate.linuxISOID, in: model)
        await model.chooseFile(
            try FakeHandedFiles.make(
                Data(count: 1024), named: Self.externalISO.lastPathComponent, opened: Self.externalISO))
        return model
    }

    @Test func countsTheISOOnlyWhereAppleVirtualizationCopiesIt() async throws {
        let model = try await externalISOModel()
        try await eventually(timeout: .seconds(3)) { model.fileInfo != nil && model.estimate != nil }
        #expect(!model.copiesDisc, "the engine reads it where it is")
        #expect(model.estimate?.mediaCopy == 0)

        model.engine = .virtualization
        #expect(model.copiesDisc)
        try await eventually(timeout: .seconds(3)) { model.estimate?.mediaCopy == 1024 }
    }

    @Test func anISOOnTheMachinesVolumeIsNotCopied() async throws {
        let model = try await externalISOModel(on: FakeMachineStore.startupVolume)
        model.engine = .virtualization
        try await eventually(timeout: .seconds(3)) { model.fileInfo != nil && model.estimate != nil }
        #expect(!model.copiesDisc && model.estimate?.mediaCopy == 0)
    }

    @Test func createHandsTheISOThatOsmatesdCopiesForAppleVirtualization() async throws {
        await store.placeOnAnotherVolume(URL(filePath: "/Volumes/T7"))
        let model = try await externalISOModel()
        model.engine = .virtualization
        try await eventually(timeout: .seconds(3)) { model.canCreate }

        _ = try #require(await model.create())

        try await eventually(timeout: .seconds(3)) { await store.configurations.values.first?.disc != nil }
        let machine = try #require(await store.configurations.values.first)
        let copy = store.bundle(for: machine.id).copiedDisc(named: Self.externalISO.lastPathComponent)
        #expect(machine.disc == copy)
        #expect(await store.received[copy] == Data(count: 1024))
    }
}
