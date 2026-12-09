import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The library's model: osmatesd's machines and creations, kept current by its events for the app's life, with their
// thumbnails and the actions the window and the menu bar extra offer (ADR-0047, ADR-0111). One per app.
@MainActor
@Observable
public final class LibraryModel {
    public struct Timing: Sendable {
        // How long one request for events waits (ADR-0035), how often creations are asked for, how often thumbnails
        // and the selected machine's guest are while the window is active, how long a session that could not load
        // waits before it tries again, and how long a window the person asked for while macOS kept OSMates back waits
        // for their click (ADR-0111).
        public var eventWait: Duration
        public var creationPoll: Duration
        public var thumbnailPoll: Duration
        public var retry: Duration
        public var personWindowWait: Duration

        public init(
            eventWait: Duration = .seconds(30), creationPoll: Duration = .seconds(1),
            thumbnailPoll: Duration = .seconds(5), retry: Duration = .seconds(2),
            personWindowWait: Duration = .seconds(30)
        ) {
            self.eventWait = eventWait
            self.creationPoll = creationPoll
            self.thumbnailPoll = thumbnailPoll
            self.retry = retry
            self.personWindowWait = personWindowWait
        }
    }

    // What the app says of itself: whether it is the active app, how it brings a worker's window forward, and its
    // Dock icon's bounce. A window comes forward only while OSMates is active (ADR-0074 point 8, ADR-0111).
    public struct AppActivation {
        public var isActive: @MainActor () -> Bool
        public var bringForward: @MainActor (WindowRequest) -> Void
        public var askForAttention: @MainActor () -> Void

        public init(
            isActive: @escaping @MainActor () -> Bool = { false },
            bringForward: @escaping @MainActor (WindowRequest) -> Void = { _ in },
            askForAttention: @escaping @MainActor () -> Void = {}
        ) {
            self.isActive = isActive
            self.bringForward = bringForward
            self.askForAttention = askForAttention
        }
    }

    public enum Action: Hashable, Sendable {
        case start, shutDown, forceStop, delete, cancel, resume, create, compact
        // Moving a machine to another volume, and opening a bundle from Finder (ADR-0159).
        case move, open
        // A disk written into a file of the person's (ADR-0147 point 8).
        case export
        // Stop, then start: what applies an allowlist chosen while the machine ran (ADR-0086).
        case restart
        // The person's pause and its resume, and a suspend (ADR-0111).
        case pause, resumeMachine, suspend
        // Pausing, resuming or ending an agent's session, and undoing it (ADR-0077).
        case controlAgent, undoAgentSession
        // Reaching a machine with ssh, and a host key that changed, which the person may accept (ADR-0056).
        case ssh, renewHostKey
        // Inserting, changing or ejecting a disc (ADR-0152).
        case disc
        // Showing a machine's window that osmatesd could not have its worker show.
        case showWindow
        // A machine made a template, and a template made a machine again (ADR-0161).
        case makeTemplate, removeTemplate
        // A new name from the sidebar (ADR-0235).
        case rename
        // What a machine reaches cut, a part that stayed on said with why (ADR-0243).
        case isolate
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
    public var failure: Failure?
    // The detail and the menus never act on a machine the search hides (ADR-0155).
    public var searchText = "" {
        didSet {
            if searchText != oldValue {
                dropHiddenSelection()
            }
        }
    }
    // The search matches a row's words as the app shows them.
    @ObservationIgnored public var rowWords = RowWords()
    public var selection: VirtualMachineID? {
        didSet {
            guard selection != oldValue else { return }
            if let selection {
                destination = nil
                if let item = item(selection), !shows(item) {
                    searchText = ""
                }
            }
            selectedInfo = nil
            selectedInfoIsStale = false
            selectedSSHAddress = nil
            droppedFileRefusals = [:]
            refreshSelectedInfo()
        }
    }
    // The sidebar's selection while no machine is selected.
    public var destination: SidebarItem?
    // What osmatesd and the guest agent know of the selected machine: its addresses, agent and snapshots. Asked for
    // while the window shows, again when its state changes or an event names it, and while it runs with the
    // thumbnails, since no event says that the guest got an address. The poll keeps the space the others counted
    // (ADR-0124).
    public private(set) var selectedInfo: MachineInfo?
    // osmatesd did not answer the last time it was asked, so what shows of the selected machine may be out of date.
    public private(set) var selectedInfoIsStale = false
    // While the library's scene is active, thumbnails of running machines are asked for. The scene stays active while
    // another app is in use.
    public var isActive = false
    // The library window shows; the model follows osmatesd without it (ADR-0111).
    public var isShown = false {
        didSet {
            if isShown, !oldValue {
                refreshSelectedInfo()
            }
        }
    }

    // OSMates is the active app and the library shows, not minimized: a question and the update's call to finish
    // show as the library's sheets (ADR-0111 point 5).
    public var isInFront: Bool { activation.isActive() && isShown && isActive }
    public private(set) var sshIncludeStatus = SSHSetup.IncludeStatus.notInstalled
    public private(set) var hasVSCode = false
    // Why the include could not be added or removed, for Settings.
    public private(set) var sshSettingsFailure: (any Error)?
    // Why osmatesd did not change the backup setting, for Settings (ADR-0124).
    public private(set) var backupsFailure: (any Error)?
    // A move of the image cache while its job runs, from here or elsewhere, and why the last one started here failed
    // (ADR-0068).
    public private(set) var imageCacheMove: LibraryEntry.Export?
    public private(set) var imageCacheFailure: (any Error)?
    // The machine a terminal or VS Code is being opened for, while osmatesd sets ssh up.
    public private(set) var pendingSSH: VirtualMachineID?
    // The address ssh dials first for the selected machine, from its guest's and the Mac's networks.
    public private(set) var selectedSSHAddress: IPv4Address?

