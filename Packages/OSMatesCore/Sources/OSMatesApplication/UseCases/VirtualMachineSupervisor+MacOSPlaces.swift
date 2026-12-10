import Foundation
import OSMatesDomain

// macOS places (ADR-0104).
extension VirtualMachineSupervisor {
    static let queueCheck = Duration.seconds(1)

    // Library machines in workers of another build that hold one of the framework's macOS places.
    func foreignPlaces(besides excluded: VirtualMachineID?) async -> [VirtualMachineID: String] {
        let others = foreign.values.filter {
            !$0.worker.state.isFinal && $0.worker.machine != excluded && !$0.worker.engine
        }
        guard !others.isEmpty else { return [:] }
        let machines = (try? await library.machines()) ?? []
        var holders: [VirtualMachineID: String] = [:]
        for held in others where machines.first(where: { $0.id == held.worker.machine })?.operatingSystem == .macOS {
            holders[held.worker.machine] = held.worker.name
        }
        return holders
    }

    // osmatesd's own macOS places: its runs and ending workers, the places kept through a revert or a restart, and
    // those a start or an installation took.
    private func ownPlaces(besides excluded: VirtualMachineID?) -> [VirtualMachineID: String] {
        var places: [VirtualMachineID: String] = [:]
        for (id, record) in records where id != excluded && record.spec.system == .macOS {
            let endingRuns = record.endingWorker.map(launcher.isRunning) ?? false
            if MachinePlaces.holdsOne(state: record.status.state, endingWorkerRuns: endingRuns)
                || keptPlaces.contains(id)
            {
                places[id] = record.status.name
            }
        }
        for (id, name) in reservedPlaces where id != excluded {
            places[id] = name
        }
        return places
    }

