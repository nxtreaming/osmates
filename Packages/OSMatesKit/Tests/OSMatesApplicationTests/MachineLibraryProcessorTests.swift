import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0096: an engine machine keeps the processor it was made with through clones, reverts and starts, and only the
// person renames it.
extension MachineLibraryTests {
    func processor(in spec: VirtualMachineSpec) -> ProcessorModel? {
        guard case .firmware(let boot) = spec.boot else { return nil }
        return boot.processor
    }

    @Test func createsWindowsMachinesWithTheStandardProcessor() async throws {
        let (machine, install) = try await stageWindows(windowsRequest())

        #expect(machine.processor == .standard)
        #expect(processor(in: install) == .standard, "Setup's boot sees it too")
        #expect(try await create(request()).processor == nil)
    }

    @Test func recordsARename() async throws {
        let machine = try await windowsMachine()

        let renamed = try await library.record(.processorName("Lab CPU"), for: machine)

        #expect(renamed.processor?.name == "Lab CPU")
        #expect(try await stored(machine).processor == renamed.processor)
        let started = try await library.startSpec(for: try await stored(machine))
        #expect(
            processor(in: started)
                == ProcessorModel(manufacturer: "OSMates", name: "Lab CPU", clockSpeed: 3072, midr: 0x610F_0000))
    }

    // A processor is a model many PCs share; the identifier, and the serial number from it, tell clones apart.
    @Test func clonesKeepTheSourcesProcessor() async throws {
        let original = try await windowsMachine()
        let snapshot = SnapshotRecord(name: "before", includesMemory: false, hardware: original.hardware)
        let source = try await library.record(.processorName("Renamed CPU"), for: original)

        let clone = try await library.clone(
            source, files: nil, snapshot: nil, as: "win-copy", isEphemeral: false, owner: nil)
        let run = try await library.clone(
            source, files: nil, snapshot: nil, as: "win-run", isEphemeral: true, owner: nil)
        let atSnapshot = try await library.clone(
            source, files: nil, snapshot: snapshot, as: "win-before", isEphemeral: false, owner: nil)

        for copy in [clone, run, atSnapshot] {
            #expect(copy.processor == source.processor, "\(copy.name)")
            #expect(copy.id != source.id)
            #expect(processor(in: try await library.startSpec(for: copy)) == source.processor, "\(copy.name)")
        }
    }

    // Its saved guest saw the processor it was saved with.
    @Test func aMemoryRevertBringsTheProcessorBack() async throws {
        let machine = try await windowsMachine()
        let snapshot = SnapshotRecord(
            name: "warm", includesMemory: true, hardware: machine.hardware, networkPath: .direct)
        _ = try await library.record(.processorName("Renamed CPU"), for: machine)

        let reverted = try await library.revert(try await stored(machine), to: snapshot)

        #expect(reverted.processor == .standard)
        #expect(try await stored(machine).processor == .standard)
    }

    @Test func aDiskRevertKeepsTodays() async throws {
        let machine = try await windowsMachine()
        let snapshot = SnapshotRecord(name: "cold", includesMemory: false, hardware: machine.hardware)
        _ = try await library.record(.processorName("Renamed CPU"), for: machine)

        let reverted = try await library.revert(try await stored(machine), to: snapshot)

        #expect(reverted.processor?.name == "Renamed CPU")
    }
}