    private let service: any VirtualMachineService
    private let jobs: any JobService
    private let reconnections: AsyncStream<Void>
    private let ssh: SSHSetup
    private let timing: Timing
    private let activation: AppActivation
    private let hostLocale: (any HostLocaleSource)?
    private var following: Task<Void, Never>?
    private var session: Task<Void, Never>?
    private var lastSequence: UInt64?
    // The latest check of each running guest's network, from the machines' events (ADR-0078).
    private var guestNetworks: [VirtualMachineID: GuestNetwork] = [:]
    // Each running machine's microphone, from its events or one `info` at a load (ADR-0099, ADR-0111).
    private var microphones: [VirtualMachineID: MicrophoneState] = [:]
    private var microphonesAsked: Set<VirtualMachineID> = []
    // A window the person asked for while macOS kept OSMates back, until their click or the wait's end (ADR-0111).
    private var personWindow: (machine: VirtualMachineID, until: ContinuousClock.Instant)?
    // Machines started from here, and those osmatesd started once their creation ended, whose window shows once they
    // run (ADR-0233).
    private var windowsToShow: Set<VirtualMachineID> = []
    // Creations whose machine osmatesd starts with its window once they end, true once the machine joined; their
    // installers' own starts come before (ADR-0233).
    private var windowsWhenReady: [VirtualMachineID: Bool] = [:]
    // A creation started from here, selected once it is listed.
    private var pendingSelection: String?
    private let importSources: (any ImportSources)?
    // An import's source by its creation's name, kept by its identifier once the creation is listed (ADR-0117).
    private var pendingImportSources: [String: URL] = [:]
    // The welcome's machines by name, and those osmatesd started, whose window waits behind the welcome's page until
    // the person leaves it (ADR-0236).
    private var windowsAfterWelcome: Set<String> = []
    private var heldWindows: Set<VirtualMachineID> = []
    private var thumbnailsShown: [VirtualMachineID: LibraryEntry.State] = [:]
    private var infoRequest: Task<Void, Never>?
    // A request that counts the space is left to answer by the poll, which would replace it with one that does not.
    private var infoRequestCountsSpace = false
    // Compactions the listing named or that started from here, with their progress, while their jobs run. Each job is
    // followed once, and the failure of one started here is reported.
    private var compactions: [VirtualMachineID: LibraryEntry.Compaction] = [:]
    private var followedCompactions: Set<JobID> = []
    private var compactionsStartedHere: Set<JobID> = []
    // Moves to other volumes, followed as compactions are (ADR-0159).
    private var moves: [VirtualMachineID: LibraryEntry.Export] = [:]
    // Exports started here, with their progress, while their jobs run.
    private var exports: [VirtualMachineID: LibraryEntry.Export] = [:]
    private var followedMoves: Set<JobID> = []
    private var movesStartedHere: Set<JobID> = []
    // The volumes osmatesd lists, attached or not.
    public private(set) var volumes: [MachineVolume] = []
    // The machines whose disc changes from here now, and the check of a chosen file before it is sent (ADR-0152).
    public private(set) var discChanges: Set<VirtualMachineID> = []
    @ObservationIgnored private var listingsAsked = 0
    @ObservationIgnored private var listingShown = 0
    private let discChoice: @Sendable (URL) throws -> URL
    // The organization's images the creator offers, with the person's registry logins (ADR-0197).
    private let organizationImages: (any OrganizationImageService)?
    private let registryLogins: MachineCreatorModel.Logins?

    // `reconnections` yields when the connection to osmatesd ended, as `DaemonConnection.interruptions` does.
    public init(
        service: any VirtualMachineService, jobs: any JobService, reconnections: AsyncStream<Void>, ssh: SSHSetup,
        timing: Timing = Timing(), activation: AppActivation = AppActivation(),
        hostLocale: (any HostLocaleSource)? = nil,
        importSources: (any ImportSources)? = nil,
        discChoice: @escaping @Sendable (URL) throws -> URL = { $0 },
        organizationImages: (any OrganizationImageService)? = nil, registryLogins: MachineCreatorModel.Logins? = nil
    ) {
        self.discChoice = discChoice
        self.organizationImages = organizationImages
        self.registryLogins = registryLogins
        self.service = service
        self.jobs = jobs
        self.reconnections = reconnections
        self.ssh = ssh
        self.timing = timing
        self.activation = activation
        self.hostLocale = hostLocale
        self.importSources = importSources
    }

    public struct RowWords {
        public var status: (LibraryEntry) -> String
        public var system: (GuestOperatingSystem?) -> String?

        public init(
            status: @escaping (LibraryEntry) -> String = { "\($0.state)" },
            system: @escaping (GuestOperatingSystem?) -> String? = { $0?.rawValue }
        ) {
            self.status = status
            self.system = system
        }
    }

    public var visibleItems: [LibraryEntry] {
        items.filter(shows)
    }

    private func shows(_ item: LibraryEntry) -> Bool {
        item.matches(searchText, statusText: rowWords.status, systemText: rowWords.system)
    }

    private func dropHiddenSelection() {
        if let item = selectedItem, !shows(item) {
            selection = nil
        }
    }

    // While osmatesd does not answer, even after a load, the library offers nothing to do.
    public var isAvailable: Bool {
        status != nil && connectionProblem == nil
    }

    // The listing alone misses the selected machine's info and a disc change sent from here (ADR-0155).
    public func condition(of item: LibraryEntry) -> MachineCondition {
        var condition = MachineCondition(item, info: selectedInfo.flatMap { $0.status.id == item.id ? $0 : nil })
        condition.isChangingDisc = discChanges.contains(item.id)
        return condition
    }

    public func actions(of item: LibraryEntry) -> MachineActions {
        MachineActions(condition(of: item))
    }

    public var selectedItem: LibraryEntry? {
        selection.flatMap { id in items.first { $0.id == id } }
    }

    // Every name and host name of the library's machines and creations, as osmatesd holds them (ADR-0235 point 4).
    public var nameIndex: MachineNameIndex {
        MachineNameIndex(
            items.compactMap { item in
                guard let hostName = item.hostName else { return nil }
                return MachineNameIndex.Entry(
                    item.isCreation ? .creation(item.id) : .machine(item.id), name: item.name, hostName: hostName)
            })
    }

    // No machine and no creation.
    public var isEmpty: Bool { items.isEmpty }

    public func item(_ id: VirtualMachineID) -> LibraryEntry? {
        items.first { $0.id == id }
    }

    public enum OpenedBundle: Equatable, Sendable {
        case machine(VirtualMachineID)
        case copy
        case unknown
    }

    // A bundle opened in Finder before osmatesd answered may be the library's own, so it waits for the listing
    // (ADR-0159).
    public func opened(bundle url: URL) -> OpenedBundle {
        guard isLoaded else { return .unknown }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let entry = items.first { $0.bundle?.standardizedFileURL.resolvingSymlinksInPath().path == path }
        return entry.map { .machine($0.id) } ?? .copy
    }

