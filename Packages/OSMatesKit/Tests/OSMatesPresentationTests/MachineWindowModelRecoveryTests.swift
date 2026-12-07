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

    // Shut Down and Compact from the window of a running Windows machine whose disk may stall it: Windows shuts down
    // as Shut Down has it, and osmatesd compacts once the machine is off (ADR-0053).
    @Test func shutsDownAndThenCompactsFromTheWindow() async throws {
        let jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        let (model, machine, run) = try await running(jobs: jobs)
        let refusal = ServiceError.fragmentedDiskWhileRunning(
            machine: "dev", extents: 812_345, step: .snapshot(name: nil, memory: false))
        #expect(model.recoverable(title: "t", refusal).actions.map(\.kind) == [.compactDisk, .goAheadWhileRunning])

        let compacting = Task { try await model.shutDownAndCompact() }
        await run.value
        #expect(machine.stopRequests == 1)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await jobs.jobs().isEmpty, "osmatesd still has it running")
        try await supervisor.report(.stopped, detail: nil, for: model.spec.id)
        try await compacting.value

        #expect(try await jobs.jobs().map(\.kind) == [.compactDisk])
    }

    // A window without osmatesd's jobs offers the step forced only.
    @Test func aWindowWithoutJobsOffersNoCompaction() async throws {
        let (model, machine, run) = try await running()
        let refusal = ServiceError.fragmentedDiskWhileRunning(
            machine: "dev", extents: 812_345, step: .snapshot(name: nil, memory: false))

        #expect(model.recoverable(title: "t", refusal).actions.map(\.kind) == [.goAheadWhileRunning])
        try await stop(model, machine, run)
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
