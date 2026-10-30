import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0123 point 1: starting at login is the person's choice for one machine. Clones never take it, a revert keeps it,
// and a machine that ends with its run cannot have it.
extension MachineLibraryTests {
    @Test func clonesDoNotStartAtLogin() async throws {
        let library = onA()
        var source = try await machine(lastRanOn: FakeInstalledApp.a, in: library)
        source = try await library.record(.startsAtLogin(true), for: source)
        #expect(source.startsAtLogin == true)
        let snapshot = try await snapshot(of: source, in: library)

        let clone = try await library.clone(
            source, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)
        let ofSnapshot = try await library.clone(
            source, files: library.snapshotFiles(snapshot, of: source), snapshot: snapshot, as: "kept",
            isEphemeral: false, owner: nil)
        let throwaway = try await library.clone(
            source, files: nil, snapshot: nil, as: "scratch", isEphemeral: true, owner: nil)

        for (clone, name) in [(clone, "copy"), (ofSnapshot, "kept"), (throwaway, "scratch")] {
            #expect(clone.startsAtLogin == nil, "\(name)")
            #expect(try await library.machine(named: name).startsAtLogin == nil, "\(name)")
        }
        let reverted = try await library.revert(source, to: snapshot)
        #expect(reverted.startsAtLogin == true)
        #expect(try await library.machine(named: "dev").startsAtLogin == true)
    }

    @Test func aTemporaryMachineCannotStartAtLogin() async throws {
        let machine = try await machine(lastRanOn: nil, isEphemeral: true, in: onA())

        await #expect(throws: ServiceError.invalidInput(StartAtLogin.temporaryRefusal)) {
            try await library.record(.startsAtLogin(true), for: machine)
        }
        #expect(try await library.record(.startsAtLogin(false), for: machine).startsAtLogin == nil)
    }

    @Test func aMachineWithAnOwnerCannotStartAtLogin() async throws {
        var machine = try await machine(lastRanOn: nil, in: onA())
        machine.owner = MachineOwner(processIdentifier: 4242, startedAt: Date(timeIntervalSince1970: 4242))
        try await store.update(machine)

        await #expect(throws: ServiceError.invalidInput(StartAtLogin.ownedRefusal)) {
            try await library.record(.startsAtLogin(true), for: machine)
        }
        #expect(try await library.record(.startsAtLogin(false), for: machine).startsAtLogin == nil)
        #expect(
            StartAtLogin.ownedRefusal
                == "This machine stops when the program that made it exits, so it can't start at login.")
        #expect(
            StartAtLogin.temporaryRefusal == "A temporary machine is deleted when it stops, so it can't start at login."
        )
    }
}