    // MARK: - Following osmatesd

    // Once for the app's life, in a task the model owns: the caller's end does not end it (ADR-0111).
    @discardableResult
    public func follow() -> Task<Void, Never> {
        if let following { return following }
        let following = Task { await run() }
        self.following = following
        return following
    }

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
            microphones = [:]
            microphonesAsked = []
            noteNetworks(in: events)
            noteMicrophones(in: events)
            try await reloadListing()
            connectionProblem = nil
            otherBuild = nil
            isLoaded = true
            refreshSSHSetup()
            askMicrophones()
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

    // A listing read before a newer one or a confirmed change is stale and dropped.
    public func reloadListing() async throws {
        listingsAsked += 1
        let asked = listingsAsked
        let listing = try await service.library()
        guard asked > listingShown else { return }
        listingShown = asked
        let before = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let selectedBefore = selectedItem
        volumes = listing.volumes
        items = LibraryEntry.items(from: listing, templates: templates).map { item in
            var item = item
            if let listed = item.compaction, !followedCompactions.contains(listed.job) {
                followCompaction(listed.job, of: item.id)
            }
            item.compaction = compactions[item.id]
            if let listed = item.move, !followedMoves.contains(listed.job) {
                followMove(listed.job, of: item.id)
            }
            item.move = moves[item.id]
            item.export = exports[item.id]
            item.network = guestNetworks[item.id]
            item.microphone = microphones[item.id]
            return item
        }
        for item in items {
            if let previous = before[item.id],
                previous.state != item.state || previous.installationPause != item.installationPause
            {
                thumbnailsShown[item.id] = nil
            }
            if item.creation?.request.start?.opensWindow == true, item.hasDisplay, windowsWhenReady[item.id] == nil {
                windowsWhenReady[item.id] = false
            }
            if windowsToShow.contains(item.id), item.canShowWindow, item.worker != nil {
                windowsToShow.remove(item.id)
                // Apart from the listing, which a worker slow to answer would hold up.
                Task { await bringForward(item, reporting: false) }
            } else if windowsToShow.contains(item.id), item.state.isOver {
                windowsToShow.remove(item.id)
            }
        }
        if let name = pendingSelection, let item = items.first(where: { $0.name == name }) {
            selection = item.id
            pendingSelection = nil
        }
        keepImportSources()
        let ids = Set(items.map(\.id))
        thumbnails = thumbnails.filter { ids.contains($0.key) }
        if let selection, !ids.contains(selection) {
            self.selection = nil
        } else if let selected = selectedItem, selected.state != selectedBefore?.state {
            refreshSelectedInfo()
        }
        dropHiddenSelection()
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
                noteMicrophones(in: events)
                noteStartsWhenReady(in: events)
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

    // A machine osmatesd started once its creation ended comes forward as one started from here does (ADR-0233).
    private func noteStartsWhenReady(in events: [VirtualMachineEvent]) {
        for event in events where windowsWhenReady[event.machine] != nil {
            switch event.kind {
            case .created:
                windowsWhenReady[event.machine] = true
            case .state(.starting, _) where windowsWhenReady[event.machine] == true:
                windowsWhenReady[event.machine] = nil
                if windowsAfterWelcome.contains(event.name) {
                    heldWindows.insert(event.machine)
                } else {
                    windowsToShow.insert(event.machine)
                }
            case .notStartedWhenReady, .deleted:
                windowsWhenReady[event.machine] = nil
            default:
                break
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

    // A run's microphone holds until the machine starts again or stops.
    private func noteMicrophones(in events: [VirtualMachineEvent]) {
        for event in events {
            switch event.kind {
            case .microphone(let state):
                microphones[event.machine] = state
            case .state(let state, _) where state == .starting || state.isFinal:
                microphones[event.machine] = nil
                microphonesAsked.remove(event.machine)
            default:
                break
            }
        }
    }

    // osmatesd keeps the last 2,000 events of all machines, so a load may not see a microphone's: each running
    // machine whose microphone is on is asked once, in a task of its own, and each running machine with sound on
    // Virtualization.framework, whose run may record with the setting off (ADR-0144). Its events say the rest.
    private func askMicrophones() {
        for item in items where item.isUnderway && Self.mayRecord(item.configuration) {
            guard microphones[item.id] == nil, !microphonesAsked.contains(item.id) else { continue }
            microphonesAsked.insert(item.id)
            Task {
                guard let state = await info(of: item)?.sound?.microphone, microphones[item.id] == nil,
                    microphonesAsked.contains(item.id)
                else { return }
                microphones[item.id] = state
                if let index = items.firstIndex(where: { $0.id == item.id }) {
                    items[index].microphone = state
                }
            }
        }
    }

    private static func mayRecord(_ configuration: MachineDetails?) -> Bool {
        guard let configuration, configuration.takesSound else { return false }
        return configuration.sound?.microphone == true || configuration.engine == .virtualization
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
            if isShown, isActive {
                await refreshThumbnails()
                if selectedItem?.state == .running, !infoRequestCountsSpace {
                    refreshSelectedInfo(includingSpace: false)
                }
            }
            try? await Task.sleep(for: timing.thumbnailPoll)
        }
    }

    // A newer request replaces an older one, whose answer could show the guest as it was. An answer that does not
    // come keeps what shows.
    private func refreshSelectedInfo(includingSpace: Bool = true) {
        infoRequest?.cancel()
        infoRequestCountsSpace = false
        guard isShown, let item = selectedItem, !item.isCreation else { return }
        infoRequestCountsSpace = includingSpace
        infoRequest = Task {
            let answer = try? await service.info(of: item.id.description, includingSpace: includingSpace)
            guard !Task.isCancelled else { return }
            infoRequestCountsSpace = false
            selectedInfoIsStale = answer == nil
            guard var info = answer else { return }
            if !includingSpace, selectedInfo?.status.id == info.status.id {
                info.space = selectedInfo?.space
            }
            selectedInfo = info
            let networks = ssh.macNetworks()
            selectedSSHAddress = info.agent?.guest.flatMap {
                SSHRoute.candidates($0.addresses, subnets: networks.subnets, macAddresses: networks.addresses).first
            }
        }
    }

    // The Overview's Try Again, after osmatesd did not answer.
    public func refreshInfo() {
        refreshSelectedInfo()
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

    // Once without the virtio GPU, on Windows' basic display (ADR-0114).
    public func startWithBasicDisplay(_ item: LibraryEntry) async {
        guard item.canStartWithBasicDisplay else { return }
        await start(item, options: StartOptions(basicDisplay: true))
    }

    // Once in macOS Recovery (ADR-0237).
    public func startInRecovery(_ item: LibraryEntry) async {
        guard item.canStartInRecovery else { return }
        await start(item, options: StartOptions(inRecovery: true))
    }

    // A start that waits in line opens its window in the background, when its turn comes (ADR-0074, ADR-0104). By ID:
    // the listing may still have a name the machine gave up since.
    private func start(_ item: LibraryEntry, options: StartOptions) async {
        guard item.canStart else { return }
        do {
            let status = try await service.startMachine(named: item.id.description, options: options)
            if item.hasDisplay, status.startWait == nil {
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

    // Start From Disk…, confirmed first: the saved memory goes, then the machine boots from its disk, in macOS Recovery
    // when asked (ADR-0237).
    private func startFromDisk(_ item: LibraryEntry, inRecovery: Bool) async {
        do {
            _ = try await service.stop(item.id, force: false, workspace: .take, discardingMemory: true)
            try await reloadListing()
        } catch {
            return fail(.start, item, error)
        }
        guard let stopped = self.item(item.id) else { return }
        await start(stopped, options: StartOptions(inRecovery: inRecovery))
    }

    // What the library does for a failure's action; a page to open comes back for the view, which confirms a
    // destructive action before it asks (ADR-0104).
    public func perform(_ action: RecoveryAction, for failure: Failure? = nil) async -> URL? {
        await perform(action, on: action.machineName.flatMap { name in items.first { $0.name == name } }, failure)
    }

    // A notice's action, on the machine the notice is about whatever its name is now, and on none that took its name
    // since (ADR-0110 point 11).
    @discardableResult
    public func perform(_ action: RecoveryAction, onMachine id: VirtualMachineID) async -> URL? {
        await perform(action, on: item(id), nil)
    }

    private func perform(_ action: RecoveryAction, on item: LibraryEntry?, _ failure: Failure?) async -> URL? {
        switch action {
        case .start(_, let withoutNetwork, let queue):
            if let item {
                await start(item, options: StartOptions(withoutNetwork: withoutNetwork, queue: queue))
            }
        case .startFromDisk(_, let inRecovery):
            if let item { await startFromDisk(item, inRecovery: inRecovery) }
        case .resumeCreation(_, let file):
            guard let item else { return nil }
            if file != nil, item.neededFileKind == .machine {
                await resumeImport(item)
            } else if file != nil, item.needsInstallationFile {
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
        case .changeDiscAnyway(_, let change):
            if let item { await changeDisc(change, of: item) }
        // The view chooses the disc for Insert Disc….
        case .shutDown, .signIn, .setPassword, .snapshotWithoutMemory, .pushWorkspace, .listImages, .openLoginItems,
            .captureScreen, .insertDisc, .accountSettings, .updateFirmwareWithoutAgent, .revert, .compactDisk,
            .goAheadWhileRunning:
            break
        }
        return nil
    }

    // A creation whose resume needs a file asks its detail for the open panel.
    public private(set) var fileRequest: VirtualMachineID?
    // Until the creation resumes or another is selected.
    private var droppedFileRefusals: [VirtualMachineID: Explanation] = [:]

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

    // osmatesd's restart: the guest shuts down and the machine starts again with its window choice (ADR-0086).
    public func restart(_ item: LibraryEntry) async {
        guard item.canRestart else { return }
        do {
            _ = try await service.restartMachine(named: item.id.description)
            try await reloadListing()
        } catch {
            fail(.restart, item, error)
        }
    }

    // A part left on is reported as the isolation's failure (ADR-0243).
    public func isolate(_ item: LibraryEntry, network: IsolationNetwork) async -> IsolationReport? {
        do {
            let report = try await service.isolate(item.id.description, network: network)
            try await reloadListing()
            if !report.failed.isEmpty {
                fail(.isolate, item, IsolationLeftOn(report: report))
            }
            return report
        } catch {
            fail(.isolate, item, error)
            return nil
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
    // first, so that its window takes the keys when it becomes active. Its answer can take seconds, in which the person
    // may go to another app (ADR-0074, ADR-0111).
    public func showWindow(of item: LibraryEntry) async {
        await bringForward(item, reporting: true)
    }

    // The person's Show Window that osmatesd refused yields nothing: it is the library's alert on the machine, selected
    // in the library. A window started here still comes forward and waits for a click (ADR-0074 point 8).
    private func bringForward(_ item: LibraryEntry, reporting: Bool) async {
        guard activation.isActive(), item.canShowWindow, let worker = item.worker else { return }
        do {
            try await service.showWindow(of: item.id)
        } catch {
            if reporting {
                fail(.showWindow, item, error)
                selection = item.id
                return
            }
        }
        guard activation.isActive() else { return }
        activation.bringForward(WindowRequest(machine: item.id, worker: worker))
    }

    // The menu bar extra's Show Window and Take Control, once they asked macOS to make OSMates active: one macOS kept
    // back bounces the Dock icon and waits for the person's click, the newest request only (ADR-0111).
    public func showWindowForThePerson(of item: LibraryEntry) async {
        guard item.canShowWindow, item.worker != nil else { return }
        guard activation.isActive() else {
            personWindow = (item.id, .now + timing.personWindowWait)
            activation.askForAttention()
            return
        }
        personWindow = nil
        await showWindow(of: item)
    }

    public func appBecameActive() async {
        guard let kept = personWindow else { return }
        personWindow = nil
        guard ContinuousClock.now < kept.until, let item = item(kept.machine), item.canShowWindow else { return }
        await showWindow(of: item)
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

    // A row the sidebar keeps after the connection ended asks nothing.
    public func performPrimaryAction(on item: LibraryEntry) async {
        guard isAvailable else { return }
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
            try await service.deleteMachine(named: item.id.description)
            try await reloadListing()
        } catch {
            fail(.delete, item, error)
        }
    }

    // MARK: - Rename (ADR-0235)

    // The machine whose name the sidebar edits in place, and why the last name was refused, which keeps it editing.
    public var renaming: VirtualMachineID?
    public var renameRefusal: MachineNameRefusal?

    // Selects the row, whose title becomes the field.
    public func beginRenaming(_ item: LibraryEntry) {
        guard isAvailable, item.actions.allows(.rename) else { return }
        selection = item.id
        renameRefusal = nil
        renaming = item.id
    }

    public func cancelRenaming() {
        renaming = nil
        renameRefusal = nil
    }

    // Return, or a click elsewhere: the same name or an emptied field sends nothing, and a name the library refuses
    // keeps the field under an alert.
    public func rename(_ item: LibraryEntry, to text: String) async {
        guard renaming == item.id else { return }
        let name = MachineName.normalized(text)
        guard !name.isEmpty, name != item.name else { return cancelRenaming() }
        if let problem = MachineRequest.nameProblems(
            names: MachineNames(name: name, hostName: item.hostName ?? ""), hostNameGiven: false, template: nil,
            taken: nameIndex, besides: item.id
        ).first {
            renameRefusal = MachineNameRefusal(name: name, problem: problem)
            return
        }
        do {
            _ = try await service.change(.rename(name: name, hostName: nil), of: item.id.description)
            cancelRenaming()
            try await reloadListing()
        } catch ServiceError.machineExists(let taken) {
            renameRefusal = MachineNameRefusal(name: name, problem: MachineRequestProblem(.name, .nameTaken(taken)))
        } catch ServiceError.creationExists(let taken, _) {
            renameRefusal = MachineNameRefusal(
                name: name, problem: MachineRequestProblem(.name, .nameTakenByCreation(taken)))
        } catch ServiceError.invalidMachineName(let problem) {
            renameRefusal = MachineNameRefusal(name: name, problem: problem)
        } catch {
            cancelRenaming()
            fail(.rename, item, error)
        }
    }

    // MARK: - Templates (ADR-0161)

    public func makeTemplate(_ item: LibraryEntry) async {
        guard item.actions.allows(.makeTemplate) else { return }
        do {
            _ = try await service.makeTemplate(of: item.id.description)
            try await reloadListing()
        } catch {
            fail(.makeTemplate, item, error)
        }
    }

    public func removeTemplate(_ item: LibraryEntry) async {
        guard item.actions.allows(.removeTemplate) else { return }
        do {
            _ = try await service.removeTemplate(of: item.id.description)
            try await reloadListing()
        } catch {
            fail(.removeTemplate, item, error)
        }
    }

    // The creator's clone of a template, selected once listed, and started from here when the creator asked: a clone is
    // ready at once (ADR-0233).
    public func madeFromTemplate(_ machine: MachineDetails, starts: Bool = false) async {
        pendingSelection = machine.name
        try? await reloadListing()
        if starts, let item = item(machine.id) {
            await start(item)
        }
    }

    // The templates as the listing has them, which the creator offers beside the images.
    public var templateMachines: [TemplateMachine] {
        let configurations = items.compactMap { $0.isCreation ? nil : $0.configuration }
        return configurations.compactMap { TemplateMachine($0, among: configurations) }
    }

    private var templateSources: [VirtualMachineID: ImageSource] {
        let sources = items.compactMap { item -> (VirtualMachineID, ImageSource)? in
            guard !item.isCreation, let template = item.configuration, template.isTemplate,
                let source = template.source
            else { return nil }
            return (template.id, source)
        }
        return Dictionary(sources) { first, _ in first }
    }

    // A download keeps what it fetched in the image cache; an installation is lost.
    public func cancel(_ item: LibraryEntry) async {
        guard case .creating(_, let job) = item.state else { return }
        do {
            if let job {
                try await jobs.cancelJob(job)
            } else {
                try await service.deleteMachine(named: item.id.description)
            }
            try await reloadListing()
        } catch {
            fail(.cancel, item, error)
        }
    }

    public func resume(_ item: LibraryEntry, media: HandedSource? = nil) async {
        droppedFileRefusals[item.id] = nil
        guard item.canResume else { return }
        do {
            follow(try await jobs.startJob(.resumeCreation(item.id.description), media: media), .resume, of: item.name)
            try await reloadListing()
        } catch {
            fail(.resume, item, error)
        }
    }

    // A file dropped on a creation that waits for its file resumes it when it is of the kind its open panel takes;
    // another is refused on its detail, and no creator opens (ADR-0122).
    public func resume(_ item: LibraryEntry, dropped: OpenedFile) async {
        guard let kind = item.neededFileKind else { return }
        switch dropped.content {
        case .installationFile(let file, kind):
            await resume(item, media: HandedSource(file))
        case .machine(let source, let location) where kind == .machine:
            await resume(item, importedFrom: location, source: source)
        case .unreadable(let error):
            droppedFileRefusals[item.id] = nil
            fail(.resume, item, error)
        case .machine(let source, _):
            source.closeAll()
            droppedFileRefusals[item.id] = OpenedFileProblem.wrongKind(kind).explanation(file: dropped.name)
        case .installationFile, .otherKind:
            droppedFileRefusals[item.id] = OpenedFileProblem.wrongKind(kind).explanation(file: dropped.name)
        }
    }

    // An import resumes from where its source was kept while it opens, unless the import refused that source; else
    // its detail asks for the source in a panel (ADR-0117).
    public func resumeImport(_ item: LibraryEntry) async {
        guard item.canResume else { return }
        if item.creation?.fileRefusal == nil, let source = importSources?.reopen(item.id) {
            await resume(item, media: source)
        } else {
            selection = item.id
            fileRequest = item.id
        }
    }

    // The source the person chose again, kept in place of the one before.
    public func resume(_ item: LibraryEntry, importedFrom location: URL, source: HandedSource) async {
        importSources?.keep(location, for: item.id)
        await resume(item, media: source)
    }

    public func droppedFileRefusal(of item: LibraryEntry) -> Explanation? {
        item.needsInstallationFile ? droppedFileRefusals[item.id] : nil
    }

    // The agent that drives the machine, as `osmates vm control` does. Take Control then shows the machine's window,
    // as Show Window does (ADR-0085), also once the person clicks the Dock icon (ADR-0111).
    public func takeControl(of item: LibraryEntry) async {
        guard item.canTakeControl, await controlAgent(.pause, of: item) else { return }
        await showWindowForThePerson(of: item)
    }

    // The person's pause, its resume and a suspend, as the machine's window and `vm pause`, `vm resume` and
    // `vm suspend` do (ADR-0111).
    public func pause(_ item: LibraryEntry) async {
        guard item.canPause else { return }
        do {
            try await service.pause(item.id)
            try await reloadListing()
        } catch {
            fail(.pause, item, error)
        }
    }

    public func resumeMachine(_ item: LibraryEntry) async {
        guard item.canResumeMachine else { return }
        do {
            try await service.resume(item.id)
            try await reloadListing()
        } catch {
            fail(.resumeMachine, item, error)
        }
    }

    public func suspend(_ item: LibraryEntry) async {
        guard item.canSuspend else { return }
        do {
            _ = try await service.suspendMachine(named: item.id.description)
            try await reloadListing()
        } catch {
            fail(.suspend, item, error)
        }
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

    // A refusal for a newer session snapshot asks the person again, about that one (ADR-0077 point 10).
    public func undoAgentSession(
        of item: LibraryEntry, to snapshot: SnapshotRecord, info: MachineInfo?,
        confirming confirm: (SnapshotRecord, MachineInfo?) async -> Bool
    ) async {
        var (snapshot, info) = (snapshot, info)
        while await confirm(snapshot, info) {
            do {
                _ = try await service.undoAgentSession(of: item.id.description, expecting: snapshot.id)
                try await reloadListing()
                refreshSelectedInfo()
                return
            } catch let error as ServiceError where error.encodedCase == .sessionSnapshotChanged {
                refreshSelectedInfo()
                guard let latest = await self.info(of: item), let next = latest.sessionSnapshot, next.id != snapshot.id
                else {
                    fail(.undoAgentSession, item, error)
                    return
                }
                (snapshot, info) = (next, latest)
            } catch {
                fail(.undoAgentSession, item, error)
                return
            }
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
            let job = try await jobs.startJob(.compactDisk(machine: item.id.description), media: nil)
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

    // Whoever started it: osmates vm compact, or this app before it was opened again. While osmatesd does not answer,
    // the progress stays and the job is asked again for the result osmatesd keeps, which the listing does not carry; a
    // job osmatesd no longer knows ended with an osmatesd that restarted.
    private func followCompaction(_ job: JobID, of id: VirtualMachineID) {
        followedCompactions.insert(job)
        if compactions[id]?.job != job {
            setCompaction(LibraryEntry.Compaction(job: job), of: id)
        }
        Task {
            var status: JobStatus?
            while status?.state.isFinal != true {
                do {
                    let current = try await jobs.job(job, waiting: timing.creationPoll)
                    status = current
                    if let fraction = current.progress?.fraction, !current.state.isFinal {
                        setCompaction(LibraryEntry.Compaction(job: job, fraction: fraction), of: id)
                    }
                } catch ServiceError.noSuchJob {
                    status = nil
                    break
                } catch {
                    try? await Task.sleep(for: timing.retry)
                }
            }
            if compactions[id]?.job == job {
                setCompaction(nil, of: id)
            }
            if compactionsStartedHere.remove(job) != nil, let status, status.state == .failed,
                let failure = status.failure
            {
                report(.compact, machine: item(id)?.name ?? status.machine, error: failure)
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

    // MARK: - Moves (ADR-0159)

    // What a move of the machine copies, the bundle as du counts it; nil while osmatesd does not say.
    public func moveSize(of item: LibraryEntry) async -> UInt64? {
        try? await service.info(of: item.id.description, includingSpace: true).space?.bundle.allocated
    }

    // The job runs in osmatesd, which holds the machine until its copy is whole on the volume or gone.
    public func move(_ item: LibraryEntry, to volume: MachineVolume) async {
        guard item.canMove else { return }
        do {
            let job = try await jobs.startJob(
                .moveMachine(MachineMoveRequest(machine: item.name, volume: volume.id)), media: nil)
            movesStartedHere.insert(job.id)
            followMove(job.id, of: item.id)
        } catch {
            fail(.move, item, error)
        }
    }

    public func cancelMove(_ item: LibraryEntry) async {
        guard let move = moves[item.id] else { return }
        do {
            try await jobs.cancelJob(move.job)
        } catch {
            fail(.move, item, error)
        }
    }

    private func followMove(_ job: JobID, of id: VirtualMachineID) {
        followedMoves.insert(job)
        if moves[id]?.job != job {
            setMove(LibraryEntry.Export(job: job, message: ""), of: id)
        }
        Task {
            var status: JobStatus?
            while status?.state.isFinal != true {
                do {
                    let current = try await jobs.job(job, waiting: timing.creationPoll)
                    status = current
                    if let progress = current.progress, !current.state.isFinal {
                        setMove(
                            LibraryEntry.Export(
                                job: job, fraction: progress.fraction ?? 0, message: progress.message.description),
                            of: id)
                    }
                } catch ServiceError.noSuchJob {
                    status = nil
                    break
                } catch {
                    try? await Task.sleep(for: timing.retry)
                }
            }
            if moves[id]?.job == job {
                setMove(nil, of: id)
            }
            if movesStartedHere.remove(job) != nil, let status, status.state == .failed, let failure = status.failure {
                report(.move, machine: status.machine, error: failure)
            }
            try? await reloadListing()
            if selection == id {
                refreshSelectedInfo()
            }
        }
    }

    private func setMove(_ move: LibraryEntry.Export?, of id: VirtualMachineID) {
        moves[id] = move
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].move = move
        }
    }

    // MARK: - Exports (ADR-0147 point 8)

    // Into a file the app opened from the save panel, which osmatesd checks and empties. Returns whether the file holds
    // the disk: when it does not, the export failed, was cancelled or ended with osmatesd, and the app deletes a file
    // it made, as the command line does.
    @discardableResult
    public func exportDisk(_ item: LibraryEntry, as format: DiskExportFormat, disk: Int, into file: HandedFile) async
        -> Bool
    {
        let request = DiskExportRequest(machine: item.name, disk: disk, format: format)
        let job: JobStatus
        do {
            job = try await jobs.startJob(.exportDisk(request), media: HandedSource(file))
        } catch {
            try? file.handle.close()
            fail(.export, item, error)
            return false
        }
        // osmatesd holds its own descriptor now.
        try? file.handle.close()
        setExport(LibraryEntry.Export(job: job.id, message: ""), of: item.id)
        defer { setExport(nil, of: item.id) }
        var status = job
        while !status.state.isFinal {
            do {
                status = try await jobs.job(job.id, waiting: timing.creationPoll)
            } catch {
                // osmatesd ended, or no longer knows the job after a restart, which loses it.
                fail(.export, item, error)
                return false
            }
            if let progress = status.progress, !status.state.isFinal {
                setExport(
                    LibraryEntry.Export(
                        job: job.id, fraction: progress.fraction ?? 0, message: progress.message.description),
                    of: item.id)
            }
        }
        if status.state == .failed, let failure = status.failure {
            report(.export, machine: item.name, error: failure)
        }
        return status.state == .succeeded
    }

    // The machine may start while its disk exports: the job reads a clone of it.
    public func cancelExport(_ item: LibraryEntry) async {
        guard let export = exports[item.id] else { return }
        do {
            try await jobs.cancelJob(export.job)
        } catch {
            fail(.export, item, error)
        }
    }

    private func setExport(_ export: LibraryEntry.Export?, of id: VirtualMachineID) {
        exports[id] = export
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].export = export
        }
    }

    // MARK: - Creations the creator started (ADR-0236)

    // Why osmatesd refused a creation started here before it listed it, by name, as the welcome shows it.
    public private(set) var refusedCreations: [String: Explanation] = [:]
    // macOS's question whether OSMates may notify, which the app sets.
    @ObservationIgnored public var asksToNotify: (@MainActor () async -> Void)?

    // New Machine and the welcome hand their creations here: each is selected once listed unless another came first,
    // its job followed and an import's source kept. A Windows or macOS installation is long enough to be told of its
    // end (ADR-0110 point 12).
    public func handOff(_ job: JobStatus, from creator: MachineCreatorModel, selecting: Bool = true) async {
        if let system = creator.template?.system, system != .linux, let asksToNotify {
            Task { await asksToNotify() }
        }
        await creationStarted(
            job, importedFrom: creator.isImport ? creator.importLocation : nil, selecting: selecting)
    }

    // A creation the welcome made: a window osmatesd's start opens stays behind the welcome's page, and comes forward
    // once the welcome ends (ADR-0236).
    public func holdWindowUntilTheWelcomeEnds(_ name: String) {
        windowsAfterWelcome.insert(name)
    }

    // The welcome's end: a held machine that runs comes forward now, one still creating or waiting for a place once it
    // runs.
    public func welcomeEnded() async {
        windowsAfterWelcome = []
        guard !heldWindows.isEmpty else { return }
        windowsToShow.formUnion(heldWindows)
        heldWindows = []
        try? await reloadListing()
    }

    // Selects a creation the creator started, once it is listed, and keeps an import's source for its resume.
    public func creationStarted(_ job: JobStatus, importedFrom location: URL? = nil, selecting: Bool = true) async {
        refusedCreations[job.machine] = nil
        if selecting {
            pendingSelection = job.machine
        }
        pendingImportSources[job.machine] = location
        follow(job, .create, of: job.machine)
        try? await reloadListing()
    }

    // A creation's source once it is listed, by its identifier; a creation that is gone forgets its own (ADR-0117).
    private func keepImportSources() {
        guard let importSources else { return }
        for (name, location) in pendingImportSources {
            guard let item = items.first(where: { $0.name == name && $0.isCreation }) else { continue }
            importSources.keep(location, for: item.id)
            pendingImportSources[name] = nil
        }
        importSources.forget(besides: Set(items.filter(\.isCreation).map(\.id)))
    }

    // A creation's job is followed until its creation runs: osmatesd can refuse it before, for its name or the space
    // it needs, and then lists nothing that would say so.
    private func follow(_ job: JobStatus, _ action: Action, of name: String) {
        Task {
            while true {
                guard let status = try? await jobs.job(job.id, waiting: timing.creationPoll) else { return }
                if items.contains(where: { $0.state.job == job.id }) { return }
                guard status.state.isFinal else { continue }
                if let failure = status.failure {
                    report(action, machine: name, error: failure)
                    if action == .create {
                        refusedCreations[name] = Explanation(failure)
                    }
                }
                if status.state != .succeeded {
                    if pendingSelection == name {
                        pendingSelection = nil
                    }
                    pendingImportSources[name] = nil
                }
                return
            }
        }
    }

    // The creator's model, with this model's ports and what osmatesd said of the Mac; nil until osmatesd answers.
    public func makeCreator(defaultUser: String, availableKeys: [String]) -> MachineCreatorModel? {
        guard let host = status?.host else { return nil }
        return MachineCreatorModel(
            service: service, jobs: jobs, templates: templates, host: host, taken: nameIndex,
            defaultUser: defaultUser, availableKeys: availableKeys, hostLocaleSource: hostLocale,
            templateMachines: templateMachines, templateSources: templateSources,
            organizationImages: organizationImages, logins: registryLogins, discChoice: discChoice)
    }

    // This Mac's names for Apple's layouts, which a macOS machine's detail shows its layouts by (ADR-0125).
    public private(set) var keyboardLayoutNames: [String: String] = [:]

    // Read again each time a detail shows: a layout may have been installed since.
    public func loadKeyboardLayoutNames() async {
        guard let hostLocale else { return }
        let installed = await hostLocale.installedKeyboardLayouts()
        keyboardLayoutNames = Dictionary(installed.map { ($0.id, $0.name ?? $0.id) }) { first, _ in first }
    }

    public func report(_ action: Action, machine: String?, error: any Error) {
        failure = Failure(action: action, machine: machine, error: error)
    }

    // MARK: - Discs (ADR-0152)

    // Drive 1's disc while the machine runs or is shut down; what this cannot tell, such as a run that takes its disc at
    // its start, the worker refuses with its reason.
    public func discBlock(of item: LibraryEntry) -> LibraryEntry.DiscBlock? {
        discChanges.contains(item.id) ? .changing : item.discBlock
    }

    // The file as chosen: a link or an alias is refused, and the rest of its path resolved, before it is sent.
    public func insertDisc(_ file: URL, into item: LibraryEntry) async {
        do {
            await changeDisc(.insert(try discChoice(file), drive: 1, force: false), of: item)
        } catch {
            fail(.disc, item, error)
        }
    }

    public func ejectDisc(of item: LibraryEntry) async {
        await changeDisc(.eject(drive: 1, force: false), of: item)
    }

    private func changeDisc(_ change: DiscChange, of item: LibraryEntry) async {
        guard discBlock(of: item) == nil else { return }
        discChanges.insert(item.id)
        defer { discChanges.remove(item.id) }
        do {
            confirm(try await service.change(.disc(change), of: item.id.description))
            try await reloadListing()
        } catch {
            fail(.disc, item, error)
        }
    }

    // Shown at once: a listing read before the change may answer after it.
    private func confirm(_ info: MachineInfo) {
        listingsAsked += 1
        listingShown = listingsAsked
        guard let configuration = info.configuration, let index = items.firstIndex(where: { $0.id == configuration.id })
        else { return }
        items[index].configuration = configuration
    }

    // MARK: - Backups (ADR-0124)

    // osmatesd's setting, as its status said; off until it answers.
    public var backsUpMachines: Bool { status?.backsUpMachines ?? false }

    // The setting can change from the command line. A status of another osmatesd waits for the next load.
    public func refreshStatus() async {
        guard let current = try? await service.status(), current.startedAt == status?.startedAt else { return }
        status = current
        if let job = current.imageCache?.movingJob {
            followImageCacheMove(job, startedHere: false)
        }
    }

    public func setBacksUpMachines(_ on: Bool) async {
        do {
            try await service.setMachineBackups(included: on)
            backupsFailure = nil
        } catch {
            backupsFailure = error
        }
        await refreshStatus()
    }

    // MARK: - The image cache (ADR-0068)

    public var imageCache: ImageCacheStatus? { status?.imageCache }

    // Nil moves it back to its default folder.
    public func moveImageCache(to folder: URL?) async {
        imageCacheFailure = nil
        let request = ImageCacheMoveRequest(folder: folder.map { $0.standardizedFileURL.path(percentEncoded: false) })
        do {
            let job = try await jobs.startJob(.moveImageCache(request), media: nil)
            followImageCacheMove(job.id, startedHere: true)
        } catch {
            imageCacheFailure = error
        }
        await refreshStatus()
    }

    public func cancelImageCacheMove() async {
        guard let job = imageCacheMove?.job ?? imageCache?.movingJob else { return }
        do {
            try await jobs.cancelJob(job)
        } catch {
            imageCacheFailure = error
        }
    }

    private func followImageCacheMove(_ job: JobID, startedHere: Bool) {
        guard imageCacheMove?.job != job else { return }
        imageCacheMove = LibraryEntry.Export(job: job)
        Task {
            var status: JobStatus?
            while status?.state.isFinal != true {
                do {
                    let current = try await jobs.job(job, waiting: timing.creationPoll)
                    status = current
                    if let progress = current.progress, !current.state.isFinal {
                        imageCacheMove = LibraryEntry.Export(
                            job: job, fraction: progress.fraction ?? 0, message: progress.message.description)
                    }
                } catch ServiceError.noSuchJob {
                    break
                } catch {
                    try? await Task.sleep(for: timing.retry)
                }
            }
            if imageCacheMove?.job == job {
                imageCacheMove = nil
            }
            if startedHere, let status, status.state == .failed, let failure = status.failure {
                imageCacheFailure = failure
            }
            await refreshStatus()
        }
    }

    // MARK: - SSH (ADR-0056)

    public var isSSHConfigured: Bool { [.installed, .installedByHand].contains(sshIncludeStatus) }
    public var sshMakesConfigFile: Bool { sshIncludeStatus == .noFile }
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

    // ssh reaches a machine by its host name (ADR-0235).
    public func sshHostName(of item: LibraryEntry) -> String {
        item.ssh?.dialed ?? SSHHostNames.qualified(item.hostName ?? item.name)
    }

    // The library's machines that ssh reaches as `<host name>.osmates` only, by their names.
    public var sshQualifiedOnly: [(name: String, names: SSHNames)] {
        items.filter { $0.isInLibrary && !$0.isCreation }.compactMap { item in
            item.ssh.flatMap { $0.withheld == nil ? nil : (item.name, $0) }
        }
    }

    public func sshCommand(of item: LibraryEntry) -> String {
        isSSHConfigured
            ? "ssh \(sshHostName(of: item))" : "\(ssh.command) ssh \(item.hostName ?? item.id.description)"
    }

    public func sshAddress(of item: LibraryEntry) -> IPv4Address? {
        selectedInfo?.status.id == item.id ? selectedSSHAddress : nil
    }

    // osmatesd authorizes the key and checks the host key first, so problems show before the app opens. VS Code's
    // Remote-SSH reads ~/.ssh/config, so it reaches a machine only with ssh by name, which Settings turns on.
    public func openSSH(_ item: LibraryEntry, in app: SSHApp) async {
        guard item.canOpenSSH, pendingSSH == nil else { return }
        refreshSSHSetup()
        if app == .vsCode, !isSSHConfigured { return }
        await connect(item, in: app, renewingHostKey: false)
    }

    private func connect(_ item: LibraryEntry, in app: SSHApp, renewingHostKey: Bool) async {
        pendingSSH = item.id
        defer { pendingSSH = nil }
        do {
            let endpoint = try await service.sshEndpoint(
                of: item.id.description, user: nil, renewHostKey: renewingHostKey)
            switch app {
            case .terminal: try ssh.openTerminal(item.hostName ?? item.id.description)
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
        case .stopped, .failed, .suspended, .interrupted, .offline: true
        default: false
        }
    }

    // The job of a creation that runs.
    var job: JobID? {
        if case .creating(_, let job) = self { job } else { nil }
    }
}

// The parts an isolation left on, as the failure the library and the window show (ADR-0243).
public struct IsolationLeftOn: Error, HostTextConvertible, CustomStringConvertible {
    public var report: IsolationReport

    public init(report: IsolationReport) {
        self.report = report
    }

    public var text: HostText {
        HostText(host: description)
    }

    public var description: String {
        report.failed.map { "\(Self.name($0.part)) stayed on: \($0.reason)" }.joined(separator: "\n")
    }

    static func name(_ part: IsolationPart) -> String {
        switch part {
        case .shares: "Shared folders"
        case .clipboard: "The clipboard"
        case .dragAndDrop: "Drag and drop"
        case .usbDevices: "USB devices"
        case .forwards: "Port forwards"
        case .network: "The network"
        }
    }
}
