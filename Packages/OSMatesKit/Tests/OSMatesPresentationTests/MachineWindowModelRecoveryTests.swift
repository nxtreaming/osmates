import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0104: the machine's window offers starts and a start from the disk, and ADR-0164 point 18 the plans and the
// account.
extension MachineWindowModelTests {
    @Test func aStartFromTheWindowRefusedForTheLimitOffersWaitToStart() async throws {
        let (model, machine, run) = try await running()
        try await stop(model, machine, run)

        let failure = model.recoverable(
            title: "t",
            ServiceError.macOSMachineLimit(
                machine: model.spec.name, running: ["mac1", "mac2"], othersHoldSlots: false, canWait: true))
        #expect(failure.actions == [.start(machine: model.spec.name, withoutNetwork: false, queue: true)])
        let suspended = model.recoverable(title: "t", ServiceError.machineSuspended(model.spec.name))
        #expect(suspended.actions.map(\.kind) == [.start, .startFromDisk])
        let signIn = model.recoverable(title: "t", ServiceError.guestScreenLocked(machine: "a", user: "b"))
        #expect(signIn.actions.isEmpty, "the window signs nobody in")
    }

    // A refusal for the edition offers See Plans and Account Settings… in the window as in the library, the account
    // first on a Mac whose Pro lapsed, within the two actions a failure has.
    @Test func anEditionRefusalOffersThePlansAndTheAccountAsTheLibraryDoes() async throws {
        let (model, machine, run) = try await running()
        try await stop(model, machine, run)
        let lapsed = Entitlement.free(.account, lapse: .ended(on: Date(timeIntervalSince1970: 1_800_000_000)))
        func actions(_ error: ServiceError) -> (window: [RecoveryAction], library: [RecoveryAction]) {
            (
                model.recoverable(title: "t", error).actions,
                RecoverableFailure(title: "t", error: error, performing: LibraryEntry.libraryActions).actions
            )
        }

        let free = actions(.editionRequired(.watchdog, .free(.account)))
        #expect(free.window == [.openPage(.plans), .accountSettings] && free.library == free.window)
        let ended = actions(.editionRequired(.watchdog, lapsed))
        #expect(ended.window == [.accountSettings, .openPage(.plans)] && ended.library == ended.window)
    }
}
