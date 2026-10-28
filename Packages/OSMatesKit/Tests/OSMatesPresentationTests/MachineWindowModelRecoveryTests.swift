import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0104: the machine's window offers starts and a start from the disk.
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
        #expect(signIn.actions.isEmpty, "the window performs starts only")
    }
}
