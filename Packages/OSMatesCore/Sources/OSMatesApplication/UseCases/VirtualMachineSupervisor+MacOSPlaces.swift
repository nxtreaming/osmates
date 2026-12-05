import Foundation
import OSMatesDomain

// macOS places (ADR-0104).
extension VirtualMachineSupervisor {
    static let queueCheck = Duration.seconds(1)

    // A place a start or an installation took, until its worker's record holds it.
    struct Place: Sendable, Equatable {
        var name: String
        var isMacOS: Bool
    }

    // Library machines in workers of another build: every one holds the edition's place, and a macOS machine on
    // Virtualization.framework one of the framework's.
    func foreignPlaces(_ limit: StartLimit, besides excluded: VirtualMachineID?) async
        -> [VirtualMachineID: String]
    {
        let others = foreign.values.filter {
            !$0.worker.state.isFinal && $0.worker.machine != excluded && (limit == .edition || !$0.worker.engine)
        }
        guard !others.isEmpty else { return [:] }
        let machines = limit == .macOS ? (try? await library.machines()) ?? [] : []
        var holders: [VirtualMachineID: String] = [:]
        for held in others {
            guard
                limit == .edition || machines.first(where: { $0.id == held.worker.machine })?.operatingSystem == .macOS
            else { continue }
            holders[held.worker.machine] = held.worker.name
        }
        return holders
    }

    // osmatesd's own: its runs and ending workers, the places kept through a revert or a restart, and those a start or
    // an installation took.
    private func ownPlaces(_ limit: StartLimit, besides excluded: VirtualMachineID?) -> [VirtualMachineID: String] {
        var places: [VirtualMachineID: String] = [:]
        for (id, record) in records where id != excluded && (limit == .edition || record.spec.system == .macOS) {
            let endingRuns = record.endingWorker.map(launcher.isRunning) ?? false
            if MachinePlaces.holdsOne(state: record.status.state, endingWorkerRuns: endingRuns)
                || keptPlaces.contains(id)
            {
                places[id] = record.status.name
            }
        }
        for (id, place) in reservedPlaces where id != excluded && (limit == .edition || place.isMacOS) {
            places[id] = place.name
        }
        return places
    }

