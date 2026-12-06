import Foundation
import OSMatesDomain

// What osmatesd tells the person, decided from every event the supervisor records and from the library volume's free
// space, and kept in memory until the app takes it; only the app posts (ADR-0110).
public actor Notices: MachineEventSink, NoticeService {
    public struct Timing: Sendable {
        public var longCreation: Duration
        public var hangWait: Duration
        public var repeatAfter: Duration
        public var withdrawnKept: Duration
        public var appFollows: Duration
        public var openAgain: Duration
        public var roomCheck: Duration
        // How long the Mac stays critically short of memory before the person hears of it (ADR-0170).
        public var pressureWait: Duration
        // The clock of the half hour between alerts, and the one hang and over waits sleep on; tests replace both.
        var alertClock: @Sendable () -> ContinuousClock.Instant = { .now }
        var waitClock: any Clock<Duration> = SuspendingClock()

        public init(
            longCreation: Duration = Notice.longCreation, hangWait: Duration = Notice.hangWait,
            repeatAfter: Duration = Notice.repeatAfter, withdrawnKept: Duration = Notice.withdrawnKept,
            appFollows: Duration = Notice.appFollows, openAgain: Duration = Notice.openAgain,
            roomCheck: Duration = HostRoom.roomCheck, pressureWait: Duration = Notice.pressureWait
        ) {
            self.longCreation = longCreation
            self.hangWait = hangWait
            self.repeatAfter = repeatAfter
            self.withdrawnKept = withdrawnKept
            self.appFollows = appFollows
            self.openAgain = openAgain
            self.roomCheck = roomCheck
            self.pressureWait = pressureWait
        }
    }

    private struct Creation {
        var startedAt: Date
        var creator: String?
        var kind: CreationKind
        var file: InstallationFileKind?
        var startsMachine: Bool
        // It ran in this osmatesd: one found interrupted at osmatesd's start is not told again at each start.
        var ran: Bool

        init(_ creation: NoticeCreation, startedAt: Date, ran: Bool) {
            self.startedAt = startedAt
            creator = creation.creator
            kind = creation.kind
            file = creation.file
            startsMachine = creation.startsMachine
            self.ran = ran
        }
    }

    private let source: any NoticeSource
    private let presenter: any NoticePresenter
    private let timing: Timing
    private let startedAt: Date
    private let now: @Sendable () -> Date
    private let onChange: @Sendable (Notice) -> Void
    private let events: AsyncStream<VirtualMachineEvent>
    private let incoming: AsyncStream<VirtualMachineEvent>.Continuation

    private var notices: [NoticeID: Notice] = [:]
    private var withdrawnAt: [NoticeID: ContinuousClock.Instant] = [:]
    private var lastSequence: UInt64 = 0
    private var lastAlerts: [String: ContinuousClock.Instant] = [:]
    private var creations: [VirtualMachineID: Creation] = [:]
    // The person's machines osmatesd starts now that their creations ended, until the start launches or is refused.
    private var startingWhenReady: Set<VirtualMachineID> = []
    private var hangs: [VirtualMachineID: (token: UUID, wait: Task<Void, Never>)] = [:]
    // Reported unresponsive in the running state, and machines whose watchdog could not act in the agent's silence.
    private var unresponsive: Set<VirtualMachineID> = []
    private var refusedWatchdogs: Set<VirtualMachineID> = []
    private var memoryOvers: [VirtualMachineID: (token: UUID, wait: Task<Void, Never>?)] = [:]
    // The macOS saves told, once for each machine and offered version for osmatesd's life (ADR-0133).
    private var toldMacOSSaves: Set<NoticeID> = []
    private var machines: [VirtualMachineID: NoticeMachine] = [:]
    private var states: [VirtualMachineID: VirtualMachineState] = [:]
    private var pausedForRoom: [VirtualMachineID: PauseReason] = [:]
    private var roomCheck: Task<Void, Never>?
    private var isLow = false
    private var lastPoll: ContinuousClock.Instant?
    private var lastDelivering: Bool?
    private var lastOpen: ContinuousClock.Instant?
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var memoryPressure = MemoryPressureLevel.normal
    private var pressureWait: Task<Void, Never>?

    // `startedAt` is osmatesd's, which tells the app that notices began again; `onChange` logs each change.
    public init(
        source: any NoticeSource, presenter: any NoticePresenter, timing: Timing = Timing(),
        startedAt: Date = .now, now: @escaping @Sendable () -> Date = { .now }, toldUpdate: ReleaseOffer? = nil,
        onChange: @escaping @Sendable (Notice) -> Void = { _ in }
    ) {
        self.source = source
        self.presenter = presenter
        self.timing = timing
        self.startedAt = startedAt
        self.now = now
        self.onChange = onChange
        (events, incoming) = AsyncStream.makeStream(
            of: VirtualMachineEvent.self, bufferingPolicy: .bufferingNewest(2000))
        // Held from the first page, so the app neither alerts again nor withdraws it (ADR-0240).
        if let toldUpdate {
            lastSequence = 1
            notices[.update] = Notice(
                id: .update, sequence: 1, subject: .updateAvailable(toldUpdate), date: now(), isHandled: true)
        }
    }

    public nonisolated func note(_ event: VirtualMachineEvent) {
        incoming.yield(event)
    }

    // Once, for osmatesd's life: the creations an earlier osmatesd left, the machines that run, then each event.
    public func run() async {
        for creation in await source.creations() where creations[creation.id] == nil {
            creations[creation.id] = Creation(creation, startedAt: creation.startedAt, ran: false)
        }
        await readMachines()
        for await event in events {
            await take(event)
        }
        // Cancelled: the room check, the hang waits and the memory waits go with it.
        roomCheck?.cancel()
        roomCheck = nil
        for id in Array(hangs.keys) {
            disarm(id)
        }
        for id in Array(memoryOvers.keys) {
            dropMemoryOver(id)
        }
        pressureWait?.cancel()
        pressureWait = nil
    }

    private func take(_ event: VirtualMachineEvent) async {
        let id = event.machine
        switch event.kind {
        case .creationStarted:
            if let creation = await source.creations().first(where: { $0.id == id }) {
                creations[id] = Creation(creation, startedAt: event.date, ran: true)
            }
            withdraw(.creation(id))
        case .created:
            created(event)
        case .creationInterrupted(let interruption):
            interrupted(event, interruption)
        case .deleted:
            creations[id] = nil
            startingWhenReady.remove(id)
            unresponsive.remove(id)
            refusedWatchdogs.remove(id)
            disarm(id)
            dropMemoryOver(id)
            for notice in [NoticeID.ready(id), .creation(id), .hang(id), .login(id), .memory(id), .watchdog(id)] {
                withdraw(notice)
            }
            for notice in notices.values where notice.machine == id && notice.id.isMacOSSave {
                withdraw(notice.id)
            }
        case .guestUnresponsive:
            unresponsive.insert(id)
            await arm(id, after: timing.hangWait)
        case .agentConnected, .restarted, .resumedFromMemory:
            unresponsive.remove(id)
            refusedWatchdogs.remove(id)
            disarm(id)
            withdraw(.hang(id))
        // The hang the watchdog held back is due by now: the watchdog acts a minute after it.
        case .watchdogRefused:
            if refusedWatchdogs.insert(id).inserted, unresponsive.contains(id) {
                await arm(id, after: .zero)
            }
        case .watchdogRestarting:
            refusedWatchdogs.remove(id)
        case .state(let state, _):
            if state == .starting {
                startingWhenReady.remove(id)
                withdraw(.ready(id))
                withdraw(.watchdog(id))
            }
            if state == .running {
                withdraw(.login(id))
            }
            // A change of the running detail, as a snapshot or a lost network shows, keeps the wait.
            if state != .running {
                unresponsive.remove(id)
                disarm(id)
                withdraw(.hang(id))
            }
            if state != .running, state != .paused {
                refusedWatchdogs.remove(id)
                dropMemoryOver(id)
                withdraw(.memory(id))
            }
            // An installation's worker that rejoined this osmatesd.
            creations[id]?.ran = true
            if states[id] != state || state == .paused {
                states[id] = state
                await readMachines()
            }
        // The round reads a machine's state before it announces, so the machine may run by now.
        case .notStartedAtLogin(let explanation) where states[id] != .running && states[id] != .paused:
            publish(.login(id), .notStartedAtLogin(machine: id, name: event.name, explanation: explanation))
        case .notStartedWhenReady(let explanation):
            if startingWhenReady.remove(id) != nil {
                publish(.ready(id), .notStartedWhenReady(machine: id, name: event.name, explanation: explanation))
            }
        case .watchdogLeftStopped(let explanation) where states[id] != .running && states[id] != .paused:
            publish(.watchdog(id), .stoppedByWatchdog(machine: id, name: event.name, explanation: explanation))
        case .memoryOverBudget(let memory):
            await overMemoryBudget(id, memory)
        case .memoryWithinBudget:
            dropMemoryOver(id)
            withdraw(.memory(id))
        // The watch tries every 30 minutes; the person hears once of each update it could not save for.
        case .macOSUpdateNotSaved(let offered, let reason):
            let notice = NoticeID.macOSSave(id, offered: offered)
            if toldMacOSSaves.insert(notice).inserted {
                publish(
                    notice, .macOSUpdateNotSaved(machine: id, name: event.name, offered: offered, reason: reason))
            }
        case .workspaceDiffTaken(let path, let changes, let returnPaths, true):
            publish(
                .diff(event.sequence, startedAt: startedAt),
                .diffTaken(machine: id, name: event.name, path: path, changes: changes, returnPaths: returnPaths))
        // Each comparison is told, an agent's machine's too: the files are the person's (ADR-0168).
        case .returnPathsChanged(let report):
            publish(
                .returnPaths(event.sequence, startedAt: startedAt),
                .returnPathsChanged(
                    machine: id, name: event.name, changes: Array(report.changes.prefix(Notice.shownReturnPaths)),
                    count: report.count))
        default:
            break
        }
    }

    // MARK: - Creations

    // A clone has no creation; an agent's and a quick one say nothing. A machine osmatesd starts once ready has its
    // window in the notice's place, and a start it could not make tells why, however long the creation took
    // (ADR-0233).
    private func created(_ event: VirtualMachineEvent) {
        guard let creation = creations.removeValue(forKey: event.machine), creation.creator == nil else { return }
        if creation.startsMachine {
            startingWhenReady.insert(event.machine)
            return
        }
        guard event.date.timeIntervalSince(creation.startedAt) >= timing.longCreation.timeInterval else { return }
        publish(.ready(event.machine), .ready(machine: event.machine, name: event.name, kind: creation.kind))
    }

    // A quicker failure happens with whoever started it in front. The update's stop is none: the next osmatesd goes on
    // with it (ADR-0093 point 7).
    private func interrupted(_ event: VirtualMachineEvent, _ interruption: CreationInterruption) {
        guard let creation = creations[event.machine], creation.ran, creation.creator == nil,
            event.date.timeIntervalSince(creation.startedAt) >= timing.longCreation.timeInterval
        else { return }
        if case .failed(let explanation) = interruption, explanation.code == Self.updateCode {
            return
        }
        creations[event.machine]?.ran = false
        let explanation =
            switch interruption {
            case .failed(let explanation): explanation
            case .installationFileNeeded:
                Explanation(
                    problem: interruption.text, actions: [.resumeCreation(name: event.name, file: creation.file)])
            case .installerStopped, .setUpStopped:
                Explanation(problem: interruption.text, actions: [.resumeCreation(name: event.name, file: nil)])
            }
        publish(
            .creation(event.machine),
            .creationStopped(machine: event.machine, name: event.name, explanation: explanation))
    }

    // MARK: - Memory

    // An agent's machine tells too: the Mac's memory is the person's (ADR-0149).
    private func overMemoryBudget(_ id: VirtualMachineID, _ memory: MachineMemory) async {
        dropMemoryOver(id)
        guard notices[.memory(id)].map(\.isWithdrawn) ?? true else { return }
        let token = UUID()
        memoryOvers[id] = (token, nil)
        await tellMemory(id, token, memory)
    }

    // Within half an hour of the last memory alert the over waits out the rest, as a hang does.
    private func tellMemory(_ id: VirtualMachineID, _ token: UUID, _ memory: MachineMemory) async {
        await readMachines()
        guard memoryOvers[id]?.token == token else { return }
        guard let machine = machines[id], !machine.isInstalling, machine.state == .running || machine.state == .paused
        else {
            memoryOvers[id] = nil
            return
        }
        let rest = quiet(for: [NoticeID.memory(id).rawValue])
        guard rest <= .zero else {
            memoryOvers[id] = (token, memoryWait(rest, id, token, memory))
            return
        }
        memoryOvers[id] = nil
        publish(.memory(id), .overMemoryBudget(machine: id, name: machine.name, memory: memory))
    }

    private func memoryWait(_ wait: Duration, _ id: VirtualMachineID, _ token: UUID, _ memory: MachineMemory)
        -> Task<Void, Never>
    {
        let clock = timing.waitClock
        return Task {
            do {
                try await clock.sleep(for: wait)
            } catch {
                return
            }
            await self.tellMemory(id, token, memory)
        }
    }

    private func dropMemoryOver(_ id: VirtualMachineID) {
        memoryOvers.removeValue(forKey: id)?.wait?.cancel()
    }

    // MARK: - The Mac's memory (ADR-0170)

    // A spike shorter than the wait tells nothing; the notice stands until the Mac is back to normal.
    public func hostChanged(_ condition: HostCondition) async {
        let level = condition.memory
        guard level != memoryPressure else { return }
        memoryPressure = level
        pressureWait?.cancel()
        pressureWait = nil
        switch level {
        case .critical:
            let (clock, wait) = (timing.waitClock, timing.pressureWait)
            pressureWait = Task {
                do {
                    try await clock.sleep(for: wait)
                } catch {
                    return
                }
                await self.pressureDue()
            }
        case .warning:
            break
        case .normal:
            withdraw(.hostMemory)
        }
    }

    // A wait cancelled after its sleep ended is stale, and a newer one may stand in pressureWait.
    private func pressureDue() async {
        guard !Task.isCancelled else { return }
        pressureWait = nil
        await readMachines()
        judgeMemory()
    }

    // The library machines that hold memory the person can give back: running or paused, an agent's too, not an
    // installation or a machine from a spec file.
    private var memoryHolders: [MemoryHolder] {
        MemoryHolder.ranked(
            machines.values.filter { !$0.isInstalling && ($0.state == .running || $0.state == .paused) }
                .compactMap { machine in machine.memorySize.map { MemoryHolder(name: machine.name, memory: $0) } })
    }

    // Told once a critical spell outlasts its wait, or as a machine starts in one; gone once nothing holds memory.
    private func judgeMemory() {
        let holders = memoryHolders
        guard !holders.isEmpty else {
            withdraw(.hostMemory)
            return
        }
        guard memoryPressure == .critical, pressureWait == nil, notices[.hostMemory].map(\.isWithdrawn) ?? true
        else { return }
        publish(.hostMemory, .macLowOnMemory(machines: holders))
    }

    // MARK: - Not responding

    // The worker's report, then `hangWait` on a clock that stands still while the Mac sleeps. Ignored while a wait or
    // a notice stands, for machines an agent made, whose agent reads the event, and for machines whose watchdog acts.
    private func arm(_ id: VirtualMachineID, after wait: Duration) async {
        guard hangs[id] == nil, notices[.hang(id)].map(\.isWithdrawn) ?? true else { return }
        await readMachines()
        guard let machine = machines[id], machine.creator == nil, !machine.isInstalling,
            !machine.watchdog || refusedWatchdogs.contains(id), machine.state == .running, hangs[id] == nil
        else { return }
        let token = UUID()
        hangs[id] = (token, hangWait(wait, id, token))
    }

    private func hangWait(_ wait: Duration, _ id: VirtualMachineID, _ token: UUID) -> Task<Void, Never> {
        let clock = timing.waitClock
        return Task {
            do {
                try await clock.sleep(for: wait)
            } catch {
                return
            }
            self.hangDue(id, token)
        }
    }

    // Due within the half hour since the machine's last hang alert, it waits for the rest of it.
    private func hangDue(_ id: VirtualMachineID, _ token: UUID) {
        guard hangs[id]?.token == token else { return }
        let rest = quiet(for: [NoticeID.hang(id).rawValue])
        if rest > .zero {
            hangs[id] = (token, hangWait(rest, id, token))
            return
        }
        hangs[id] = nil
        guard let machine = machines[id] else { return }
        publish(
            .hang(id),
            .notResponding(machine: id, name: machine.name, hasDisplay: machine.hasDisplay, worker: machine.worker))
    }

    private func disarm(_ id: VirtualMachineID) {
        hangs.removeValue(forKey: id)?.wait.cancel()
    }

    // MARK: - Updates (ADR-0240)

    // Once per version, which `told` says an earlier osmatesd did: that one is held without an alert or an open.
    public func offerUpdate(_ offer: ReleaseOffer?, told: Bool) {
        guard let offer else {
            withdraw(.update)
            return
        }
        let subject = NoticeSubject.updateAvailable(offer)
        if let held = notices[.update], !held.isWithdrawn, held.subject == subject { return }
        guard told else {
            publish(.update, subject, repeatingAfter: ["update-\(offer.build)"])
            return
        }
        lastSequence += 1
        let notice = Notice(id: .update, sequence: lastSequence, subject: subject, date: now(), isHandled: true)
        notices[.update] = notice
        withdrawnAt[.update] = nil
        changed(notice)
    }

    // MARK: - Room

    // The check runs while a library machine's or an installation's worker runs, and machines from spec files are
    // left out (ADR-0073 point 4).
    private func readMachines() async {
        let read = await source.machines()
        machines = Dictionary(read.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let runs = read.contains { !$0.state.isFinal }
        let starts = runs && roomCheck == nil
        if !runs {
            roomCheck?.cancel()
            roomCheck = nil
        }
        let paused = Dictionary(
            read.filter(\.isPausedForRoom).compactMap { machine in machine.pauseReason.map { (machine.id, $0) } },
            uniquingKeysWith: { $1 })
        let pauseChanged = paused != pausedForRoom
        pausedForRoom = paused
        judgeMemory()
        // A check that starts reads at once.
        if starts {
            startRoomCheck()
        } else if runs, pauseChanged, let space = try? await source.freeSpace() {
            judgeRoom(space)
        } else if !runs, case .pausedForRoom = notices[.room].flatMap({ $0.isWithdrawn ? nil : $0.subject }) {
            // Its machines ended while paused, as when their workers are force quit.
            withdraw(.room)
        }
    }

    private func startRoomCheck() {
        let every = timing.roomCheck
        roomCheck = Task {
            while !Task.isCancelled {
                if let space = try? await source.freeSpace() {
                    judgeRoom(space)
                }
                // A little leeway lets the Mac group wakes; the warning still comes within 20 seconds.
                try? await Task.sleep(for: every, tolerance: every / 5, clock: SuspendingClock())
            }
        }
    }

    // Almost full under the reserve plus 10 GiB, again roomy 2 GiB above it with nothing paused for room. A pause for
    // room turns the notice into one that names the machines, which alerts at once.
    private func judgeRoom(_ space: VolumeSpace) {
        let paused = machines.values.filter { pausedForRoom[$0.id] != nil }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if space.free < HostRoom.warning {
            isLow = true
        } else if space.free >= HostRoom.warningCleared, paused.isEmpty {
            isLow = false
        }
        let standing = notices[.room].flatMap { $0.isWithdrawn ? nil : $0.subject }
        if !paused.isEmpty {
            let full = paused.contains {
                if case .volumeFull = $0.pauseReason { true } else { false }
            }
            let marks = paused.compactMap { machine -> UInt64? in
                if case .volumeLow(_, let mark) = machine.pauseReason { mark } else { nil }
            }
            let subject = NoticeSubject.pausedForRoom(
                volume: space.name, names: paused.map(\.name), full: full, resumesAt: full ? nil : marks.max())
            if case .pausedForRoom = standing { return }
            publish(.room, subject, repeatingAfter: ["room.paused"])
            return
        }
        if case .pausedForRoom = standing {
            withdraw(.room)
        }
        if isLow {
            if case .roomRunningLow = standing { return }
            publish(
                .room, .roomRunningLow(volume: space.name, free: space.free), repeatingAfter: ["room", "room.paused"])
        } else {
            withdraw(.room)
        }
    }

    // MARK: - Changes

    // An id alerts at most once in `repeatAfter`; `keys` name what counts as its last alert, the first is this one.
    private func publish(_ id: NoticeID, _ subject: NoticeSubject, repeatingAfter keys: [String]? = nil) {
        let keys = keys ?? [id.rawValue]
        guard quiet(for: keys) <= .zero else { return }
        lastAlerts[keys[0]] = timing.alertClock()
        lastSequence += 1
        let notice = Notice(id: id, sequence: lastSequence, subject: subject, date: now())
        notices[id] = notice
        withdrawnAt[id] = nil
        changed(notice)
        openAppIfNoneFollows()
    }

    // What is left of the half hour since the last of these alerts.
    private func quiet(for keys: [String]) -> Duration {
        let at = timing.alertClock()
        return keys.compactMap { key in lastAlerts[key].map { $0 + timing.repeatAfter - at } }.max() ?? .zero
    }

    private func withdraw(_ id: NoticeID) {
        guard var notice = notices[id], !notice.isWithdrawn else { return }
        lastSequence += 1
        notice.sequence = lastSequence
        notice.isWithdrawn = true
        notices[id] = notice
        withdrawnAt[id] = .now
        changed(notice)
    }

    private func changed(_ notice: Notice) {
        trim()
        let waiting = waiters
        waiters = [:]
        for waiter in waiting.values {
            waiter.resume()
        }
        onChange(notice)
    }

    // Withdrawn ones go after `withdrawnKept`; past `kept`, handled and withdrawn ones go first, then the oldest.
    private func trim() {
        let at = ContinuousClock.now
        for (id, since) in withdrawnAt where at - since >= timing.withdrawnKept {
            notices[id] = nil
            withdrawnAt[id] = nil
        }
        guard notices.count > Notice.kept else { return }
        let order = notices.values.sorted { lhs, rhs in
            let left = lhs.isHandled || lhs.isWithdrawn
            let right = rhs.isHandled || rhs.isWithdrawn
            return left != right ? left : lhs.sequence < rhs.sequence
        }
        for notice in order.prefix(notices.count - Notice.kept) {
            notices[notice.id] = nil
            withdrawnAt[notice.id] = nil
        }
    }

    // MARK: - Opening the app (ADR-0110 point 3)

    // Hidden and not activated, at most once in `openAgain` across all notices, unless an app follows or the last one
    // said macOS does not let it notify; a notice that gets no open waits for the next app.
    private func openAppIfNoneFollows() {
        let at = ContinuousClock.now
        guard !(lastPoll.map { at - $0 < timing.appFollows } ?? false), lastDelivering != false,
            lastOpen.map({ at - $0 >= timing.openAgain }) ?? true
        else { return }
        lastOpen = at
        let presenter = presenter
        Task { await presenter.openAppHidden() }
    }

    // MARK: - The app's poll

    public func notices(after sequence: UInt64?, waiting wait: Duration, delivering: Bool) async throws
        -> NoticePage
    {
        guard wait >= .zero, wait <= Notice.longestWait else {
            throw ServiceError.invalidInput("A wait for notices lasts at most 30 seconds.")
        }
        let deadline = ContinuousClock.now + wait
        while true {
            lastPoll = .now
            lastDelivering = delivering
            trim()
            let found = notices.values.filter { $0.sequence > (sequence ?? 0) }.sorted { $0.sequence < $1.sequence }
            // A sequence past this osmatesd's comes from an earlier one: the page's start tells the app at once.
            if !found.isEmpty || (sequence ?? 0) > lastSequence || ContinuousClock.now >= deadline || Task.isCancelled {
                return NoticePage(startedAt: startedAt, notices: found)
            }
            await change(before: deadline)
        }
    }

    // The notice the app took, not one published again under its id meanwhile.
    public func handleNotice(_ id: NoticeID, sequence: UInt64) {
        guard notices[id]?.sequence == sequence else { return }
        notices[id]?.isHandled = true
    }

    // Until a notice changes, the deadline passes or the poll is cancelled.
    private func change(before deadline: ContinuousClock.Instant) async {
        let waiter = UUID()
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            self.wake(waiter)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[waiter] = continuation
                }
            }
        } onCancel: {
            Task { await self.wake(waiter) }
        }
        timer.cancel()
    }

    private func wake(_ waiter: UUID) {
        waiters.removeValue(forKey: waiter)?.resume()
    }

    private static let updateCode = ServiceError.updatePending("").caseName
}
