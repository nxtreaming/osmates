import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The library window's model: osmatesd's machines and creations, kept current by its events, with their thumbnails
// and the actions the window offers (ADR-0047). One per app.
@MainActor
@Observable
public final class LibraryModel {
    public struct Timing: Sendable {
        // How long one request for events waits (ADR-0035), how often creations are asked for, how often thumbnails
        // and the selected machine's guest are while the window is active, and how long a session that could not
        // load waits before it tries again.
        public var eventWait: Duration
        public var creationPoll: Duration
        public var thumbnailPoll: Duration
        public var retry: Duration

        public init(
            eventWait: Duration = .seconds(30), creationPoll: Duration = .seconds(1),
            thumbnailPoll: Duration = .seconds(5), retry: Duration = .seconds(2)
        ) {
            self.eventWait = eventWait
            self.creationPoll = creationPoll
            self.thumbnailPoll = thumbnailPoll
            self.retry = retry
        }
    }

    public enum Action: Hashable, Sendable {
        case start, shutDown, forceStop, delete, cancel, resume, create, compact
        // Pausing, resuming or ending an agent's session, and undoing it (ADR-0077).
        case controlAgent, undoAgentSession
        // Reaching a machine with ssh, adding the include to ~/.ssh/config, and a host key that changed, which the
        // person may accept (ADR-0056).
        case ssh, sshSetup, renewHostKey
    }

    // The room a compaction needs, once the disk is counted, what the old blocks keep when snapshots or clones share
    // them, and the room left after the copy when it is so little that the disk may stay fragmented (ADR-0053).
    public struct CompactionPlan: Hashable, Sendable {
        public var neededSpace: UInt64?
        public var keptByCopies: UInt64?
        public var littleRoomLeft: UInt64?

        public init(neededSpace: UInt64?, keptByCopies: UInt64? = nil, littleRoomLeft: UInt64? = nil) {
            self.neededSpace = neededSpace
            self.keptByCopies = keptByCopies
            self.littleRoomLeft = littleRoomLeft
        }
    }

    // A request that failed, with the error osmatesd or the connection gave; the app titles it, and its explanation
    // offers what the library performs (ADR-0104).
    public struct Failure: Identifiable, Sendable {
        public let id = UUID()
        public var action: Action
        public var machine: String?
        public var error: any Error
        // The app a renewed host key opens.
        public var sshApp: SSHApp?

        public init(action: Action, machine: String?, error: any Error, sshApp: SSHApp? = nil) {
            self.action = action
            self.machine = machine
            self.error = error
            self.sshApp = sshApp
        }

        public func recoverable(title: String) -> RecoverableFailure {
            RecoverableFailure(title: title, error: error, performing: LibraryEntry.libraryActions)
        }
    }

    public enum SSHApp: Hashable, Sendable {
        case terminal, vsCode
    }

    // The include sheet, before VS Code, whose Remote-SSH reads ~/.ssh/config, or from Set Up…; it opens `app` on
    // `machine` once the include is in.
    public struct SSHSetupRequest: Identifiable, Hashable, Sendable {
        public let id = UUID()
        public var machine: VirtualMachineID?
        public var app: SSHApp?
    }

    // A worker whose window to bring forward.
    public struct WindowRequest: Hashable, Sendable {
        public var machine: VirtualMachineID
        public var worker: Int32

        public init(machine: VirtualMachineID, worker: Int32) {
            self.machine = machine
            self.worker = worker
        }
    }

