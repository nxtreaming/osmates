import Foundation
import OSMatesDomain

// A Windows machine's firmware.fd changes only while it is stopped, at the person's request alone, between a BitLocker
// suspension for one start and the resume that reseals the drive on the new firmware (ADR-0172).
extension VirtualMachineSupervisor {
    public typealias FirmwareProgress = @Sendable (HostText) async -> Void

    // Marked in the machine's settings turn, so that no start, change or other job comes between its checks and its end.
    public func updateFirmware(
        named name: String, withoutAgent: Bool, job: JobID, progress: @escaping FirmwareProgress = { _ in }
    ) async throws -> FirmwareUpdateResult {
        if let creation = try await library.creation(named: name) {
            throw ServiceError.creationExists(creation.name, interrupted: !isWorkedOn(creation.id))
        }
        let found = try await library.machine(named: name)
        let turn = Turn(machine: found.id, kind: .settings)
        await waitForTurn(turn)
        let machine: MachineConfiguration
        do {
            machine = try await library.machine(named: name)
            try Self.refuseTemplate(machine)
            if let problem = FirmwareUpdate.refusal(of: machine) {
                throw ServiceError.firmwareUpdate(machine: machine.name, problem)
            }
            try refuseWhileBusy(machine.id, name: machine.name)
            if isActive(machine.id) {
                throw ServiceError.firmwareUpdate(machine: machine.name, .running)
            }
            try await refuseHeldElsewhere(machine)
            // Its saved memory ran the firmware it has (ADR-0064).
            if let refusal = await suspendedRefusal(of: machine) {
                throw refusal
            }
        } catch {
            endTurn(turn)
            throw error
        }
        updatingFirmware[machine.id] = job
        endTurn(turn)
        append(.firmwareUpdateStarted(job: job), for: machine.id, name: machine.name)
        defer {
            updatingFirmware[machine.id] = nil
            append(.firmwareUpdateEnded, for: machine.id, name: machine.name)
        }
        return try await FirmwareUpdateRun(
            supervisor: self, machine: machine, job: job, withoutAgent: withoutAgent, progress: progress
        ).perform()
    }
}

// One update's steps, each failure saying what it left (ADR-0172).
private struct FirmwareUpdateRun: Sendable {
    // What the first boot left of BitLocker: suspended by the job, which resumes it, or as the job found it.
    private enum Suspension {
        case byTheJob
        case left(BitLockerStep)
    }

    let supervisor: VirtualMachineSupervisor
    let machine: MachineConfiguration
    let job: JobID
    let withoutAgent: Bool
    let progress: VirtualMachineSupervisor.FirmwareProgress

    private var name: String { machine.name }

    private func problem(_ problem: FirmwareUpdateProblem) -> ServiceError {
        .firmwareUpdate(machine: name, problem)
    }

    func perform() async throws -> FirmwareUpdateResult {
        let library = supervisor.library
        await progress("Getting the newest EDK2 for \(host: name)")
        let firmware = try await library.newestFirmware()
        let code = try await library.firmwareFile(firmware.code)
        let current = try await library.firmwareCode(of: machine)
        let to = FirmwareRecord(version: firmware.version, sha256: code.sha256)
        let from = FirmwareUpdate.from(machine.firmware, digest: current.sha256)
        guard code.sha256 != current.sha256 else {
            _ = try await library.recordFirmware(to, of: machine)
            return FirmwareUpdateResult(machine: name, from: to, to: to, updated: false)
        }
        guard code.size == FirmwareUpdate.codeSize else { throw problem(.codeSize(bytes: code.size)) }
        let layouts = try await library.variableStoreLayouts(of: machine, template: firmware.variables)
        if let difference = layouts.template.difference(from: layouts.machine) {
            throw problem(.storeLayout(difference))
        }
        let origin = SnapshotOrigin.beforeFirmwareUpdate(from: from?.version, to: firmware.version)
        await progress("Saving \(host: name) as snapshot \"\(host: origin.automaticName ?? "")\"")
        let snapshot: SnapshotRecord
        do {
            // Its record is the build firmware.fd is, which config.json may not name.
            snapshot = try await supervisor.takeSnapshot(
                of: machine, origin: origin, includingMemory: false, excepting: job, firmware: .some(from))
        } catch {
            throw problem(.notSaved(Self.words(error)))
        }
        let reference = SnapshotReference(snapshot)
        guard !withoutAgent else {
            await progress("Replacing the firmware of \(host: name)")
            try await library.replaceFirmware(of: machine, with: firmware)
            let unrecorded = await recordBuild(to)
            await announce(from: from, to: to, bitLocker: .notAsked)
            if let unrecorded {
                throw problem(
                    .notFinished(snapshot: reference, updated: true, suspended: false, reason: Self.words(unrecorded)))
            }
            return FirmwareUpdateResult(
                machine: name, from: from, to: to, updated: true, snapshot: reference, bitLocker: .notAsked)
        }
        let suspension = try await suspend()
        // From the stop on, the job finishes the boot that reseals BitLocker, whatever a cancel says.
        let finishing = Task {
            try await finish(
                firmware, record: to, from: from, snapshot: reference, suspension: suspension)
        }
        let step = try await finishing.value
        return FirmwareUpdateResult(
            machine: name, from: from, to: to, updated: true, snapshot: reference, bitLocker: step)
    }