    private func holders(_ limit: StartLimit, besides excluded: VirtualMachineID?, foreign: [VirtualMachineID: String])
        -> [String]
    {
        foreign.merging(ownPlaces(limit, besides: excluded)) { _, own in own }.values
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // Those already in line take the places that free first (ADR-0104 point 9).
    private func taken(
        _ limit: StartLimit, of bound: Int, besides excluded: VirtualMachineID, foreign: [VirtualMachineID: String]
    ) -> [String] {
        let holders = holders(limit, besides: excluded, foreign: foreign)
        let ahead = startLine.waiting(for: limit, besides: excluded).map(\.name)
        return holders + ahead.prefix(max(0, bound - holders.count))
    }

    private func ownHolderNames(_ limit: StartLimit, besides excluded: VirtualMachineID?) -> [String] {
        ownPlaces(limit, besides: excluded).values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // Takes a place for a start, or says which limit refuses it: the framework's first, since Pro would not lift it
    // (ADR-0104, ADR-0164). `pastEdition`: an update's bring-back, which takes back what the update took away. What it
    // counts is read in one turn with the reservation, after its last wait.
    func takePlace(
        for id: VirtualMachineID, name: String, isMacOS: Bool, canWait: Bool, pastEdition: Bool = false
    ) async -> ServiceError? {
        let entitlement = await editions.entitlement()
        let foreignMacOS = isMacOS ? await foreignPlaces(.macOS, besides: id) : [:]
        let foreignAll = await foreignPlaces(.edition, besides: id)
        if isMacOS {
            if let running = identifierHolder(of: id, foreign: foreignMacOS) {
                return .machineIdentifierInUse(machine: name, running: running)
            }
            let taken = taken(.macOS, of: MacOSSlots.count, besides: id, foreign: foreignMacOS)
            if taken.count >= MacOSSlots.count {
                return .macOSMachineLimit(machine: name, running: taken, othersHoldSlots: false, canWait: canWait)
            }
        }
        if !pastEdition, let limit = entitlement.machineLimit {
            let taken = taken(.edition, of: limit, besides: id, foreign: foreignAll)
            if taken.count >= limit {
                return .editionMachineLimit(machine: name, running: taken, entitlement, canWait: canWait)
            }
        }
        reservedPlaces[id] = Place(name: name, isMacOS: isMacOS)
        return nil
    }

    private static func limit(of refusal: ServiceError) -> StartLimit {
        if case .macOSMachineLimit = refusal { .macOS } else { .edition }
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
        return foreign.merging(ownPlaces(.macOS, besides: id)) { _, own in own }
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

    private func lineWait(of id: VirtualMachineID, besides excluded: VirtualMachineID? = nil) -> StartWait? {
        guard let entry = startLine.entry(id) else { return nil }
        return startLine.wait(for: id, in: entry.waitsFor, running: ownHolderNames(entry.waitsFor, besides: excluded))
    }

    func enqueueStart(_ machine: MachineConfiguration, options: StartOptions, waitingFor refusal: ServiceError)
        -> VirtualMachineStatus
    {
        startLine.enqueue(
            StartLine.Entry(
                id: machine.id, name: machine.name, kind: .start(options), isMacOS: machine.operatingSystem == .macOS,
                waitsFor: Self.limit(of: refusal)))
        watchQueue()
        let status =
            waitingStatus(of: machine)
            ?? VirtualMachineStatus(id: machine.id, name: machine.name, state: .starting, display: machine.display)
        append(.state(.starting, detail: status.detail), for: machine.id, name: machine.name)
        return status
    }

    // A creation's installation or set-up boot past a limit waits its turn, and holds the place it is handed until its
    // worker's record does. One the framework refused goes back to the front, and lets go of its place once there.
    func takePlace(
        for spec: VirtualMachineSpec, again: Bool = false, progress: (CreationStep) -> Void
    ) async throws {
        let id = spec.id
        let isMacOS = spec.system == .macOS
        let waitsFor: StartLimit
        if again {
            // An update's drain that began while its worker ended has emptied the line.
            try await gate.allowLaunch()
            waitsFor = .macOS
        } else {
            guard let refusal = await takePlace(for: id, name: spec.name, isMacOS: isMacOS, canWait: true) else {
                return
            }
            waitsFor = Self.limit(of: refusal)
        }
        progress(waitsFor == .macOS ? .waitingForMacOS : .waitingForMachine)
        let entry = StartLine.Entry(id: id, name: spec.name, kind: .installation, isMacOS: isMacOS, waitsFor: waitsFor)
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

    // Looks at what waits in line now, not at the line's next check (ADR-0164 point 11).
    public func editionChanged() {
        handOnPlace()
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

    // First in, first out within each limit: a start runs its whole start again, so a refusal of its own fails it and
    // the next is tried.
    private func handOn() async {
        defer { handingOn = false }
        repeat {
            handOnAgain = false
            while let next = await nextInLine() {
                guard startLine.entry(next.id) == next else { continue }
                startLine.remove(next.id)
                reservedPlaces[next.id] = Place(name: next.name, isMacOS: next.isMacOS)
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

    // The first entry every limit it needs has room for. Nothing is handed on once an update began, and no macOS start
    // while one the framework refused waits for one of osmatesd's machines to let go. The edition is read again, so a
    // change of it runs the line again.
    private func nextInLine() async -> StartLine.Entry? {
        guard !startLine.isEmpty, !gate.isDraining, await !gate.isOutdated() else { return nil }
        let entitlement = await editions.entitlement()
        let foreignMacOS = await foreignPlaces(.macOS, besides: nil)
        let foreignAll = await foreignPlaces(.edition, besides: nil)
        var room: [StartLimit: Int] = [
            .macOS: MacOSSlots.count - holders(.macOS, besides: nil, foreign: foreignMacOS).count
        ]
        if let blockers = refusedWhile {
            if Set(ownPlaces(.macOS, besides: nil).keys).isSuperset(of: blockers) {
                room[.macOS] = 0
            } else {
                refusedWhile = nil
            }
        }
        if let limit = entitlement.machineLimit {
            room[.edition] = limit - holders(.edition, besides: nil, foreign: foreignAll).count
        }
        startLine.noteWaits(room: room)
        return startLine.next(room: room)
    }

    // A worker that ended without a report, or an ending worker that exited, frees a place nothing else notices; a
    // change of the edition too.
    private func watchQueue() {
        guard queueWatch == nil else { return }
        let clock = timing.queueWatchClock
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
        records[machine.id] = Record(spec: library.spec(for: machine), status: status, stoppedAt: .now)
        append(.state(state, detail: detail), for: machine.id, name: machine.name)
    }

    // A start the line handed on that the framework refused waits at the front again while one of osmatesd's machines
    // holds a place: it starts once one of those lets go, not at once (ADR-0104 point 10). A creation's installation or
    // set-up boot keeps its place until its worker has ended, and then goes back to the front. The state turns stopped
    // without update(), which would tell a stop and hand the line on.
    func waitsAgain(_ id: VirtualMachineID, after record: Record) -> Bool {
        guard var entry = handedOn.removeValue(forKey: id) else { return false }
        let own = ownPlaces(.macOS, besides: id)
        guard !own.isEmpty else { return false }
        refusedWhile = Set(own.keys)
        records[id]?.status.state = .stopped
        records[id]?.status.detail = nil
        records[id]?.stoppedAt = .now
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
        entry.waitsFor = .macOS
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
            let own = ownHolderNames(.macOS, besides: id)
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