    public private(set) var items: [LibraryEntry] = []
    public private(set) var templates: [MachineTemplate] = []
    public private(set) var status: ServiceStatus?
    public private(set) var thumbnails: [VirtualMachineID: MachineThumbnail] = [:]
    public private(set) var isLoaded = false
    // Why osmatesd does not answer, while it does not.
    public private(set) var connectionProblem: (any Error)?
    // osmatesd of another build answered, which the update's model words instead; the library asks it nothing more
    // until `updateFinished()` (ADR-0093 point 8).
    public private(set) var otherBuild: ServiceIdentity?
    private var updateWait: CheckedContinuation<Void, Never>?
    public private(set) var windowRequest: WindowRequest?
    public var failure: Failure?
    public var searchText = ""
    public var selection: VirtualMachineID? {
        didSet {
            guard selection != oldValue else { return }
            selectedInfo = nil
            selectedSSHAddress = nil
            refreshSelectedInfo()
        }
    }
    // What osmatesd and the guest agent know of the selected machine: its addresses, agent and snapshots. Asked for
    // again when its state changes or an event names it, and while it runs with the thumbnails, since no event says
    // that the guest got an address.
    public private(set) var selectedInfo: MachineInfo?
    // While the library's scene is active, thumbnails of running machines are asked for. The scene stays active while
    // another app is in use.
    public var isActive = false
    // OSMates is the app in use, as NSApplication says: only then do Show Window and a Start show a machine's window
    // (ADR-0074).
    public var isAppActive = false
    public private(set) var sshIncludeStatus = SSHSetup.IncludeStatus.notInstalled
    public private(set) var hasVSCode = false
    // Why the include could not be added or removed, for Settings.
    public private(set) var sshSettingsFailure: (any Error)?
    public var sshSetupRequest: SSHSetupRequest?
    // The machine a terminal or VS Code is being opened for, while osmatesd sets ssh up.
    public private(set) var pendingSSH: VirtualMachineID?
    // The address ssh dials first for the selected machine, from its guest's and the Mac's networks.
    public private(set) var selectedSSHAddress: IPv4Address?

    private let service: any VirtualMachineService
    private let jobs: any JobService
    private let reconnections: AsyncStream<Void>
    private let ssh: SSHSetup
    private let timing: Timing
    private var session: Task<Void, Never>?
    private var lastSequence: UInt64?
    // The latest check of each running guest's network, from the machines' events (ADR-0078).
    private var guestNetworks: [VirtualMachineID: GuestNetwork] = [:]
    // Machines started from here, whose window shows once they run.
    private var windowsToShow: Set<VirtualMachineID> = []
    // A creation started from here, selected once it is listed.
    private var pendingSelection: String?
    // The welcome's first machine, started once it joins the library, by name, with whether its creation was listed
    // (ADR-0106).
    private var startsOnceCreated: [String: Bool] = [:]
    // Those it started, whose ready notice their window takes the place of (ADR-0110 point 9). By id: another machine
    // may take the name later.
    private var startedOnceCreated: Set<VirtualMachineID> = []
    private var thumbnailsShown: [VirtualMachineID: LibraryEntry.State] = [:]
    private var infoRequest: Task<Void, Never>?
    // Compactions the listing named or that started from here, with their progress, while their jobs run. Each job is
    // followed once, and the failure of one started here is reported.
    private var compactions: [VirtualMachineID: LibraryEntry.Compaction] = [:]
    private var followedCompactions: Set<JobID> = []
    private var compactionsStartedHere: Set<JobID> = []

    // `reconnections` yields when the connection to osmatesd ended, as `DaemonConnection.interruptions` does.
    public init(
        service: any VirtualMachineService, jobs: any JobService, reconnections: AsyncStream<Void>, ssh: SSHSetup,
        timing: Timing = Timing()
    ) {
        self.service = service
        self.jobs = jobs
        self.reconnections = reconnections
        self.ssh = ssh
        self.timing = timing
    }

    // `statusText` words a machine's state or a creation's step as its row shows it, which a search matches.
    public func filteredItems(statusText: (LibraryEntry) -> String) -> [LibraryEntry] {
        items.filter { $0.matches(searchText, statusText: statusText) }
    }

    public var selectedItem: LibraryEntry? {
        selection.flatMap { id in items.first { $0.id == id } }
    }