    private func holders(besides excluded: VirtualMachineID?, foreign: [VirtualMachineID: String]) -> [String] {
        foreign.merging(ownPlaces(besides: excluded)) { _, own in own }.values
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // Those already in line take the places that free first (ADR-0104 point 9).
    private func taken(besides excluded: VirtualMachineID, foreign: [VirtualMachineID: String]) -> [String] {
        let holders = holders(besides: excluded, foreign: foreign)
        let ahead = startLine.waiting(besides: excluded).map(\.name)
        return holders + ahead.prefix(max(0, MacOSSlots.count - holders.count))
    }

    private func ownHolderNames(besides excluded: VirtualMachineID?) -> [String] {
        ownPlaces(besides: excluded).values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // Takes one of the framework's macOS places for a macOS start, or says why it can't (ADR-0104). Any other system
    // takes no place. What it counts is read in one turn with the reservation, after its last wait.
    func takePlace(for id: VirtualMachineID, name: String, isMacOS: Bool, canWait: Bool) async -> ServiceError? {
        guard isMacOS else { return nil }
        let foreignMacOS = await foreignPlaces(besides: id)
        if let running = identifierHolder(of: id, foreign: foreignMacOS) {
            return .machineIdentifierInUse(machine: name, running: running)
        }
        let taken = taken(besides: id, foreign: foreignMacOS)
        if taken.count >= MacOSSlots.count {
            return .macOSMachineLimit(machine: name, running: taken, othersHoldSlots: false, canWait: canWait)
        }
        reservedPlaces[id] = name
        return nil
    }

    // A place that frees; a machine with the same identifier is the person's to stop.
    static func waitsInLine(_ refusal: ServiceError) -> Bool {
        if case .machineIdentifierInUse = refusal { false } else { true }
    }

    // The machine holding a macOS place whose bundle has the same machine identifier: a second copy running at once
    // gets a new identity from macOS (ADR-0132 point 7, ADR-0176). Both files are read in the turn that takes the
    // place, so two starts can't both pass.
    func identifierHolder(of id: VirtualMachineID, foreign: [VirtualMachineID: String]) -> String? {
        guard let identifier = library.machineIdentifier(of: id) else { return nil }
        return foreign.merging(ownPlaces(besides: id)) { _, own in own }
            .filter { library.machineIdentifier(of: $0.key) == identifier }.values
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }.first
    }

    // A machine in line reads as starting, with its wait; one the line handed on reads as starting until its launch.
    func waitingStatus(of machine: MachineConfiguration) -> VirtualMachineStatus? {
        if let wait = lineWait(of: machine.id) {
            return VirtualMachineStatus(
                id: machine.id, name: machine.name, state: .starting, detail: wait.description,
                display: machine.display, startWait: wait)
        }
        if handedOn[machine.id] != nil, records[machine.id].map({ $0.status.state.isFinal }) ?? true {
            return VirtualMachineStatus(id: machine.id, name: machine.name, state: .starting, display: machine.display)
        }
        return nil
    }

    // Whether a start's worker was launched, which its time to start counts from: not a wait in line, nor the start
    // the line hands on before its launch (ADR-0104 point 9).
    func hasLaunched(_ id: VirtualMachineID) -> Bool {
        records[id].map { !$0.status.state.isFinal } ?? false
    }

    private func lineWait(of id: VirtualMachineID, besides excluded: VirtualMachineID? = nil) -> StartWait? {
        startLine.wait(for: id, running: ownHolderNames(besides: excluded))
    }

    func enqueueStart(_ machine: MachineConfiguration, options: StartOptions) -> VirtualMachineStatus {
        startLine.enqueue(StartLine.Entry(id: machine.id, name: machine.name, kind: .start(options)))
        watchQueue()
        let status =
            waitingStatus(of: machine)
            ?? VirtualMachineStatus(id: machine.id, name: machine.name, state: .starting, display: machine.display)
        append(.state(.starting, detail: status.detail), for: machine.id, name: machine.name)
        return status
    }

    // A macOS creation's installation or set-up boot past the framework's two waits its turn, and holds the place it is
    // handed until its worker's record does. One the framework refused goes back to the front, and lets go of its place
    // once there.
    func takePlace(
        for spec: VirtualMachineSpec, again: Bool = false, progress: (CreationStep) -> Void
    ) async throws {
        let id = spec.id
        if again {
            // An update's drain that began while its worker ended has emptied the line.
            try await gate.allowLaunch()
        } else if await takePlace(for: id, name: spec.name, isMacOS: spec.system == .macOS, canWait: true) == nil {
            return
        }
        progress(.waitingForMacOS)
        let entry = StartLine.Entry(id: id, name: spec.name, kind: .installation)
        if again {
            startLine.putBackFirst(entry)
        } else {
            startLine.enqueue(entry)
        }
        watchQueue()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wait: CheckedContinuation<Void, any Error>) in
                installationWaits[id] = wait
                if again {
                    releasePlace(of: id)
                }
            }
        } onCancel: {
            Task { await self.endStartWait(of: id, because: .cancelled) }
        }
    }

    func releasePlace(of id: VirtualMachineID) {
        let reserved = reservedPlaces.removeValue(forKey: id) != nil
        let kept = keptPlaces.remove(id) != nil
        if reserved || kept {
            handOnPlace()
        }
    }

    func handOnPlace() {
        guard !startLine.isEmpty else { return }
        guard !handingOn else {
            handOnAgain = true
            return
        }
        handingOn = true
        Task { await handOn() }
    }

    // First in, first out: a start runs its whole start again, so a refusal of its own fails it and the next is tried.
    private func handOn() async {
        defer { handingOn = false }
        repeat {
            handOnAgain = false
            while let next = await nextInLine() {
                guard startLine.entry(next.id) == next else { continue }
                startLine.remove(next.id)
                reservedPlaces[next.id] = next.name
                switch next.kind {
                case .installation:
                    guard let wait = installationWaits.removeValue(forKey: next.id) else {
                        reservedPlaces[next.id] = nil
                        continue
                    }
                    handedOn[next.id] = next
                    wait.resume()
                case .start(let options):
                    handedOn[next.id] = next
                    do {
                        _ = try await startMachine(named: next.id.description, options: options, handedOn: true)
                    } catch {
                        handedOn[next.id] = nil
                        await noteWaitEnded(next, state: .failed, failure: Explanation(error))
                    }
                    reservedPlaces[next.id] = nil
                }
            }
        } while handOnAgain
    }

    // The head while a macOS place is free. Nothing is handed on once an update began, nor while one the framework
    // refused waits for one of osmatesd's machines to let go.
    private func nextInLine() async -> StartLine.Entry? {
        guard !startLine.isEmpty, !gate.isDraining, await !gate.isOutdated() else { return nil }
        let foreignMacOS = await foreignPlaces(besides: nil)
        var room = MacOSSlots.count - holders(besides: nil, foreign: foreignMacOS).count
        if let blockers = refusedWhile {
            if Set(ownPlaces(besides: nil).keys).isSuperset(of: blockers) {
                room = 0
            } else {
                refusedWhile = nil
            }
        }
        return startLine.next(room: room)
    }

    // A worker that ended without a report, or an ending worker that exited, frees a place nothing else notices.
    private func watchQueue() {
        guard queueWatch == nil else { return }
        let clock = timing.clock
        queueWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await clock.sleep(for: Self.queueCheck)
                guard let self, await self.checkQueue() else { return }
            }
        }
    }

    private func checkQueue() -> Bool {
        guard !startLine.isEmpty else {
            queueWatch = nil
            return false
        }
        reapExitedWorkers()
        handOnPlace()
        return true
    }

    enum WaitEnd {
        // A stop, a delete, Cancel Start or a cancel of its job.
        case cancelled
        case update(ServiceError)
    }

    @discardableResult
    func endStartWait(of id: VirtualMachineID, because end: WaitEnd) async -> Bool {
        guard let entry = startLine.remove(id) else { return false }
        await endWait(entry, because: end)
        return true
    }

    private func endWait(_ entry: StartLine.Entry, because end: WaitEnd) async {
        switch (entry.kind, end) {
        case (.installation, .cancelled):
            installationWaits.removeValue(forKey: entry.id)?.resume(throwing: CancellationError())
        case (.installation, .update(let refusal)):
            installationWaits.removeValue(forKey: entry.id)?.resume(throwing: refusal)
        case (.start, .cancelled):
            await noteWaitEnded(entry, state: .stopped, failure: nil)
        case (.start, .update(let refusal)):
            await noteWaitEnded(entry, state: .stopped, failure: refusal.explanation)
        }
    }

    private func noteWaitEnded(_ entry: StartLine.Entry, state: VirtualMachineState, failure: Explanation?) async {
        let detail = failure?.description ?? "Its start, which waited for a machine to stop, was cancelled."
        if records[entry.id] != nil {
            return update(entry.id) { status in
                status.state = state
                status.detail = detail
                status.failure = failure
            }
        }
        guard let machine = try? await library.machines().first(where: { $0.id == entry.id }) else {
            return append(.state(state, detail: detail), for: entry.id, name: entry.name)
        }
        let status = VirtualMachineStatus(
            id: machine.id, name: machine.name, state: state, detail: detail, display: machine.display,
            failure: failure)
        records[machine.id] = Record(spec: library.spec(for: machine), status: status, stoppedAt: now)
        append(.state(state, detail: detail), for: machine.id, name: machine.name)
    }

    // A start the line handed on that the framework refused waits at the front again while one of osmatesd's machines
    // holds a place: it starts once one of those lets go, not at once (ADR-0104 point 10). A creation's installation or
    // set-up boot keeps its place until its worker has ended, and then goes back to the front. The state turns stopped
    // without update(), which would tell a stop and hand the line on.
    func waitsAgain(_ id: VirtualMachineID, after record: Record) -> Bool {
        guard let entry = handedOn.removeValue(forKey: id) else { return false }
        let own = ownPlaces(besides: id)
        guard !own.isEmpty else { return false }
        refusedWhile = Set(own.keys)
        records[id]?.status.state = .stopped
        records[id]?.status.detail = nil
        records[id]?.stoppedAt = now
        // The refused run lets go of its network as a stop does; the start at its turn leases it again (ADR-0148).
        if let lease = records[id]?.sharedNetwork {
            records[id]?.sharedNetwork = nil
            let networks = networks
            Task { await networks.release(lease) }
        }
        if entry.kind == .installation {
            records[id]?.waitsForPlace = true
            return true
        }
        startLine.putBackFirst(entry)
        watchQueue()
        let wait = lineWait(of: id, besides: id)
        append(.state(.starting, detail: wait?.description), for: id, name: record.status.name)
        return true
    }

    // What a worker's start failure says, with what only osmatesd knows: the machine's name, its own macOS machines,
    // the creation's file, a change of macOS and the Mac's macOS at the machine's installation.
    func words(_ cause: StartFailure, of record: Record) async -> ServiceError {
        let (id, name) = (record.spec.id, record.status.name)
        switch cause {
        case .network(var problem):
            problem.systemChange = systemChange()
            return .networkUnavailable(machine: await libraryName(of: id), problem)
        case .machineLimit:
            let own = ownHolderNames(besides: id)
            let isLibrary = await libraryName(of: id) != nil
            return .macOSMachineLimit(
                machine: name, running: own, othersHoldSlots: own.count < MacOSSlots.count,
                canWait: isLibrary && own.count >= MacOSSlots.count)
        case .noRoom(let volume, _):
            let creation = record.installation != nil ? name : nil
            return .volumeFilled(
                volume: volume, purpose: creation == nil ? .start : .creation, creation: creation, file: nil)
        case .restoreImage(let problem):
            let creation = try? await library.creations().first { $0.id == id }
            return .restoreImageRefused(
                creation: name, file: creation?.installationFile?.name ?? "the restore image", problem)
        case .hardwareModelUnsupported:
            let machine = try? await library.machines().first { $0.id == id }
            return .hardwareModelUnsupported(
                machine: name, installedOn: machine?.source?.installedOn, runningOn: library.hostBuild)
        case .nothingToStartFrom(let disc, let reason):
            return .nothingToStartFrom(machine: name, disc: disc, reason: reason)
        }
    }

    // The build the memory was saved on, against this Mac's: memory saved before some macOS updates does not load.
    func notRestored(_ record: Record, because reason: String) async -> ServiceError {
        var held: HeldSuspension?
        if let machine = try? await library.machines().first(where: { $0.id == record.spec.id }) {
            held = await library.suspension(of: machine)
        } else if let folder = record.spec.suspension {
            held = suspensions?.held(at: SuspensionFiles(url: folder))
        }
        return .suspensionNotRestored(
            machine: record.status.name, engine: record.spec.boot.engine, savedOn: held?.suspension?.hostBuild,
            runningOn: library.hostBuild, reason: reason)
    }

    func systemChange() -> HostSystemChange? {
        guard let systems else { return nil }
        return HostSystemChange.between(systems.lastNetworked(), systems.current())
    }

    // Nil for a machine from a spec file and a creation, which no start without a network or line takes.
    func libraryName(of id: VirtualMachineID) async -> String? {
        (try? await library.machines().first { $0.id == id })?.name
    }

    // Cancel Start, and a cancel of the start's job.
    public func cancelStartWait(of id: VirtualMachineID) async {
        await endStartWait(of: id, because: .cancelled)
    }

    // When an update's drain begins, the line hands nothing on and every entry ends with what holds the update
    // (ADR-0093 point 7).
    public func endStartLineForUpdate() async {
        let refusal: ServiceError
        do {
            try await gate.allowLaunch()
            return
        } catch let error as ServiceError {
            refusal = error
        } catch {
            return
        }
        for entry in startLine.drain() {
            await endWait(entry, because: .update(refusal))
        }
    }
}