    // The first boot, on the old firmware: Windows suspends BitLocker for one start, then shuts down. When this throws
    // nothing changed but the snapshot, the machine is stopped, and a suspension it made is resumed when it can be.
    private func suspend() async throws -> Suspension {
        await progress("Starting \(host: name) without a window to ask Windows to suspend BitLocker")
        do {
            let control = try await boot()
            switch try await control.waitForWindowsBoot(timeout: FirmwareUpdate.bootWait) {
            case .agentAnswered:
                break
            case .bitLockerScreen:
                await turnOff()
                throw problem(.preBootScreen)
            case .stopCode(let code):
                throw problem(.stopCode(code))
            case .noAgent(let updateWorkShown):
                let waited = updateWorkShown ? FirmwareUpdate.longestBootWait : FirmwareUpdate.bootWait
                throw problem(.agentSilent(minutes: Int(waited.components.seconds / 60)))
            }
            let suspension: Suspension
            do {
                switch try await control.bitLocker(.suspend(reboots: FirmwareUpdate.suspendedRestarts)) {
                case .suspended: suspension = .byTheJob
                case .alreadySuspended(let reboots): suspension = .left(.alreadySuspended(reboots: reboots))
                case .notNeeded(let reason): suspension = .left(.notNeeded(reason))
                case .status: throw ServiceError.guestRequestFailed("the agent answered the suspension with a status")
                }
            } catch {
                throw problem(.notSuspended(Self.reason(error)))
            }
            if Task.isCancelled {
                if case .byTheJob = suspension {
                    _ = try? await control.bitLocker(.resume)
                }
                throw CancellationError()
            }
            if case .byTheJob = suspension {
                try await confirmSuspended(control)
            }
            await progress("Shutting down \(host: name) with BitLocker suspended for one start")
            try await stop()
            return suspension
        } catch {
            await shutDown()
            throw error
        }
    }

    // A restart in the guest since the suspension used its start on the old firmware, so Windows suspends it again.
    // Without a status, or a second suspension, the job resumes what it suspended and changes nothing.
    private func confirmSuspended(_ control: any MachineControl) async throws {
        do {
            guard case .status(let now) = try await control.bitLocker(.status) else {
                throw ServiceError.guestRequestFailed("the agent answered the status with something else")
            }
            guard now.suspendCount == nil else { return }
            guard case .suspended = try await control.bitLocker(.suspend(reboots: FirmwareUpdate.suspendedRestarts))
            else {
                throw ServiceError.guestRequestFailed("Windows did not suspend BitLocker again after a restart")
            }
        } catch {
            _ = try? await control.bitLocker(.resume)
            throw problem(.notSuspended(Self.reason(error)))
        }
    }