    public var takenNames: Set<String> {
        Set(items.map(\.name))
    }

    // No machine and no creation.
    public var isEmpty: Bool { items.isEmpty }

    public func item(_ id: VirtualMachineID) -> LibraryEntry? {
        items.first { $0.id == id }
    }

    // MARK: - Following osmatesd

    // Runs until cancelled: loads the library, follows its events, and loads it again when the connection ends or
    // osmatesd restarts.
    public func run() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in self.reconnections {
                    await self.restartSession()
                }
            }
            group.addTask { await self.runSessions() }
            await group.waitForAll()
        }
    }

    private func restartSession() {
        session?.cancel()
    }

    private func runSessions() async {
        while !Task.isCancelled {
            let session = Task { await self.followSession() }
            self.session = session
            await withTaskCancellationHandler {
                await session.value
            } onCancel: {
                session.cancel()
            }
        }
    }

    private func followSession() async {
        guard await load() else {
            if otherBuild != nil {
                await waitForTheUpdate()
            } else {
                try? await Task.sleep(for: timing.retry)
            }
            return
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.followEvents() }
            group.addTask { await self.pollCreations() }
            group.addTask { await self.pollWhileActive() }
            // The events end the session when osmatesd restarts or stops answering.
            await group.next()
            group.cancelAll()
        }
    }

    public func updateFinished() {
        otherBuild = nil
        endUpdateWait()
    }

    private func waitForTheUpdate() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if otherBuild == nil {
                    continuation.resume()
                } else {
                    updateWait = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.endUpdateWait() }
        }
    }

    private func endUpdateWait() {
        updateWait?.resume()
        updateWait = nil
    }

    // Loads everything again; false when osmatesd does not answer.
    @discardableResult
    public func load() async -> Bool {
        do {
            let status = try await service.status()
            if templates.isEmpty {
                templates = try await service.templates()
            }
            let events = try await service.events(after: nil, of: nil, waiting: .zero)
            self.status = status
            lastSequence = events.last?.sequence ?? 0
            guestNetworks = [:]
            noteNetworks(in: events)
            try await reloadListing()
            connectionProblem = nil
            otherBuild = nil
            isLoaded = true
            refreshSSHSetup()
            return true
        } catch ServiceError.otherBuild(let identity) {
            otherBuild = identity
            connectionProblem = nil
            return false
        } catch {
            connectionProblem = error
            otherBuild = nil
            return false
        }
    }

    public func reloadListing() async throws {
        let listing = try await service.library()
        let before = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let selectedBefore = selectedItem
        items = LibraryEntry.items(from: listing, templates: templates).map { item in
            var item = item
            if let listed = item.compaction, !followedCompactions.contains(listed.job) {
                followCompaction(listed.job, of: item.id)
            }
            item.compaction = compactions[item.id]
            item.network = guestNetworks[item.id]
            return item
        }
        for item in items {
            if let previous = before[item.id],
                previous.state != item.state || previous.installationPause != item.installationPause
            {
                thumbnailsShown[item.id] = nil
            }
            if windowsToShow.contains(item.id), item.canShowWindow, item.worker != nil {
                windowsToShow.remove(item.id)
                // Apart from the listing, which a worker slow to answer would hold up.
                Task { await showWindow(of: item) }
            } else if windowsToShow.contains(item.id), item.state.isOver {
                windowsToShow.remove(item.id)
            }
        }
        if let name = pendingSelection, let item = items.first(where: { $0.name == name }) {
            selection = item.id
            pendingSelection = nil
        }
        startCreatedMachines()
        let ids = Set(items.map(\.id))
        thumbnails = thumbnails.filter { ids.contains($0.key) }
        if let selection, !ids.contains(selection) {
            self.selection = nil
        } else if let selected = selectedItem, selected.state != selectedBefore?.state {
            refreshSelectedInfo()
        }
    }

    private func followEvents() async {
        while !Task.isCancelled {
            do {
                let events = try await service.events(after: lastSequence, of: nil, waiting: timing.eventWait)
                guard !Task.isCancelled else { return }
                if let last = events.last?.sequence {
                    lastSequence = last
                }
                // A daemon that restarted numbers its events from 1 again.
                guard try await service.status().startedAt == status?.startedAt else { return }
                noteNetworks(in: events)
                if !events.isEmpty {
                    try await reloadListing()
                }
                // An event can change the detail and not the listing, as the agent does when it connects after boot.
                if let selection, events.contains(where: { $0.machine == selection }) {
                    refreshSelectedInfo()
                }
            } catch {
                return
            }
        }
    }

    // A run's check holds until the machine starts again or stops.
    private func noteNetworks(in events: [VirtualMachineEvent]) {
        for event in events {
            switch event.kind {
            case .networkChanged(let network):
                guestNetworks[event.machine] = network
            case .state(let state, _) where state == .starting || state.isFinal:
                guestNetworks[event.machine] = nil
            default:
                break
            }
        }
    }

    // While a creation runs, its progress is asked for every `creationPoll`.
    private func pollCreations() async {
        while !Task.isCancelled {
            if items.contains(where: \.canCancel) {
                try? await reloadListing()
            }
            try? await Task.sleep(for: timing.creationPoll)
        }
    }

    private func pollWhileActive() async {
        while !Task.isCancelled {
            if isActive {
                await refreshThumbnails()
                if selectedItem?.state == .running {
                    refreshSelectedInfo()
                }
            }
            try? await Task.sleep(for: timing.thumbnailPoll)
        }
    }

    // A newer request replaces an older one, whose answer could show the guest as it was. An answer that does not
    // come keeps what shows.
    private func refreshSelectedInfo() {
        infoRequest?.cancel()
        guard let item = selectedItem, !item.isCreation else { return }
        infoRequest = Task {
            guard let info = await info(of: item), !Task.isCancelled else { return }
            selectedInfo = info
            let networks = ssh.macNetworks()
            selectedSSHAddress = info.agent?.guest.flatMap {
                SSHRoute.candidates($0.addresses, subnets: networks.subnets, macAddresses: networks.addresses).first
            }
        }
    }

    // A live screen's every time; a stopped machine's once, from its bundle.
    public func refreshThumbnails() async {
        for item in items where item.hasDisplay {
            if !item.showsLiveScreen, thumbnailsShown[item.id] == item.state { continue }
            guard let thumbnail = try? await service.thumbnail(of: item.id) else { continue }
            thumbnails[item.id] = thumbnail
            thumbnailsShown[item.id] = item.state
        }
    }

    // MARK: - Actions

    public func start(_ item: LibraryEntry) async {
        await start(item, options: StartOptions())
    }

    // A start that waits in line opens its window in the background, when its turn comes (ADR-0074, ADR-0104).
    private func start(_ item: LibraryEntry, options: StartOptions) async {
        guard item.canStart else { return }
        do {
            let status = try await service.startMachine(named: item.name, options: options)
            if item.hasDisplay, status.macOSWait == nil {
                windowsToShow.insert(item.id)
            }
            try await reloadListing()
        } catch {
            fail(.start, item, error)
        }
    }

    // Cancel Start: a stop takes a waiting start out of the line.
    public func cancelStart(_ item: LibraryEntry) async {
        guard item.canCancelStart else { return }
        do {
            try await service.stop(item.id)
            try await reloadListing()
        } catch {
            fail(.start, item, error)
        }
    }

    // Start From Disk…, confirmed first: the saved memory goes, then the machine boots from its disk.
    private func startFromDisk(_ item: LibraryEntry) async {
        do {
            _ = try await service.stop(item.id, force: false, workspace: .take, discardingMemory: true)
            try await reloadListing()
        } catch {
            return fail(.start, item, error)
        }
        guard let stopped = self.item(item.id) else { return }
        await start(stopped, options: StartOptions())
    }

    // What the library does for a failure's action; a page to open comes back for the view, which confirms a
    // destructive action before it asks (ADR-0104).
    public func perform(_ action: RecoveryAction, for failure: Failure? = nil) async -> URL? {
        let item = action.machineName.flatMap { name in items.first { $0.name == name } }
        switch action {
        case .start(_, let withoutNetwork, let queue):
            if let item {
                await start(item, options: StartOptions(withoutNetwork: withoutNetwork, queue: queue))
            }
        case .startFromDisk:
            if let item { await startFromDisk(item) }
        case .resumeCreation(_, let file):
            guard let item else { return nil }
            if file != nil, item.needsInstallationFile {
                selection = item.id
                fileRequest = item.id
            } else {
                await resume(item)
            }
        case .delete:
            if let item { await delete(item) }
        case .renewHostKey:
            if let item, let app = failure?.sshApp {
                await connect(item, in: app, renewingHostKey: true)
            }
        case .openPage(let link):
            return link.url
        case .shutDown, .signIn, .setPassword, .snapshotWithoutMemory, .pushWorkspace, .listImages, .openLoginItems,
            .captureScreen:
            break
        }
        return nil
    }

    // A creation whose resume needs a file asks its detail for the open panel.
    public private(set) var fileRequest: VirtualMachineID?

    public func fileRequestTaken() {
        fileRequest = nil
    }

    // The guest is asked to shut down, and the machine is stopped after 30 seconds, unless Windows works on its
    // shutdown (ADR-0060).
    public func shutDown(_ item: LibraryEntry) async {
        guard item.canShutDown else { return }
        do {
            try await service.stop(item.id)
            try await reloadListing()
        } catch {
            fail(.shutDown, item, error)
        }
    }

    // A machine that shuts down is turned off at once, as a power cut.
    public func forceStop(_ item: LibraryEntry) async {
        guard item.canForceStop else { return }
        do {
            try await service.stop(item.id, force: true)
            try await reloadListing()
        } catch {
            fail(.forceStop, item, error)
        }
    }

    // Only while OSMates is the app in use: a window never takes the focus from another app. osmatesd tells the worker
    // first, so that its window takes the keys when it becomes active; one it does not reach waits for a click
    // (ADR-0074).
    public func showWindow(of item: LibraryEntry) async {
        guard isAppActive, item.canShowWindow, let worker = item.worker else { return }
        try? await service.showWindow(of: item.id)
        windowRequest = WindowRequest(machine: item.id, worker: worker)
    }

    public func windowShown() {
        windowRequest = nil
    }

    // A notification's subject: the machine or creation selected, and the window of one that runs (ADR-0110 point
    // 11), through the path a start from here takes (ADR-0074).
    public func reveal(_ id: VirtualMachineID) async {
        guard let item = item(id) else { return }
        selection = id
        if item.canShowWindow {
            await showWindow(of: item)
        }
    }

    // A notification's action waits for the library, which a hidden launch may not have loaded: it loads it then.
    public func waitUntilLoaded(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !isLoaded, ContinuousClock.now < deadline, !Task.isCancelled {
            if await load() { break }
            try? await Task.sleep(for: timing.retry)
        }
        return isLoaded
    }

    public func performPrimaryAction(on item: LibraryEntry) async {
        switch item.primaryAction {
        case .showWindow: await showWindow(of: item)
        case .start: await start(item)
        case .openTerminal: await openSSH(item, in: .terminal)
        case nil: break
        }
    }

    // Permanent, as `vm delete` is: the machine's disk, snapshots and password, or a creation and what it made.
    public func delete(_ item: LibraryEntry) async {
        guard item.canDelete else { return }
        do {
            try await service.deleteMachine(named: item.name)
            try await reloadListing()
        } catch {
            fail(.delete, item, error)
        }
    }

    // A download keeps what it fetched in the image cache; an installation is lost.
    public func cancel(_ item: LibraryEntry) async {
        guard case .creating(_, let job) = item.state else { return }
        do {
            if let job {
                try await jobs.cancelJob(job)
            } else {
                try await service.deleteMachine(named: item.name)
            }
            try await reloadListing()
        } catch {
            fail(.cancel, item, error)
        }
    }

    public func resume(_ item: LibraryEntry, media: HandedFile? = nil) async {
        guard item.canResume else { return }
        do {
            follow(try await jobs.startJob(.resumeCreation(item.name), media: media), .resume)
            try await reloadListing()
        } catch {
            fail(.resume, item, error)
        }
    }

    // The agent that drives the machine, as `osmates vm control` does. Take Control then shows the machine's window,
    // as Show Window does (ADR-0085).
    public func takeControl(of item: LibraryEntry) async {
        guard item.canTakeControl, await controlAgent(.pause, of: item) else { return }
        await showWindow(of: item)
    }

    public func resumeAgent(of item: LibraryEntry) async {
        guard item.canResumeAgent else { return }
        await controlAgent(.resume, of: item)
    }

    public func endAgentSession(of item: LibraryEntry) async {
        guard item.canEndAgentSession else { return }
        await controlAgent(.end, of: item)
    }

    @discardableResult
    private func controlAgent(_ change: PersonControl, of item: LibraryEntry) async -> Bool {
        do {
            _ = try await service.control(change, of: item.id.description)
            try await reloadListing()
            refreshSelectedInfo()
            return true
        } catch {
            fail(.controlAgent, item, error)
            return false
        }
    }

    // Ends the agent's session and returns the machine's disks to the snapshot it began with.
    public func undoAgentSession(of item: LibraryEntry) async {
        do {
            _ = try await service.undoAgentSession(of: item.id.description)
            try await reloadListing()
            refreshSelectedInfo()
        } catch {
            fail(.undoAgentSession, item, error)
        }
    }

    // What osmatesd and the guest agent know of a machine now: its addresses, its agent, its snapshots.
    public func info(of item: LibraryEntry) async -> MachineInfo? {
        try? await service.info(of: item.id.description)
    }

    // MARK: - Compaction (ADR-0053)

    // The room is what osmatesd checks before it starts; its clones are the library's machines made from it.
    public func compactionPlan(for item: LibraryEntry) async -> CompactionPlan? {
        guard let info = await info(of: item), let disk = info.disk else { return nil }
        let hasClones = items.contains { $0.configuration?.origin?.machine == item.id }
        return CompactionPlan(
            neededSpace: disk.layout?.spaceToCompact,
            keptByCopies: info.snapshots.isEmpty && !hasClones ? nil : disk.allocated,
            littleRoomLeft: disk.compactionMayStayFragmented ? disk.roomAfterCompaction : nil)
    }

    // The job runs in osmatesd, which refuses to start, clone, snapshot, revert or delete the machine meanwhile.
    public func compact(_ item: LibraryEntry) async {
        guard item.canCompact else { return }
        do {
            let job = try await jobs.startJob(.compactDisk(machine: item.name), media: nil)
            compactionsStartedHere.insert(job.id)
            followCompaction(job.id, of: item.id)
        } catch {
            fail(.compact, item, error)
        }
    }

    public func cancelCompaction(_ item: LibraryEntry) async {
        guard let compaction = compactions[item.id] else { return }
        do {
            try await jobs.cancelJob(compaction.job)
        } catch {
            fail(.compact, item, error)
        }
    }

    // Whoever started it: osmates vm compact, or this app before it was opened again.
    private func followCompaction(_ job: JobID, of id: VirtualMachineID) {
        followedCompactions.insert(job)
        setCompaction(LibraryEntry.Compaction(job: job), of: id)
        Task {
            var status: JobStatus?
            while status?.state.isFinal != true {
                guard let current = try? await jobs.job(job, waiting: timing.creationPoll) else { break }
                status = current
                if let fraction = current.progress?.fraction, !current.state.isFinal {
                    setCompaction(LibraryEntry.Compaction(job: job, fraction: fraction), of: id)
                }
            }
            if compactions[id]?.job == job {
                setCompaction(nil, of: id)
            }
            if compactionsStartedHere.remove(job) != nil, let status, status.state == .failed,
                let failure = status.failure
            {
                report(.compact, machine: status.machine, error: failure)
            }
            if selection == id {
                refreshSelectedInfo()
            }
        }
    }

    private func setCompaction(_ compaction: LibraryEntry.Compaction?, of id: VirtualMachineID) {
        compactions[id] = compaction
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].compaction = compaction
        }
    }

    // MARK: - The welcome's first machine (ADR-0106)

    // Starts the machine once its creation joins the library stopped, while this app runs.
    public func startWhenCreated(_ name: String) {
        startsOnceCreated[name] = startsOnceCreated[name] ?? false
    }

    public func startsWhenCreated(_ name: String) -> Bool {
        startsOnceCreated[name] != nil
    }

    public func startsItself(_ id: VirtualMachineID, named name: String) -> Bool {
        startsWhenCreated(name) || startedOnceCreated.contains(id)
    }

    // Once: a creation that failed, was interrupted or went, and a machine the person started or deleted first, are
    // forgotten.
    private func startCreatedMachines() {
        for (name, listed) in startsOnceCreated {
            guard let item = items.first(where: { $0.name == name }) else {
                if listed { startsOnceCreated[name] = nil }
                continue
            }
            if item.isCreation {
                startsOnceCreated[name] = item.canResume ? nil : true
                continue
            }
            startsOnceCreated[name] = nil
            if item.state == .stopped, item.canStart {
                startedOnceCreated.insert(item.id)
                // Its own task: the start reloads the listing that called this.
                Task { await start(item) }
            }
        }
    }

    // Selects a creation the creator started, once it is listed.
    public func creationStarted(_ job: JobStatus) async {
        pendingSelection = job.machine
        follow(job, .create)
        try? await reloadListing()
    }

    // A creation's job is followed until its creation runs: osmatesd can refuse it before, for its name or the space
    // it needs, and then lists nothing that would say so.
    private func follow(_ job: JobStatus, _ action: Action) {
        Task {
            while true {
                guard let status = try? await jobs.job(job.id, waiting: timing.creationPoll) else { return }
                if items.contains(where: { $0.state.job == job.id }) { return }
                guard status.state.isFinal else { continue }
                if let failure = status.failure {
                    report(action, machine: job.machine, error: failure)
                }
                if status.state != .succeeded {
                    if pendingSelection == job.machine {
                        pendingSelection = nil
                    }
                    startsOnceCreated[job.machine] = nil
                }
                return
            }
        }
    }

    // The creator's model, with this model's ports and what osmatesd said of the Mac; nil until osmatesd answers.
    public func makeCreator(defaultUser: String, availableKeys: [String]) -> MachineCreatorModel? {
        guard let host = status?.host else { return nil }
        return MachineCreatorModel(
            service: service, jobs: jobs, templates: templates, host: host, takenNames: takenNames,
            defaultUser: defaultUser, availableKeys: availableKeys)
    }

    public func report(_ action: Action, machine: String?, error: any Error) {
        failure = Failure(action: action, machine: machine, error: error)
    }

    // MARK: - SSH (ADR-0056)

    public var isSSHConfigured: Bool { [.installed, .installedByHand].contains(sshIncludeStatus) }
    public var sshMakesConfigFile: Bool { sshIncludeStatus == .noFile }
    public var sshIncludeLines: String { sshMakesConfigFile ? ssh.createdLines : ssh.includeLines }
    public var sshBackup: String { ssh.backup }

    // The include may change outside OSMates, and so may the person's ssh configuration, which osmatesd reads again
    // for each listing.
    public func refreshSSH() async {
        refreshSSHSetup()
        if isLoaded {
            try? await reloadListing()
        }
    }

    private func refreshSSHSetup() {
        sshIncludeStatus = ssh.includeStatus()
        hasVSCode = ssh.vsCodeAvailable()
    }

    public func setSSHConfigured(_ configured: Bool) async {
        do {
            try configured ? ssh.install() : ssh.uninstall()
            sshSettingsFailure = nil
        } catch {
            sshSettingsFailure = error
        }
        await refreshSSH()
    }

    public func sshHostName(of item: LibraryEntry) -> String {
        item.ssh?.hostName ?? SSHHostNames.qualified(item.name)
    }

    // The library's machines that ssh reaches as `<name>.osmates` only.
    public var sshQualifiedOnly: [SSHNames] {
        items.filter { $0.isInLibrary && !$0.isCreation }.compactMap(\.ssh).filter { $0.withheld != nil }
    }

    public func sshCommand(of item: LibraryEntry) -> String {
        isSSHConfigured ? "ssh \(sshHostName(of: item))" : "\(ssh.command) ssh \(item.name)"
    }

    public func sshAddress(of item: LibraryEntry) -> IPv4Address? {
        selectedInfo?.status.id == item.id ? selectedSSHAddress : nil
    }

    // osmatesd authorizes the key and checks the host key first, so problems show before the app opens.
    public func openSSH(_ item: LibraryEntry, in app: SSHApp) async {
        guard item.canOpenSSH, pendingSSH == nil else { return }
        refreshSSHSetup()
        if app == .vsCode, !isSSHConfigured {
            sshSetupRequest = SSHSetupRequest(machine: item.id, app: .vsCode)
            return
        }
        await connect(item, in: app, renewingHostKey: false)
    }

    public func requestSSHSetup() {
        refreshSSHSetup()
        sshSetupRequest = SSHSetupRequest()
    }

    public func confirmSSHSetup() async {
        guard let request = sshSetupRequest else { return }
        sshSetupRequest = nil
        let machine = request.machine.flatMap { self.item($0) }
        do {
            try ssh.install()
        } catch {
            report(.sshSetup, machine: machine?.name, error: error)
        }
        await refreshSSH()
        if isSSHConfigured, let machine, let app = request.app {
            await connect(machine, in: app, renewingHostKey: false)
        }
    }

    public func cancelSSHSetup() {
        sshSetupRequest = nil
    }

    private func connect(_ item: LibraryEntry, in app: SSHApp, renewingHostKey: Bool) async {
        pendingSSH = item.id
        defer { pendingSSH = nil }
        do {
            let endpoint = try await service.sshEndpoint(of: item.name, user: nil, renewHostKey: renewingHostKey)
            switch app {
            case .terminal: try ssh.openTerminal(endpoint.name)
            case .vsCode: try await ssh.openVSCode(endpoint.hostName, endpoint.home)
            }
        } catch let error as ServiceError where error.explanation.actions.contains(.renewHostKey(machine: item.name)) {
            failure = Failure(action: .renewHostKey, machine: item.name, error: error, sshApp: app)
        } catch {
            report(.ssh, machine: item.name, error: error)
        }
    }

    private func fail(_ action: Action, _ item: LibraryEntry, _ error: any Error) {
        report(action, machine: item.name, error: error)
    }
}

extension LibraryEntry.State {
    // A machine that stopped, failed or stayed suspended, or a creation that was interrupted, no longer runs toward a
    // window.
    var isOver: Bool {
        switch self {
        case .stopped, .failed, .suspended, .interrupted: true
        default: false
        }
    }

    // The job of a creation that runs.
    var job: JobID? {
        if case .creating(_, let job) = self { job } else { nil }
    }
}
