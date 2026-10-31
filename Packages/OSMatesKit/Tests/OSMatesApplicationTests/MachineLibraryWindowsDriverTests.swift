import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0114: config.json and every snapshot record the driver set the guest got; a revert takes the snapshot's, and one
// that takes the app's set away keeps it from coming back by itself.
extension MachineLibraryTests {
    static let olderSet = WindowsDriverRecord(set: "0123456789abcdef", name: "virtio-win 0.1.285 and WinFsp 2.0")

    func snapshot(_ machine: MachineConfiguration, named name: String) async throws -> SnapshotRecord {
        let current = try await library.machine(named: machine.name)
        let snapshot = try await library.newSnapshot(
            named: name, hardware: current.hardware, includingMemory: false, windowsDrivers: current.windowsDrivers)
        try await library.stageSnapshot(snapshot, of: current)
        try await library.commitSnapshot(snapshot, of: current)
        return snapshot
    }

    func recordDrivers(_ record: WindowsDriverRecord?, undone: String? = nil, of machine: MachineConfiguration)
        async throws
    {
        var current = try await library.machine(named: machine.name)
        current.windowsDrivers = record
        current.windowsDriversUndone = undone
        try await store.update(current)
    }

    @Test func aWindowsCreationRecordsTheSetItsFirstLogonInstalls() async throws {
        let (machine, _) = try await stageWindows(windowsRequest())
        let record = try #require(machine.windowsDrivers)
        #expect(record.set == WindowsDriverSet.current.id && record.isSetup && machine.windowsDriversUndone == nil)
        #expect(try await create(request()).windowsDrivers == nil, "a Linux machine has none")
    }

    @Test func aCloneOfTheMachineCopiesTheRecordAndOfASnapshotTakesTheSnapshots() async throws {
        let (source, _) = try await stageWindows(windowsRequest())
        try await library.commitStaged(source)
        try await recordDrivers(Self.olderSet, of: source)
        let older = try await snapshot(source, named: "older")
        try await recordDrivers(.setup(), undone: "fedcba9876543210", of: source)
        let current = try await library.machine(named: source.name)

        let copy = try await library.clone(
            current, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)
        #expect(copy.windowsDrivers == current.windowsDrivers && copy.windowsDriversUndone == "fedcba9876543210")
        let fromSnapshot = try await library.clone(
            current, files: library.snapshotFiles(older, of: current), snapshot: older, as: "fresh", isEphemeral: false,
            owner: nil)
        #expect(fromSnapshot.windowsDrivers == Self.olderSet && fromSnapshot.windowsDriversUndone == nil)
    }

    @Test func aRevertTakesTheSnapshotsRecordAndMarksTheSetItUndid() async throws {
        let (machine, _) = try await stageWindows(windowsRequest())
        try await library.commitStaged(machine)
        try await recordDrivers(Self.olderSet, of: machine)
        let older = try await snapshot(machine, named: "older")
        try await recordDrivers(.setup(), of: machine)
        let current = try await snapshot(machine, named: "current")
        #expect(current.windowsDrivers?.set == WindowsDriverSet.current.id, "a snapshot records it")

        var reverted = try await library.revert(try await library.machine(named: machine.name), to: older)
        #expect(reverted.windowsDrivers == Self.olderSet)
        #expect(reverted.windowsDriversUndone == WindowsDriverSet.current.id)

        reverted = try await library.revert(reverted, to: current)
        #expect(reverted.windowsDrivers?.set == WindowsDriverSet.current.id && reverted.windowsDriversUndone == nil)

        try await recordDrivers(Self.olderSet, of: machine)
        reverted = try await library.revert(try await library.machine(named: machine.name), to: older)
        #expect(reverted.windowsDriversUndone == nil, "a revert between other sets undoes nothing of this one")
    }

    @Test func aPassesRecordClearsTheUndoneSet() async throws {
        let (machine, _) = try await stageWindows(windowsRequest())
        try await library.commitStaged(machine)
        try await recordDrivers(Self.olderSet, undone: WindowsDriverSet.current.id, of: machine)
        let record = WindowsDriverRecord(
            set: WindowsDriverSet.current.id, name: WindowsDriverSet.current.name, snapshot: UUID(),
            snapshotName: "Before", results: [WindowsDriverResult(item: .viogpudo, outcome: .kept, exitCode: 259)])

        try await library.recordWindowsDrivers(record, of: machine.id)

        let recorded = try await library.machine(named: machine.name)
        #expect(recorded.windowsDrivers == record && recorded.windowsDriversUndone == nil)
    }
}
