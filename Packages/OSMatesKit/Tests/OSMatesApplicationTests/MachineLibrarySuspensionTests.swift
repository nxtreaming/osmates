import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A library machine suspends into its bundle; an installation has nowhere to (ADR-0064).
extension MachineLibraryTests {
    @Test func specCarriesTheSuspensionPlace() async throws {
        let machine = try await create(request())

        let spec = try await library.startSpec(for: machine)

        #expect(spec.suspension == store.bundle(for: machine.id).suspension.url)
        #expect(spec.savedState == nil)
    }

    @Test func installSpecsHaveNoSuspensionPlace() async throws {
        let (windowsMachine, windows) = try await stageWindows(windowsRequest())
        let (_, macOS) = try await stageMacOS(macOSRequest())

        #expect(windows.suspension == nil && macOS.suspension == nil)
        #expect(windowsMachine.isEphemeral == false, "the place is left out for the installation, not the machine")
    }

    @Test func readsAndDiscardsASuspension() async throws {
        let machine = try await create(request())
        let suspension = Suspension(savedAt: .now, hostBuild: nil, bytes: 1, flushed: false, networkPath: .direct)
        await store.suspend(machine.id, suspension)

        #expect(await library.suspension(of: machine) == .saved(suspension))
        try await library.discardSuspension(of: machine)
        #expect(await library.suspension(of: machine) == nil)
    }

    @Test func readsASuspensionItCannotDecodeAsHeld() async throws {
        let machine = try await create(request())
        await store.suspendUnreadably(machine.id, because: "no key withoutNetwork")

        guard case .unreadable(let reason) = await library.suspension(of: machine) else {
            Issue.record("a record that cannot be read was taken for no suspension")
            return
        }
        #expect(reason.contains("no key withoutNetwork"))
        try await library.discardSuspension(of: machine)
        #expect(await library.suspension(of: machine) == nil)
    }

    // A resume keeps the generation the guest holds; a clone or a revert gives a new one.
    @Test func sameGenerationOnResume() async throws {
        let machine = try await stageWindows(windowsRequest()).0
        try await library.commitStaged(machine)
        let first = try #require(try await library.startSpec(for: machine).generation)
        await store.suspend(
            machine.id, Suspension(savedAt: .now, hostBuild: nil, bytes: 1, flushed: true, networkPath: .direct))

        let resumed = try await library.startSpec(for: try await library.machine(named: machine.name))

        #expect(resumed.generation == first)
    }
}