    // The swap and the second boot, which resumes BitLocker; a swap that failed boots the old firmware to reseal it.
    // Whatever fails, the machine ends stopped, and a changed firmware.fd is announced.
    private func finish(
        _ firmware: UEFIFirmware, record: FirmwareRecord, from: FirmwareRecord?, snapshot: SnapshotReference,
        suspension: Suspension
    ) async throws -> BitLockerStep {
        let step: BitLockerStep
        let resumes: Bool
        switch suspension {
        case .byTheJob:
            step = .suspendedAndResumed
            resumes = true
        case .left(let left):
            step = left
            resumes = false
        }
        await progress("Replacing the firmware of \(host: name)")
        var swapFailure: (any Error)?
        do {
            try await supervisor.library.replaceFirmware(of: machine, with: firmware)
        } catch {
            swapFailure = error
        }
        let swapped = swapFailure == nil
        let unrecorded = swapped ? await recordBuild(record) : nil
        var resumed = !resumes
        do {
            let which: String = swapped ? "new" : "old"
            await progress("Starting \(host: name) without a window on its \(host: which) firmware")
            let control = try await boot()
            switch try await control.waitForWindowsBoot(timeout: FirmwareUpdate.bootWait) {
            case .agentAnswered:
                break
            case .bitLockerScreen:
                await turnOff()
                throw problem(.didNotBoot(snapshot: snapshot, bitLockerScreen: true))
            case .stopCode, .noAgent:
                throw problem(.didNotBoot(snapshot: snapshot, bitLockerScreen: false))
            }
            if resumes {
                await progress("Asking Windows on \(host: name) to resume BitLocker")
                do {
                    guard case .status(let after) = try await control.bitLocker(.resume), after.isProtectedByTPM else {
                        throw ServiceError.guestRequestFailed(
                            "Windows still reports BitLocker suspended after the resume")
                    }
                } catch {
                    throw problem(.notResumed(Self.reason(error)))
                }
                resumed = true
            }
            await progress("Shutting down \(host: name)")
            try await stop()
        } catch {
            await shutDown()
            if swapped { await announce(from: from, to: record, bitLocker: resumed ? step : .notResumed) }
            // Windows' own outcome on the new firmware stands; the rest says what OSMates left.
            if swapped, Self.isWindowsOutcome(error) { throw error }
            let reason = Self.words(swapFailure ?? error)
            throw problem(.notFinished(snapshot: snapshot, updated: swapped, suspended: !resumed, reason: reason))
        }
        if swapped { await announce(from: from, to: record, bitLocker: step) }
        if let failure = swapFailure ?? unrecorded {
            throw problem(
                .notFinished(snapshot: snapshot, updated: swapped, suspended: false, reason: Self.words(failure)))
        }
        return step
    }

    // The build's record in config.json, else why it could not be written.
    private func recordBuild(_ record: FirmwareRecord) async -> (any Error)? {
        do {
            _ = try await supervisor.library.recordFirmware(record, of: machine)
            return nil
        } catch {
            return error
        }
    }

    private func announce(from: FirmwareRecord?, to: FirmwareRecord, bitLocker: BitLockerStep) async {
        await supervisor.announce(
            .firmwareUpdated(from: from?.version, to: to.version, bitLocker: bitLocker), for: machine)
    }

    private func boot() async throws -> any MachineControl {
        _ = try await supervisor.startForFirmwareUpdate(machine, job: job)
        return try await supervisor.startedMachine(machine.id)
    }

    // `vm stop`'s stop, forced once it outlasts its bound unless Windows works on its shutdown (ADR-0060). A cancel of
    // the job does not cut it short.
    private func stop() async throws {
        let (supervisor, id) = (supervisor, machine.id)
        guard try await Task(operation: { try await supervisor.watchdogStop(id, while: nil) }).value else {
            throw ServiceError.controlFailed("\(name) did not turn off.")
        }
    }

    // A machine the job leaves ends stopped, whatever stopped the job.
    private func shutDown() async {
        let (supervisor, id) = (supervisor, machine.id)
        await Task { _ = try? await supervisor.watchdogStop(id, while: nil) }.value
    }

    // BitLocker's screen waits for a key no one types: the machine is turned off there.
    private func turnOff() async {
        let (supervisor, id) = (supervisor, machine.id)
        await Task {
            try? await supervisor.forceStop(id)
            _ = try? await supervisor.waitUntilFinal(id, timeout: .seconds(30))
        }.value
    }

    private static func isWindowsOutcome(_ error: any Error) -> Bool {
        guard case ServiceError.firmwareUpdate(_, let problem) = error else { return false }
        switch problem {
        case .didNotBoot, .notResumed: return true
        default: return false
        }
    }

    private static func words(_ error: any Error) -> String {
        ServiceError.text(of: error).description
    }

    private static func reason(_ error: any Error) -> String {
        if case ServiceError.guestRequestFailed(let reason) = error { return reason }
        return ServiceError.text(of: error).description
    }
}
