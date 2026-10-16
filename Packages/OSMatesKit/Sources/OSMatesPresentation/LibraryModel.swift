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
        case start, shutDown, delete, cancel, resume, create, compact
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

    // A request that failed, with the error osmatesd or the connection gave, which the app words.
    public struct Failure: Identifiable, Sendable {
        public let id = UUID()
        public var action: Action
        public var machine: String?
        public var error: any Error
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
    public private(set) var windowRequest: WindowRequest?
    public var failure: Failure?
    public var searchText = ""
    public var selection: VirtualMachineID? {
        didSet {
            guard selection != oldValue else { return }
            selectedInfo = nil
            refreshSelectedInfo()
        }
    }
    // What osmatesd and the guest agent know of the selected machine: its addresses, agent and snapshots. Asked for
    // again when its state changes or an event names it, and while it runs with the thumbnails, since no event says
    // that the guest got an address.
    public private(set) var selectedInfo: MachineInfo?
    // While the window is active, thumbnails of running machines are asked for.
    public var isActive = false

    private let service: any VirtualMachineService
    private let jobs: any JobService
    private let reconnections: AsyncStream<Void>
    private let timing: Timing
    private var session: Task<Void, Never>?
    private var lastSequence: UInt64?
    // Machines started from here, whose window shows once they run.
    private var windowsToShow: Set<VirtualMachineID> = []
    // A creation started from here, selected once it is listed.
    private var pendingSelection: String?
    private var thumbnailsShown: [VirtualMachineID: LibraryEntry.State] = [:]
    private var infoRequest: Task<Void, Never>?
    // Compactions the listing named or that started from here, with their progress, while their jobs run. Each job is
    // followed once, and the failure of one started here is reported.
    private var compactions: [VirtualMachineID: LibraryEntry.Compaction] = [:]
    private var followedCompactions: Set<JobID> = []
    private var compactionsStartedHere: Set<JobID> = []

    // `reconnections` yields when the connection to osmatesd ended, as `DaemonConnection.interruptions` does.
    public init(
        service: any VirtualMachineService, jobs: any JobService, reconnections: AsyncStream<Void>,
        timing: Timing = Timing()
    ) {
        self.service = service
        self.jobs = jobs
        self.reconnections = reconnections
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
            try? await Task.sleep(for: timing.retry)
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
            try await reloadListing()
            connectionProblem = nil
            isLoaded = true
            return true
        } catch {
            connectionProblem = error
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
            return item
        }
        for item in items {
            if let previous = before[item.id],
                previous.state != item.state || previous.installationPause != item.installationPause
            {
                thumbnailsShown[item.id] = nil
            }
            if windowsToShow.contains(item.id), item.canShowWindow, let worker = item.worker {
                windowsToShow.remove(item.id)
                windowRequest = WindowRequest(machine: item.id, worker: worker)
            } else if windowsToShow.contains(item.id), item.state.isOver {
                windowsToShow.remove(item.id)
            }
        }
        if let name = pendingSelection, let item = items.first(where: { $0.name == name }) {
            selection = item.id
            pendingSelection = nil
        }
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
        guard item.canStart else { return }
        do {
            _ = try await service.startMachine(named: item.name)
            if item.hasDisplay {
                windowsToShow.insert(item.id)
            }
            try await reloadListing()
        } catch {
            fail(.start, item, error)
        }
    }

    // The guest is asked to shut down, and the machine is stopped after 30 seconds.
    public func shutDown(_ item: LibraryEntry) async {
        guard item.canShutDown else { return }
        do {
            try await service.stop(item.id)
            try await reloadListing()
        } catch {
            fail(.shutDown, item, error)
        }
    }

    public func showWindow(of item: LibraryEntry) {
        guard item.canShowWindow, let worker = item.worker else { return }
        windowRequest = WindowRequest(machine: item.id, worker: worker)
    }

    public func windowShown() {
        windowRequest = nil
    }

    public func performPrimaryAction(on item: LibraryEntry) async {
        switch item.primaryAction {
        case .showWindow: showWindow(of: item)
        case .start: await start(item)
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
                if status.state != .succeeded, pendingSelection == job.machine {
                    pendingSelection = nil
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

    private func fail(_ action: Action, _ item: LibraryEntry, _ error: any Error) {
        report(action, machine: item.name, error: error)
    }
}

extension LibraryEntry.State {
    // A machine that stopped or failed, or a creation that was interrupted, no longer runs toward a window.
    var isOver: Bool {
        switch self {
        case .stopped, .failed, .interrupted: true
        default: false
        }
    }

    // The job of a creation that runs.
    var job: JobID? {
        if case .creating(_, let job) = self { job } else { nil }
    }
}
