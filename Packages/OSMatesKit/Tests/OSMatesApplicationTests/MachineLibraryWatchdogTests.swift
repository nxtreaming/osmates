import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0158: clones never take the watchdog, a revert keeps it, and a temporary machine cannot have it.
extension MachineLibraryTests {
    @Test func clonesHaveNoWatchdog() async throws {
        let library = onA()
        var source = try await machine(lastRanOn: FakeInstalledApp.a, in: library)
        source = try await library.record(.watchdog(true), for: source)
        #expect(source.watchdog == true)
        let snapshot = try await snapshot(of: source, in: library)

        let clone = try await library.clone(
            source, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)
        let ofSnapshot = try await library.clone(
            source, files: library.snapshotFiles(snapshot, of: source), snapshot: snapshot, as: "kept",
            isEphemeral: false, owner: nil)

        for (clone, name) in [(clone, "copy"), (ofSnapshot, "kept")] {
            #expect(clone.watchdog == nil, "\(name)")
            #expect(try await library.machine(named: name).watchdog == nil, "\(name)")
        }
        let reverted = try await library.revert(source, to: snapshot)
        #expect(reverted.watchdog == true)
    }

    @Test func aTemporaryMachineHasNoWatchdog() async throws {
        let machine = try await machine(lastRanOn: nil, isEphemeral: true, in: onA())

        await #expect(throws: ServiceError.invalidInput(Watchdog.temporaryRefusal)) {
            try await library.record(.watchdog(true), for: machine)
        }
        #expect(try await library.record(.watchdog(false), for: machine).watchdog == nil)
        #expect(
            Watchdog.temporaryRefusal
                == "A temporary machine is deleted when it stops, so its watchdog can't start it again.")
    }
}
