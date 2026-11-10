import Foundation
import OSMatesDomain

// osmatesd's side of an update (ADR-0093 points 5 to 7 and 10).
public actor HostUpdate: UpdateHost {
    public struct Timing: Sendable {
        // An ended job's result stays this long for its client to read (ADR-0093 point 7).
        public var resultGrace: Duration
        // A ready osmatesd exits this long after the app's last request.
        public var readyExit: Duration
        // How often the drain looks at its steps.
        public var poll: Duration
        // How long the bring back waits for a machine to start, and the drain for a worker of another build to end
        // its machine, before the next.
        public var startWait: Duration
        public var foreignEndWait: Duration

        public init(
            resultGrace: Duration = .seconds(10), readyExit: Duration = .seconds(120),
            poll: Duration = .milliseconds(500),
            startWait: Duration = .seconds(180), foreignEndWait: Duration = .seconds(600)
        ) {
            self.resultGrace = resultGrace
            self.readyExit = readyExit
            self.poll = poll
            self.startWait = startWait
            self.foreignEndWait = foreignEndWait
        }
    }

    private let supervisor: VirtualMachineSupervisor
    private let library: MachineLibrary
    private let jobs: JobQueue
    private let gate: UpdateGate
    private let app: any InstalledApp
    private let processIdentifier: Int32
    private let presenter: any ApprovalPresenter
    private let exit: @Sendable () -> Void
    private let timing: Timing

    private var openedApp = false
    private var restarting = false
    private var choices: [String: UpdateChoice] = [:]
    private var steps: [String: (step: UpdateStep, reason: String?)] = [:]
    // Items with a step as last listed, and those the step ended, kept in the plan with that step.
    private var tracked: [String: UpdatePlan.Item] = [:]
    private var ended: [String: UpdatePlan.Item] = [:]
    private var draining: Task<Void, Never>?
    private var shutdowns: [String: Task<Void, Never>] = [:]
    private var lastAppRequest = ContinuousClock.now
    private var readyExit: Task<Void, Never>?
    private var bringBacks: [BringBack] = []
    // One bring back at a time: the start's, then one after each drain of machines of another build.
    private var bringingBack: Task<Void, Never>?
    // A finish that meets this osmatesd as it starts waits until the start's bring back read the marks.
    private var marksRead: Bool
    private var marksWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        supervisor: VirtualMachineSupervisor, library: MachineLibrary, jobs: JobQueue, gate: UpdateGate,
        app: any InstalledApp, processIdentifier: Int32, timing: Timing = Timing(), bringsBackAtStart: Bool = false,
        presenter: any ApprovalPresenter, exit: @escaping @Sendable () -> Void
    ) {
        marksRead = !bringsBackAtStart
        self.supervisor = supervisor
        self.library = library
        self.jobs = jobs
        self.gate = gate
        self.app = app
        self.processIdentifier = processIdentifier
        self.timing = timing
        self.presenter = presenter
        self.exit = exit
    }

    // MARK: - What a client of any build reads

    public func identity() async -> ServiceIdentity {
        ServiceIdentity(
            build: app.own.build ?? AppBuild(version: "unknown", signature: AppBuild.replacedSignature),
            application: app.launchPath.path, processIdentifier: processIdentifier,
            phase: await phase())
    }

    private func phase() async -> UpdatePhase {
        if restarting { return .restarting }
        guard await gate.isOutdated() else { return .serving }
        guard gate.isDraining else { return .outdated }
        guard await nothingHolds() else { return .draining }
        scheduleReadyExit()
        return .ready
    }

    // A download holds nothing: the next osmatesd goes on with it (ADR-0093 point 7).
    private func nothingHolds() async -> Bool {
        guard await !supervisor.anyMachineRuns(), await jobs.runningJobs().isEmpty,
            await !supervisor.hasHoldingCreations()
        else { return false }
        return await !jobs.hasUnreadEnded(within: timing.resultGrace)
    }

    public func plan() async -> UpdatePlan {
        let outdated = await gate.isOutdated()
        var items = await supervisor.updateItems(foreignOnly: !outdated)
        if outdated {
            items += await jobs.runningJobs().map { job in
                UpdatePlan.Item(
                    id: job.id.description, name: job.summary, kind: .job, holds: true,
                    state: job.machine.isEmpty ? "running" : "running on \(job.machine)")
            }
        }
        // A machine that ended in an earlier drain and runs again is a new item, which takes a new choice.
        for item in items where item.holds && ended[item.id] != nil {
            forget(item.id)
        }
        for index in items.indices {
            guard let (step, reason) = steps[items[index].id] else { continue }
            items[index].step = step
            items[index].reason = reason ?? items[index].reason
            tracked[items[index].id] = items[index]
        }
        // A step ended its item once the item left the listing or no longer holds.
        for (id, item) in tracked where ended[id] == nil {
            guard let step = steps[id]?.step, let final = Self.end(of: step) else { continue }
            let current = items.first { $0.id == id }
            guard current?.holds != true else { continue }
            var done = current ?? item
            done.holds = false
            done.step = final
            ended[id] = done
        }
        items = items.filter { ended[$0.id] == nil } + ended.values
        return UpdatePlan(phase: await phase(), room: await library.room(), items: items)
    }

    private func forget(_ id: String) {
        steps[id] = nil
        tracked[id] = nil
        ended[id] = nil
        choices[id] = nil
    }

    private static func end(of step: UpdateStep) -> UpdateStep? {
        switch step {
        case .suspending: .suspended
        case .shuttingDown: .stopped
        case .cancelling: .ended
        default: nil
        }
    }

    public func bringBackStatus() async -> [BringBack] {
        if !marksRead {
            await withCheckedContinuation { marksWaiters.append($0) }
        }
        return bringBacks
    }

    private func noteMarksRead() {
        marksRead = true
        for waiter in marksWaiters {
            waiter.resume()
        }
        marksWaiters = []
    }

    // MARK: - Messages of another build

    // A client of another build was refused before its body was read. With nothing holding, an outdated osmatesd
    // answers restarting and goes, so that launchd starts the new one; else it opens the app, once (ADR-0093 point 5).
    public func noteOtherBuild(_ build: String) async -> ServiceIdentity {
        guard await gate.isOutdated(), !restarting else { return await identity() }
        if await nothingHolds() {
            restarting = true
        } else if !openedApp {
            openedApp = true
            Task { await presenter.openApp() }
        }
        return await identity()
    }

    public func announce(_ worker: ForeignWorker, control: any ForeignControl) async {
        await supervisor.announce(worker, control: control)
    }

    // MARK: - The drain (ADR-0093 point 7)

    public func drain(_ choices: [String: UpdateChoice], application: String, caller: String) async throws
        -> UpdatePlan
    {
        lastAppRequest = .now
        let path = app.launchPath.path
        guard UpdateTransition.isSamePath(application, app.launchPath) else {
            throw ServiceError.invalidInput(
                "osmatesd runs from \(path), so only the OSMates there finishes its update.")
        }
        guard let installed = app.onDisk(), installed.signature == caller else {
            throw ServiceError.invalidInput(
                "Only the OSMates installed at \(path) finishes the update, and this one is another build.")
        }
        let refusals = await plan().refusals(of: choices, engineRevision: installed.engine)
        guard refusals.isEmpty else { throw ServiceError.invalidInput(refusals.joined(separator: " ")) }
        let outdated = await gate.isOutdated()
        if outdated, !gate.isDraining {
            gate.startDraining()
            await supervisor.pauseCreationsForUpdate()
            await supervisor.endStartLineForUpdate()
        }
        for (id, choice) in choices where ended[id] == nil {
            self.choices[id] = choice
            if steps[id]?.step == .failed {
                steps[id] = nil
            }
        }
        if draining == nil {
            let plan = await plan()
            if !outdated {
                // A bring back under way keeps its machines; the app follows these too.
                let ending = plan.items.filter { item in
                    item.kind == .foreignMachine && [.suspend, .shutDown].contains(self.choices[item.id] ?? .wait)
                }.map { BringBack(name: $0.name, step: .waiting) }
                if bringingBack == nil {
                    bringBacks = ending
                } else {
                    ending.forEach(note)
                }
            }
            draining = Task { await self.runDrain(foreignOnly: !outdated) }
        }
        return await plan()
    }

    // Cancels and shutdowns go at once; suspends one at a time in name order, each after the jobs on its machine that
    // wait. A step that fails leaves its item holding with the reason.
    private func runDrain(foreignOnly: Bool) async {
        while true {
            let plan = await plan()
            for item in plan.holding where steps[item.id] == nil {
                switch choices[item.id] ?? .wait {
                case .cancel where !item.isMachine: begin(cancelling: item)
                case .shutDown where item.isMachine: begin(shuttingDown: item)
                default: break
                }
            }
            let runningJobs = await jobs.runningJobs()
            let next = plan.holding.first { item in
                item.isMachine && steps[item.id] == nil && choices[item.id] == .suspend
                    && !runningJobs.contains {
                        $0.machine == item.name && (choices[$0.id.description] ?? .wait) == .wait
                    }
            }
            if let next {
                await suspend(next)
                continue
            }
            let pending = plan.holding.contains { item in
                let choice = choices[item.id] ?? .wait
                return choice != .wait && (steps[item.id] == nil || steps[item.id]?.step != .failed)
            }
            guard pending || !shutdowns.isEmpty else { break }
            try? await Task.sleep(for: timing.poll)
        }
        draining = nil
        // What it ended comes back in this osmatesd, and a later drain starts afresh for it.
        if foreignOnly {
            for id in ended.keys {
                forget(id)
            }
            await bringBack()
        }
    }

    private func set(_ step: UpdateStep, of item: UpdatePlan.Item, reason: String? = nil) {
        steps[item.id] = (step, reason)
        tracked[item.id] = item
    }

    private func begin(cancelling item: UpdatePlan.Item) {
        set(.cancelling, of: item)
        Task {
            do {
                if item.kind == .creation {
                    try await supervisor.deleteMachine(named: item.name)
                } else if let id = JobID(item.id) {
                    try await jobs.cancelJob(id)
                }
            } catch {
                fail(item, error)
            }
        }
    }

    private func begin(shuttingDown item: UpdatePlan.Item) {
        set(.shuttingDown, of: item)
        shutdowns[item.id] = Task {
            do {
                try await mark(item, .start)
                guard let id = VirtualMachineID(item.id) else { throw ServiceError.noSuchMachine(item.name) }
                _ = try await supervisor.stop(id, force: false, workspace: .take, discardingMemory: false)
            } catch {
                await unmarkIfRunning(item)
                fail(item, error)
            }
            shutdowns[item.id] = nil
        }
    }

    private func suspend(_ item: UpdatePlan.Item) async {
        set(.suspending, of: item)
        do {
            try await mark(item, .resume)
            let status = try await supervisor.suspendMachine(named: item.name)
            if item.kind == .foreignMachine {
                try await waitForForeignEnd(of: item)
            } else if status.state != .suspended {
                throw ServiceError.cannotSuspend(item.name, reason: status.detail ?? "it is \(status.state.rawValue)")
            }
        } catch {
            await unmarkIfRunning(item)
            fail(item, error)
        }
    }

    // A worker of another build ends its machine itself and lets go of the bundle once it saved it.
    private func waitForForeignEnd(of item: UpdatePlan.Item) async throws {
        let machine = try await library.machine(named: item.name)
        let deadline = ContinuousClock.now + timing.foreignEndWait
        while await supervisor.runs(machine) {
            guard ContinuousClock.now < deadline else {
                throw ServiceError.cannotSuspend(
                    item.name,
                    reason: "its worker of OSMates \(item.build ?? "another build") did not end it within "
                        + timing.foreignEndWait.spoken)
            }
            try await Task.sleep(for: timing.poll)
        }
    }

    private func fail(_ item: UpdatePlan.Item, _ error: any Error) {
        set(.failed, of: item, reason: (error as? ServiceError)?.description ?? String(describing: error))
    }

    // Before the step, so that a cut at any point leaves the machine to the next osmatesd.
    private func mark(_ item: UpdatePlan.Item, _ action: AfterUpdate.Action) async throws {
        guard item.library, let build = app.own.build,
            let machine = try? await library.machine(named: item.name), !machine.isEphemeral
        else { return }
        let mark = AfterUpdate(action: action, build: build, run: await supervisor.startOptions(of: machine))
        try await library.setAfterUpdate(mark, of: machine)
    }

    private func unmarkIfRunning(_ item: UpdatePlan.Item) async {
        guard let machine = try? await library.machine(named: item.name), await supervisor.runs(machine) else {
            return
        }
        await library.removeAfterUpdate(of: machine)
    }

    private func scheduleReadyExit() {
        guard readyExit == nil else { return }
        readyExit = Task {
            while !Task.isCancelled {
                let due = lastAppRequest + timing.readyExit
                guard ContinuousClock.now >= due else {
                    try? await Task.sleep(until: due, clock: .continuous)
                    continue
                }
                exit()
                return
            }
        }
    }

    // The app's every bootstrap request keeps a ready osmatesd for `readyExit` more.
    public func noteAppRequest() {
        lastAppRequest = .now
    }

    // MARK: - Bringing back (ADR-0093 point 10)

    // After any bring back before it, one machine at a time in name order; one that runs keeps its mark.
    public func bringBack() async {
        let before = bringingBack
        let round = Task {
            await before?.value
            await bringBackMarked()
        }
        bringingBack = round
        await round.value
        if bringingBack == round {
            bringingBack = nil
        }
    }

    private func bringBackMarked() async {
        defer { noteMarksRead() }
        guard await !gate.isOutdated() else { return }
        let machines = ((try? await library.machines()) ?? []).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        var marked: [(MachineConfiguration, AfterUpdate)] = []
        for machine in machines {
            if let mark = await library.afterUpdate(of: machine) {
                marked.append((machine, mark))
            }
        }
        bringBacks = marked.map { BringBack(name: $0.0.name, step: .waiting) }
        noteMarksRead()
        for (machine, mark) in marked {
            note(BringBack(name: machine.name, step: .starting))
            note(await bringBack(machine, mark))
        }
    }

    // By name: a drain may add machines while a bring back runs.
    private func note(_ bringBack: BringBack) {
        if let index = bringBacks.firstIndex(where: { $0.name == bringBack.name }) {
            bringBacks[index] = bringBack
        } else {
            bringBacks.append(bringBack)
        }
    }

    private func bringBack(_ machine: MachineConfiguration, _ mark: AfterUpdate) async -> BringBack {
        guard (try? await library.machines().contains { $0.id == machine.id }) == true else {
            return BringBack(name: machine.name, step: .skipped, detail: "It was deleted.")
        }
        if await supervisor.runs(machine) {
            return BringBack(name: machine.name, step: .skipped, detail: "It runs already; its mark stays.")
        }
        // The events since this start say whether the memory the update saved was discarded for the disk.
        let before = (try? await supervisor.events(after: nil, of: machine.name, waiting: .zero))?.last?.sequence
        do {
            _ = try await supervisor.startMachine(named: machine.name, options: mark.startOptions)
            let deadline = ContinuousClock.now + timing.startWait
            while await supervisor.isStarting(machine.id), ContinuousClock.now < deadline {
                try await Task.sleep(for: timing.poll)
            }
            let status = try await supervisor.virtualMachines().first { $0.id == machine.id }
            let started = status?.state == .running || status?.state == .paused
            let events = (try? await supervisor.events(after: before, of: machine.name, waiting: .zero)) ?? []
            return BringBack(
                name: machine.name, step: started ? .started : .failed,
                detail: status?.detail ?? (status == nil ? "It is no longer listed." : nil),
                fromDisk: started && events.contains { $0.kind == .suspensionDiscarded })
        } catch {
            return BringBack(
                name: machine.name, step: .failed,
                detail: (error as? ServiceError)?.description ?? String(describing: error))
        }
    }
}
