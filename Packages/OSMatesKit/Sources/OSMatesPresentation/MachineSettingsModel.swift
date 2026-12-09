import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// One machine's Settings window: the panes with a backend, each change through osmatesd's one settings path, kept
// current by its events, so that a change from the CLI shows (ADR-0045, ADR-0079).
@MainActor
@Observable
public final class MachineSettingsModel {
    // Where an error shows: under its control, or for a share under its row.
    public enum Field: Hashable, Sendable {
        case name, hostName
        case processors, memory, processorName, display, network, clipboard, dragAndDrop, policy, recording, mute,
            microphone, isolate, appLaunchers
        case keepsMacAwake, startsAtLogin, watchdog, rosetta, acceleratedGraphics, displayCount, secureBoot, egress
        case securityKey
        case camera, cameraDevice
        case nestedVirtualization
        case highDynamicRange
        case restart
        case shutDown, disk
        case share(String)
        case newShare
    }

    public struct Timing: Sendable {
        public var eventWait: Duration
        public var retry: Duration

        public init(eventWait: Duration = .seconds(30), retry: Duration = .seconds(2)) {
            self.eventWait = eventWait
            self.retry = retry
        }
    }

    // A share as its row shows it: applying, or why the guest does not see it.
    public struct ShareRow: Identifiable, Hashable, Sendable {
        // A share's name and its folder: another folder under a removed share's name is another row.
        public struct ID: Hashable, Sendable {
            public var name: String
            public var folder: String
        }

        public var share: SharedFolder
        public var isApplying: Bool
        public var problem: String?
        // Why the guest has not mounted it, on Virtualization.framework (ADR-0082).
        public var unmounted: String?
        // Writable, its folder holds a git repository whose hooks the guest can change (ADR-0168).
        public var holdsRepository = false

        public var id: ID {
            ID(name: share.name.lowercased(), folder: share.folder.standardizedFileURL.path(percentEncoded: false))
        }
    }

    // A lower keep deletes snapshots at once, so the window asks first; the answer sends only the keep.
    public struct KeepConfirmation: Hashable, Sendable {
        public var keep: Int
        public var deletes: Int

        public init(keep: Int, deletes: Int) {
            self.keep = keep
            self.deletes = deletes
        }
    }

    // What a typed destination is: nothing yet, a rule, one the policy has, or why it is none.
    public enum DestinationCheck: Hashable, Sendable {
        case blank
        case rule(EgressRule)
        case allowed(EgressRule)
        case refused(EgressRuleError)
    }

    // What a typed network name is: nothing yet, a name other machines hold with the other kind, or a name.
    public enum NetworkNameCheck: Hashable, Sendable {
        case blank
        case taken(NetworkSpec.Mode)
        case name(String)
    }

    // What the Network Access footer says, by the machine's engine, state and path (ADR-0086 decision 6, ADR-0153
    // point 11).
    public enum EgressNote: Hashable, Sendable {
        case fullSpeedAfterRestart
        case offUntilRestart
        case appliesAtStart
        // On Virtualization.framework an allowlist sends every packet through OSMates: now, or once chosen.
        case relayed(now: Bool)
        case reaches(MacReach)
        case reachesAfterRestart(MacReach)
        case reachesAtStart(MacReach)
    }

    // Common sizes that fit the screen, the whole screen at the machine's scale, and the machine's own when neither.
    public struct DisplayChoices: Hashable, Sendable {
        public var sizes: [DisplaySpec]
        public var screen: DisplaySpec?
        public var current: DisplaySpec?
    }

    // A request that changes the machine, which the panes show until osmatesd answers.
    private struct Mutation {
        enum Request {
            case setting(MachineSettingChange)
            case display(DisplaySpec)
            case restart
            case shutDown
            case growDisk(UInt64)
            case isolate(IsolationNetwork)
        }

        let id: UInt64
        let field: Field
        let request: Request

        var changesSound: Bool {
            switch request {
            case .setting(.mute), .setting(.microphone): true
            default: false
            }
        }

        var changesCamera: Bool {
            switch request {
            case .setting(.camera), .setting(.cameraDevice): true
            default: false
            }
        }

        // The share it adds, changes or removes, by its lowercased name.
        var share: String? {
            switch request {
            case .setting(.share(let share)): share.name.lowercased()
            case .setting(.unshare(let name)), .setting(.shareReadOnly(let name, _)): name.lowercased()
            default: nil
            }
        }
    }

    public let machine: VirtualMachineID
    // osmatesd's last answer given while none of the window's changes waited; `configuration` adds those since.
    public private(set) var info: MachineInfo? {
        didSet {
            if let info {
                storage.update(info)
                firmware.update(info)
            }
            // A selection whose row went elsewhere is no selection.
            chosenRules.formIntersection(egressRules)
            if let chosenShare, !shares.contains(where: { $0.id == chosenShare }) { self.chosenShare = nil }
            // A size from elsewhere replaced the one the guest had yet to show.
            if let displayResult, case .pending = displayResult.outcome, let display = info?.configuration?.display,
                !display.sameSize(as: displayResult.display)
            {
                self.displayResult = nil
            }
        }
    }
    // The Storage pane's disk growth (ADR-0088).
    public let storage: DiskGrowthModel
    // The Hardware pane's firmware update of a Windows machine (ADR-0172).
    public let firmware: FirmwareUpdateModel
    // The USB pane's devices (ADR-0191).
    public let usb: MachineUSBModel
    public private(set) var limits: ResourceLimits?
    // The library's networks of a kind the machine can join, and its own (ADR-0148). One a spec file's machine runs
    // with settings of its own would refuse this machine at its start; one with fixed addresses has its record's.
    public func knownNetworks(_ mode: NetworkSpec.Mode) -> [String] {
        var names = Set(
            libraryNetworks.filter { $0.spec.mode == mode && ($0.spec.isPlain || !$0.machines.isEmpty) }
                .map(\.spec.name))
        if let own = network.network, own.mode == mode {
            names.insert(own.name)
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    public private(set) var snapshots: [SnapshotDetails] = []
    // How many recordings the machine has, and why they could not be read, which turns Show Recordings off.
    public private(set) var recordingCount: Int?
    public private(set) var recordingsProblem: (any Error)?
    // The Agents pane's clients that may use the machine, and its creator's access (ADR-0107 point 6).
    public let agents: PermissionsModel?
    // The Agents pane's credentials granted to the machine, and those it can be granted (ADR-0160).
    public let credentials: CredentialsModel?
    public private(set) var errors: [Field: any Error] = [:]
    // A share being added, by its name, until the worker opened its folder.
    public private(set) var addingShare: SharedFolder?
    public private(set) var isLoaded = false
    // Why osmatesd does not answer, while it does not, as while it restarts; the model tries again without an alert.
    public private(set) var connectionProblem: (any Error)?
    // The machine was deleted: the model follows it no more and the window closes.
    public private(set) var isGone = false
    public var keepConfirmation: KeepConfirmation?
    // A change that failed other than by osmatesd's refusal, which an alert shows.
    public var failure: (any Error)?
    // What a running machine did with the window's last display change, when the guest did not show it (ADR-0044).
    public private(set) var displayResult: DisplayResizeResult?

    private let service: any VirtualMachineService
    private let recordings: (any RecordingService)?
    // osmatesd's LaunchAgent and the login job, which Start at Login needs (ADR-0123 point 2).
    private let registration: ServiceRegistration?
    // The Mac's cameras for the Devices pane's picker; none without it (ADR-0198).
    @ObservationIgnored private let cameras: (any MacCameraList)?
    private let timing: Timing
    // A change, the load and a refresh one at a time, in the order they came, each held while osmatesd answers.
    private let queue = TurnQueue()
    private var lastSequence: UInt64?
    private var startedAt: Date?
    private var libraryNetworks: [KnownNetwork] = []
    private var nextMutation: UInt64 = 0
    // Waiting or on their way, oldest first.
    private var pending: [Mutation] = []
    // Taken by osmatesd since `info`, which a later answer or a refresh holds.
    private var taken: [Mutation] = []
    private var chosenRules: Set<EgressRule> = []
    private var chosenShare: ShareRow.ID?

    public init(
        machine: VirtualMachineID, service: any VirtualMachineService, jobs: any JobService, timing: Timing = Timing(),
        recordings: (any RecordingService)? = nil, access: (any AgentAccessService)? = nil,
        credentials: (any CredentialService)? = nil, registration: ServiceRegistration? = nil,
        cameras: (any MacCameraList)? = nil
    ) {
        self.cameras = cameras
        self.machine = machine
        agents = access.map { PermissionsModel(access: $0) }
        self.credentials = credentials.map { CredentialsModel(service: $0) }
        storage = DiskGrowthModel(jobs: jobs)
        firmware = FirmwareUpdateModel(jobs: jobs)
        usb = MachineUSBModel(machine: machine, service: service)
        self.service = service
        self.recordings = recordings
        self.registration = registration
        self.timing = timing
        storage.starts = { [weak self] size in
            guard let self else { return false }
            await enqueue(.growDisk(size), field: .disk)
            return true
        }
    }

    // Programs in This Machine: whether programs in it may ask for its snapshots, reverts and restarts, offered for a
    // library machine that is not temporary (ADR-0131).
    public var offersGuestRequests: Bool {
        configuration.map { !$0.isEphemeral } ?? false
    }

    public var guestRequests: Bool {
        agents?.guestRequests(on: machine) ?? false
    }

    public func setGuestRequests(_ allowed: Bool) async {
        await agents?.setGuestRequests(allowed, on: machine)
    }

    // osmatesd's, with the changes it took or has yet to take since in the order they were made.
    public var configuration: MachineDetails? {
        guard var configuration = info?.configuration else { return nil }
        for mutation in taken + pending {
            switch mutation.request {
            case .setting(let change): change.apply(to: &configuration)
            case .display(let display): configuration.display = display
            case .restart, .shutDown, .growDisk, .isolate: break
            }
        }
        return configuration
    }

    public var name: String {
        configuration?.name ?? info?.status.name ?? machine.description
    }

    // While osmatesd does not answer after a load, the panes show what it last gave and take no change.
    public var isReachable: Bool {
        connectionProblem == nil
    }

    // Fields with a change waiting or on its way.
    public var applying: Set<Field> {
        Set(pending.map(\.field))
    }

    // MARK: - Following osmatesd

    // Loads, then follows the machine's events until cancelled or the machine is deleted.
    public func run() async {
        while !Task.isCancelled, !isGone {
            if await load() {
                await follow()
            } else if !isGone {
                try? await Task.sleep(for: timing.retry)
            }
        }
    }

    @discardableResult
    public func load() async -> Bool {
        await queue.take()
        defer { queue.pass() }
        do {
            startedAt = try await service.status().startedAt
            lastSequence = try await service.events(after: nil, of: machine.description, waiting: .zero).last?.sequence
            try await reload()
            isLoaded = true
            connectionProblem = nil
            return true
        } catch ServiceError.noSuchMachine {
            isGone = true
            return false
        } catch {
            connectionProblem = error
            return false
        }
    }

    // Under the queue: what osmatesd gives while a change waits is older than that change, whose answer replaces it.
    private func reload() async throws {
        let info = try await service.info(of: machine.description)
        if pending.isEmpty || self.info == nil {
            self.info = info
            taken = []
        }
        guard info.configuration != nil else { return }
        limits = try await service.resourceLimits(of: machine.description)
        snapshots = try await service.snapshots(of: machine.description, includingReclaimableBytes: true)
        await refreshRecordings()
        await usb.load()
        await agents?.load()
        // A grant, a renewal, a revoke and an end are the machine's events, which reload it.
        await credentials?.load()
        libraryNetworks = try await service.library().networks
    }

    // Events wait for the changes before them: what they tell is read once those are answered.
    private func follow() async {
        while !Task.isCancelled {
            do {
                let events = try await service.events(
                    after: lastSequence ?? 0, of: machine.description, waiting: timing.eventWait)
                // A daemon that restarted numbers its events from 1 again.
                guard try await service.status().startedAt == startedAt else { return }
                lastSequence = events.last?.sequence ?? lastSequence
                if events.contains(where: { $0.kind == .deleted }) {
                    isGone = true
                    return
                }
                if !events.isEmpty {
                    await queue.take()
                    defer { queue.pass() }
                    try await reload()
                }
            } catch {
                return
            }
        }
    }

    // MARK: - General (ADR-0235)

    public var hostName: String? {
        configuration?.hostName
    }

    // A name on Return or when its field loses focus, checked as osmatesd checks it; the same name sends nothing.
    public func setName(_ text: String) async {
        guard let configuration else { return }
        let name = MachineName.normalized(text)
        guard name != configuration.name else {
            errors[.name] = nil
            return
        }
        if let problem = MachineName.problem(of: name) {
            errors[.name] = ServiceError.invalidMachineName(MachineRequestProblem(.name, .name(problem)))
            return
        }
        await enqueue(.setting(.rename(name: name, hostName: nil)), field: .name)
    }

    // A host name changes while the machine is shut down: ssh reaches it at once, a Linux guest at its next start.
    public var canChangeHostName: Bool {
        isHardwareEditable
    }

    // The Edit… sheet's check as the person types; osmatesd checks it again with the names in use.
    public func hostNameProblem(_ text: String) -> MachineRequestProblem? {
        HostName.isValid(text) ? nil : MachineRequestProblem(.hostName, .hostNameNotALabel)
    }

    // True once osmatesd took it, which closes the sheet.
    @discardableResult
    public func setHostName(_ hostName: String) async -> Bool {
        guard hostName != configuration?.hostName else { return true }
        return await enqueue(.setting(.rename(name: nil, hostName: hostName)), field: .hostName)
    }

    // MARK: - Hardware

    public var isRunning: Bool {
        guard let state = info?.status.state else { return false }
        return !state.isFinal
    }

    // Its saved memory holds the processors, memory, network and display it was saved with (ADR-0064).
    public var isSuspended: Bool {
        info?.status.state == .suspended
    }

    // Processors, memory, the processor's name, the network, Rosetta, 3D acceleration and Secure Boot change only while
    // the machine is stopped.
    public var isHardwareEditable: Bool {
        configuration != nil && !isRunning && !isSuspended
    }

    public var processorRange: ClosedRange<Int> {
        limits?.cpuCounts ?? 1...1
    }

    public var memoryRange: ClosedRange<UInt64> {
        limits?.memorySizes ?? VirtualMachineSpec.minimumMemorySize...VirtualMachineSpec.minimumMemorySize
    }

    public func setProcessors(_ count: Int) async {
        guard count != configuration?.cpuCount else {
            errors[.processors] = nil
            return
        }
        await enqueue(.setting(.cpuCount(count)), field: .processors)
    }

    public func setMemory(_ bytes: UInt64) async {
        guard bytes != configuration?.memorySize else {
            errors[.memory] = nil
            return
        }
        await enqueue(.setting(.memorySize(bytes)), field: .memory)
    }

    // Only an engine machine has a processor to name (ADR-0096).
    public var processorName: String? {
        configuration?.processor?.name
    }

    // A text field's value, on Return or when it loses focus. A name the guest's firmware tables cannot carry is
    // refused here, as osmatesd would refuse it.
    public func setProcessorName(_ text: String) async {
        guard let processor = configuration?.processor else { return }
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != processor.name else {
            errors[.processorName] = nil
            return
        }
        var named = processor
        named.name = name
        do {
            try named.validate()
        } catch {
            errors[.processorName] = error
            return
        }
        await enqueue(.setting(.processorName(name)), field: .processorName)
    }

    // The machine as the engine's rules see it, for what the panes offer to do to it.
    public var condition: MachineCondition? {
        guard let info else { return nil }
        let status = info.status
        return MachineCondition(
            phase: MachineCondition.Phase(status.state), pauseReason: status.pauseReason,
            origin: configuration?.isEphemeral == true ? .temporary : .library, engine: configuration?.engine,
            system: configuration?.operatingSystem, hasDisplay: configuration?.display != nil,
            hasWorker: status.workerProcessIdentifier != nil,
            agent: status.control.map { MachineCondition.Agent(name: $0.name, isPaused: $0.isPaused) },
            canSuspendNow: status.canSuspend)
    }

    // Shut Down where the hardware waits for it, as the Machine menu offers it.
    public var offersShutDown: Bool {
        condition.map { MachineActions($0).allows(.shutDown) } ?? false
    }

    // The guest shuts down, or the machine stops after 30 seconds unless Windows works on it (ADR-0060).
    public func shutDown() async {
        guard offersShutDown else { return }
        await enqueue(.shutDown, field: .shutDown)
    }

    // MARK: - Display (ADR-0044)

    // Sizes that fit a screen of `width` by `height` points at the machine's scale.
    public func displaySizes(screenWidth width: Int, screenHeight height: Int) -> [DisplaySpec] {
        guard let configuration, let display = configuration.display else { return [] }
        return DisplayPreset.sizes(
            engine: configuration.engine, system: configuration.operatingSystem, scale: display.scale,
            fittingPoints: width, height: height)
    }

    // In points: the whole screen, and what a window can have of it, which the common sizes must fit.
    public func displayChoices(
        screenWidth: Int, screenHeight: Int, fittingWidth: Int, fittingHeight: Int
    ) -> DisplayChoices {
        guard let configuration, let display = configuration.display else {
            return DisplayChoices(sizes: [], screen: nil, current: nil)
        }
        let sizes = displaySizes(screenWidth: fittingWidth, screenHeight: fittingHeight)
        let scale = display.scale
        let fitted = DisplaySpec.fitted(
            width: screenWidth * scale, height: screenHeight * scale, scale: scale, engine: configuration.engine,
            system: configuration.operatingSystem)
        let screen =
            (try? fitted.validate(engine: configuration.engine, system: configuration.operatingSystem)) != nil
            ? fitted : nil
        let known = sizes + (screen.map { [$0] } ?? [])
        let current = known.contains { $0.sameSize(as: display) } ? nil : display
        return DisplayChoices(
            sizes: sizes.filter { size in screen.map { !size.sameSize(as: $0) } ?? true },
            screen: screen, current: current)
    }

    // Retina, two pixels a point, on Windows, whose engine takes a new scale and Windows at its next sign-in, and on
    // Linux, whose desktop draws at it when it picks its scale from the display's size (ADR-0157). A macOS machine's
    // window sets its own scale (ADR-0048).
    public var offersRetina: Bool {
        configuration.map { $0.operatingSystem != .macOS } ?? false
    }

    // The same size in points at the other scale, fitted to the engine's rule (ADR-0044).
    public func setRetina(_ retina: Bool) async {
        guard let configuration, let display = configuration.display else { return }
        let scale = retina ? 2 : 1
        guard scale != display.scale else { return }
        let size = DisplaySpec.fitted(
            width: display.width / display.scale * scale, height: display.height / display.scale * scale,
            scale: scale, engine: configuration.engine, system: configuration.operatingSystem)
        await setDisplay(width: size.width, height: size.height, scale: scale)
    }

    // Custom…'s fields, from the machine's display; nil for a machine without one.
    public var customDisplaySize: CustomDisplaySize? {
        guard let configuration, let display = configuration.display else { return nil }
        return CustomDisplaySize(display, engine: configuration.engine, system: configuration.operatingSystem)
    }

    // Change in Custom…, which sends only a size the machine takes.
    public func setDisplay(_ custom: CustomDisplaySize) async {
        guard custom.canChange, let display = custom.display else { return }
        await setDisplay(width: display.width, height: display.height, scale: display.scale)
    }

    public func setDisplay(width: Int, height: Int, scale: Int) async {
        guard let current = configuration?.display else { return }
        var display = current
        display.width = width
        display.height = height
        display.scale = scale
        guard !display.sameSize(as: current) else { return }
        await enqueue(.display(display), field: .display)
    }

    // A failed resize, or one the running guest has yet to show; a stopped machine starts with its new size.
    public var displayProblem: DisplayResizeResult? {
        guard let displayResult, isRunning else { return nil }
        switch displayResult.outcome {
        case .shown, .pending(reason: .machineStopped): return nil
        case .failed: return displayResult
        case .pending:
            let shown = info?.status.display.map { $0.sameSize(as: displayResult.display) } ?? false
            return shown ? nil : displayResult
        }
    }

    // MARK: - Network (ADR-0010, ADR-0148)

    public var network: NetworkChoice {
        NetworkChoice(configuration?.network)
    }

    public func setNetwork(_ choice: NetworkChoice) async {
        guard choice != network else { return }
        await enqueue(.setting(.network(choice)), field: .network)
    }

    // Spaces around a name are no part of it. osmatesd refuses a name another machine or a running network holds with
    // the other kind, which the sheet says before (ADR-0148).
    public func checkNetworkName(_ text: String, mode: NetworkSpec.Mode) -> NetworkNameCheck {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .blank }
        let machine = self.name
        if let taken = libraryNetworks.first(where: {
            $0.spec.name == name && $0.spec.mode != mode && ($0.running || $0.machines.contains { $0 != machine })
        }) {
            return .taken(taken.spec.mode)
        }
        return .name(name)
    }

    // What picking a kind joins: the first of the library's networks of that kind, else one named after the kind that
    // no other machine and no running network holds, so a name taken with the other kind never blocks the pick.
    public func network(for mode: NetworkSpec.Mode) -> NetworkChoice {
        if let known = knownNetworks(mode).first {
            return NetworkChoice(mode, name: known)
        }
        let name = self.name
        let held = Set(
            libraryNetworks.filter { $0.running || $0.machines.contains { $0 != name } }.map(\.spec.name))
        var candidate = mode.label
        var number = 2
        while held.contains(candidate) {
            candidate = "\(mode.label)-\(number)"
            number += 1
        }
        return NetworkChoice(mode, name: candidate)
    }

    // MARK: - Network access (ADR-0086)

    // The running machine's from its worker, else the configuration's, whose engine says the path its next start takes.
    public var egress: EgressStatus {
        info?.egress
            ?? EgressStatus(
                policy: configuration?.egressPolicy ?? .open,
                pathFollowsPolicy: configuration?.engine == .virtualization)
    }

    // A Virtualization.framework machine that runs on the direct path: an allowlist takes its network off until
    // OSMates restarts it, which the pane asks about first (ADR-0086 decision 6).
    public func asksBeforeLimiting(to mode: EgressMode) -> Bool {
        mode == .allowlist && egress.run == .direct && configuration?.engine == .virtualization && isRunning
    }

    // Under the mode picker: when a change applies, what an allowlist costs on Virtualization.framework, before it is
    // chosen too, then what the run reaches of this Mac, by its path rather than the policy alone.
    public var egressNotes: [EgressNote] {
        var notes: [EgressNote] = []
        if egress.slowUntilRestart {
            notes.append(.fullSpeedAfterRestart)
        } else if egress.restartNeeded {
            notes.append(.offUntilRestart)
        } else if !isRunning, configuration?.egressPolicy != .open {
            notes.append(.appliesAtStart)
        }
        if relaysWhenLimited {
            notes.append(.relayed(now: egress.policy.mode == .allowlist))
        }
        let reach = egress.macReachLines
        if isRunning, let now = reach.now {
            notes.append(.reaches(now))
            if let next = reach.atNextStart {
                notes.append(.reachesAfterRestart(next))
            }
        } else if !isRunning {
            notes.append(.reachesAtStart(egress.macReach(atNextStart: true)))
        }
        return notes
    }

    // An allowlist on Virtualization.framework relays every packet, at a cost the picker's help tag says.
    public var relaysWhenLimited: Bool {
        configuration?.engine == .virtualization
    }

    // The footer offers a restart: to apply a waiting allowlist, or for full speed after Open.
    public var offersRestart: Bool {
        isRunning && configuration != nil && (egress.restartNeeded || egress.slowUntilRestart)
    }

    public func setEgressMode(_ mode: EgressMode) async {
        guard mode != egress.policy.mode else { return }
        await enqueue(.setting(.egress(.mode(mode))), field: .egress)
    }

    // Restart only after osmatesd accepts Allowed Destinations Only. If another client already set it, skip the write
    // and restart only if needed.
    public func limitNetwork(restarting: Bool) async {
        if egress.policy.mode == .allowlist {
            guard restarting, egress.restartNeeded else { return }
        } else {
            guard await enqueue(.setting(.egress(.mode(.allowlist))), field: .egress), restarting else { return }
        }
        await restart()
    }

    // Spaces around the text are no part of it.
    public func checkDestination(_ text: String) -> DestinationCheck {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .blank }
        do {
            let rule = try EgressRule(trimmed)
            return egress.policy.rules.contains(rule) ? .allowed(rule) : .rule(rule)
        } catch {
            return .refused(error)
        }
    }

    public func allow(_ rule: EgressRule) async {
        await enqueue(.setting(.egress(.allow([rule]))), field: .egress)
    }

    public func remove(_ rules: [EgressRule]) async {
        guard !rules.isEmpty else { return }
        ruleSelection.subtract(rules)
        await enqueue(.setting(.egress(.remove(rules))), field: .egress)
    }

    // The table's selection, by the rules themselves; one that went elsewhere is no part of it.
    public var ruleSelection: Set<EgressRule> {
        get { chosenRules.intersection(egressRules) }
        set { chosenRules = newValue }
    }

    public var selectedRules: [EgressRule] {
        egressRules.filter { ruleSelection.contains($0) }
    }

    public func setPreset(_ preset: EgressPreset, on: Bool) async {
        let rule = (try? EgressRule(transport: nil, destination: .preset(preset)))
        guard let rule else { return }
        await enqueue(.setting(.egress(on ? .allow([rule]) : .remove([rule]))), field: .egress)
    }

    public func usesPreset(_ preset: EgressPreset) -> Bool {
        egress.policy.rules.contains { $0.preset == preset }
    }

    // The rules a person wrote, without the presets the switches show.
    public var egressRules: [EgressRule] {
        egress.policy.rules.filter { $0.preset == nil }
    }

    public func restart() async {
        await enqueue(.restart, field: .restart)
    }

    // MARK: - Forwards (ADR-0084)

    // The worker's while the machine runs, else the configuration's.
    public var forwards: [ForwardStatus] {
        info?.forwards ?? []
    }

    // MARK: - Sharing (ADR-0043, ADR-0045)

    // osmatesd refuses it a clipboard, a share and an open network, so the panes offer none (ADR-0082 point 12).
    public var isAgentSandbox: Bool {
        configuration?.preset == .agentSandbox
    }

    public var offersClipboard: Bool {
        configuration.map { ClipboardSharing.sharesWithTheMac($0.operatingSystem) } == true
    }

    public func setClipboard(_ sharing: ClipboardSharing) async {
        await enqueue(.setting(.clipboard(sharing)), field: .clipboard)
    }

    // Windows and macOS guests take files dragged across their window; absent is on (ADR-0043, ADR-0243).
    public var offersDragAndDrop: Bool {
        configuration.map { DragAndDrop.takesFiles($0.operatingSystem) } == true
    }

    public var dragAndDrop: Bool {
        configuration?.dragAndDrop != false
    }

    public func setDragAndDrop(_ on: Bool) async {
        await enqueue(.setting(.dragAndDrop(on)), field: .dragAndDrop)
    }

    // A Windows machine on the engine adds its apps to Applications; absent is on (ADR-0249 point 15).
    public var offersAppLaunchers: Bool {
        configuration?.takesAppLaunchers == true
    }

    public var appLaunchers: Bool {
        configuration?.appLaunchers != false
    }

    public func setAppLaunchers(_ on: Bool) async {
        await enqueue(.setting(.appLaunchers(on)), field: .appLaunchers)
    }

    // MARK: - What it reaches (ADR-0243)

    // Credentials and agents as osmatesd said; the rest with the window's changes since.
    public var reach: MachineReach? {
        guard let reported = info?.reach, let configuration else { return info?.reach }
        return MachineReach(
            configuration, usbDevices: configuration.usbDevices, credentials: reported.credentials,
            agents: reported.agents)
    }

    public var isIsolating: Bool {
        applying.contains(.isolate)
    }

    public func isolate(_ network: IsolationNetwork) async {
        await enqueue(.isolate(network), field: .isolate)
    }

    // Every library machine has a share device: the engine's, or Virtualization.framework's (ADR-0082).
    public var offersShares: Bool {
        configuration != nil
    }

    // What the worker serves while the machine runs, else the configuration's, with the window's share changes since:
    // those osmatesd took, and those on their way, whose names stay taken until it answers.
    public var shares: [ShareRow] {
        var rows: [ShareRow] =
            if let served = info?.shares, isRunning {
                served.map {
                    ShareRow(share: $0.share, isApplying: false, problem: $0.problem, unmounted: $0.unmounted)
                }
            } else {
                (info?.configuration?.shares ?? []).map { ShareRow(share: $0, isApplying: false, problem: nil) }
            }
        for mutation in taken + pending {
            guard case .setting(let change) = mutation.request else { continue }
            switch change {
            case .share(let share):
                if let index = rows.firstIndex(where: { $0.id.name == share.name.lowercased() }) {
                    rows[index].share = share
                } else {
                    rows.append(ShareRow(share: share, isApplying: false, problem: nil))
                }
            case .shareReadOnly(let name, let readOnly):
                for index in rows.indices where rows[index].id.name == name.lowercased() {
                    rows[index].share.readOnly = readOnly
                }
            case .unshare(let name) where !pending.contains(where: { $0.id == mutation.id }):
                rows.removeAll { $0.id.name == name.lowercased() }
            default:
                break
            }
        }
        let applying = Set(pending.compactMap(\.share))
        let holding = Set((info?.repositoryShares ?? []).map { $0.lowercased() })
        for index in rows.indices {
            rows[index].isApplying = applying.contains(rows[index].id.name)
            rows[index].holdsRepository = !rows[index].share.readOnly && holding.contains(rows[index].id.name)
        }
        return rows
    }

    // The folder's name, made unique among the machine's shares.
    public func shareName(for folder: URL) -> String {
        let base = folder.lastPathComponent.isEmpty ? "Share" : folder.lastPathComponent
        let taken = Set(shares.map(\.id.name))
        var name = base
        var number = 2
        while taken.contains(name.lowercased()) {
            name = "\(base) \(number)"
            number += 1
        }
        return name
    }

    // The worker opens the folder, so macOS may ask the person for it; a denial shows under the new row's place.
    public func addShare(folder: URL, readOnly: Bool = false) async {
        let share = SharedFolder(name: shareName(for: folder), folder: folder, readOnly: readOnly)
        addingShare = share
        defer {
            if addingShare == share { addingShare = nil }
        }
        await enqueue(.setting(.share(share)), field: .newShare)
    }

    public func removeShare(_ name: String) async {
        await enqueue(.setting(.unshare(name: name)), field: .share(name.lowercased()))
    }

    // Only the flag, which the worker switches live; osmatesd keeps the folder it has.
    public func setReadOnly(_ readOnly: Bool, of name: String) async {
        guard let row = shares.first(where: { $0.id.name == name.lowercased() }), row.share.readOnly != readOnly
        else { return }
        await enqueue(.setting(.shareReadOnly(name: row.share.name, readOnly: readOnly)), field: .share(row.id.name))
    }

    // The list's selection; a share that went is no selection, so Remove turns off.
    public var shareSelection: ShareRow.ID? {
        get { chosenShare.flatMap { id in shares.contains { $0.id == id } ? id : nil } }
        set { chosenShare = newValue }
    }

    public var selectedShare: ShareRow? {
        shares.first { $0.id == shareSelection }
    }

    public func removeSelectedShare() async {
        guard let row = selectedShare else { return }
        chosenShare = nil
        await removeShare(row.share.name)
    }

    // MARK: - Snapshots (ADR-0079)

    public var policy: SnapshotPolicy {
        configuration?.snapshotPolicy ?? .standard
    }

    // What automatic snapshots take, at least.
    public var automaticSnapshotsSize: UInt64 {
        snapshots.filter { $0.record.origin.isAutomatic }.compactMap(\.reclaimableBytes).reduce(0, +)
    }

    // Each control sends its own field, so a field changed elsewhere meanwhile stays.
    public func setBeforeReverting(_ on: Bool) async {
        await change(SnapshotPolicyEdit(beforeReverting: on))
    }

    public func setSchedule(_ schedule: SnapshotSchedule) async {
        await change(SnapshotPolicyEdit(schedule: schedule))
    }

    public func setIncludesMemory(_ on: Bool) async {
        await change(SnapshotPolicyEdit(includesMemory: on))
    }

    // A lower keep asks first, with how many snapshots go.
    public func setKeep(_ keep: Int) async {
        var lowered = policy
        lowered.keep = keep
        let deletes = lowered.prunable(snapshots.map(\.record), sparing: configuration?.sparedSnapshots ?? []).count
        if keep < policy.keep, deletes > 0 {
            keepConfirmation = KeepConfirmation(keep: keep, deletes: deletes)
            return
        }
        await change(SnapshotPolicyEdit(keep: keep))
    }

    // The alert hands back what it asked, since closing it clears the question.
    public func confirmKeep(_ confirmation: KeepConfirmation) async {
        keepConfirmation = nil
        await change(SnapshotPolicyEdit(keep: confirmation.keep))
    }

    private func change(_ edit: SnapshotPolicyEdit) async {
        guard edit.applied(to: policy) != policy else { return }
        await enqueue(.setting(.snapshotPolicy(edit)), field: .policy)
    }

    // MARK: - Rosetta (ADR-0134)

    // What the Hardware pane adds under Rosetta: the Mac lacks it, a suspension that has it cannot resume, or the guest
    // did not set it up.
    public enum RosettaNote: Hashable, Sendable {
        case notInstalled
        case notSupported
        case savedMemoryNeedsIt(RosettaAvailability)
        case guestFailed(reason: String)
    }

    public var hasRosetta: Bool {
        configuration?.takesRosetta == true
    }

    public var rosetta: Bool {
        configuration?.rosetta == true
    }

    public func setRosetta(_ on: Bool) async {
        await enqueue(.setting(.rosetta(on)), field: .rosetta)
    }

    public var rosettaNote: RosettaNote? {
        guard hasRosetta, let status = info?.rosetta else { return nil }
        if status.saved == true, status.availability != .installed {
            return .savedMemoryNeedsIt(status.availability)
        }
        switch status.availability {
        case .notInstalled: return .notInstalled
        case .notSupported: return .notSupported
        case .installed: break
        }
        guard status.inThisRun == true, case .failed(let reason) = status.guest else { return nil }
        return .guestFailed(reason: GuestText.escaped(reason))
    }

    // MARK: - Engine (ADR-0187)

    // Shown, never changed: a machine keeps the engine its creation chose.
    public var engine: VirtualMachineEngineKind? {
        configuration?.engine
    }

    public var engineFacts: EngineFacts? {
        configuration?.chosenEngineFacts(on: limits?.macOS ?? .everyFeature)
    }

    // MARK: - Secure Boot (ADR-0167)

    public var hasSecureBoot: Bool {
        configuration?.takesSecureBoot == true
    }

    // Absent, the store is left as the firmware makes it, which the toggle shows as off.
    public var secureBoot: Bool {
        configuration?.secureBoot == true
    }

    public func setSecureBoot(_ on: Bool) async {
        await enqueue(.setting(.secureBoot(on)), field: .secureBoot)
    }

    // Apple Virtualization's needs macOS 27 on this Mac (ADR-0221).
    public var secureBootNeedsMacOS: MacOSNote? {
        hasSecureBoot ? note(.secureBoot, on: secureBoot) : nil
    }

    // Off, a setting this Mac's macOS lacks can't go on; on, as on a machine made on a Mac on macOS 27, it stays so that
    // it can go off (ADR-0221).
    public enum MacOSNote: Hashable, Sendable {
        case off
        case on
    }

    private func note(_ capability: MachineCapability, on: Bool) -> MacOSNote? {
        guard let configuration, let macOS = limits?.macOS,
            let feature = capability.macOSFeature(engine: configuration.engine, system: configuration.operatingSystem),
            !macOS.has(feature)
        else { return nil }
        return on ? .on : .off
    }

    // MARK: - Security key (ADR-0199)

    public var hasSecurityKey: Bool {
        configuration?.takesSecurityKey == true
    }

    public var securityKey: Bool {
        configuration?.securityKey == true
    }

    // Turned off, the key's passkeys are erased.
    public func setSecurityKey(_ on: Bool) async {
        await enqueue(.setting(.securityKey(on)), field: .securityKey)
    }

    // MARK: - Nested virtualization (ADR-0205)

    // Where this Mac's engine for the machine gives it, and while it is on anywhere, so that it can go off.
    public var offersNestedVirtualization: Bool {
        guard let configuration, configuration.takesNestedVirtualization else { return false }
        return limits?.nestedVirtualization == true || configuration.nestedVirtualization == true
    }

    public var nestedVirtualization: Bool {
        configuration?.nestedVirtualization == true
    }

    // On, on a Mac that does not give it: the machine starts only once it is off.
    public var nestedVirtualizationIsUnavailable: Bool {
        nestedVirtualization && limits?.nestedVirtualization == false
    }

    public func setNestedVirtualization(_ on: Bool) async {
        await enqueue(.setting(.nestedVirtualization(on)), field: .nestedVirtualization)
    }

    // MARK: - 3D acceleration (ADR-0157)

    public var hasAcceleratedGraphics: Bool {
        configuration?.takesAcceleratedGraphics == true
    }

    public var acceleratedGraphics: Bool {
        configuration?.isAcceleratedGraphicsOn == true
    }

    // Windows' footer names Direct3D and how to get back to its basic render driver (ADR-0193).
    public var isWindows: Bool {
        configuration?.operatingSystem == .windows
    }

    public func setAcceleratedGraphics(_ on: Bool) async {
        await enqueue(.setting(.acceleratedGraphics(on)), field: .acceleratedGraphics)
    }

    // As Secure Boot's; a machine with it on starts on the 2D display here (ADR-0221).
    public var acceleratedGraphicsNeedsMacOS: MacOSNote? {
        hasAcceleratedGraphics ? note(.acceleratedGraphics, on: acceleratedGraphics) : nil
    }

    // Its note says where desktops have 3D (ADR-0223).
    public var isLinuxDesktop: Bool {
        configuration?.isLinuxDesktop == true
    }

    // MARK: - Displays (ADR-0188, ADR-0226)

    // On this Mac: Linux on Apple Virtualization has its displays with 3D acceleration on macOS 27.
    public var offersDisplayCount: Bool {
        configuration?.offersDisplayCount(on: limits?.macOS ?? .everyFeature) == true
    }

    // Why the machine has one display, which the pane says in place of the picker.
    public var oneDisplayReason: OneDisplayReason? {
        configuration.flatMap { MachineInfo.oneDisplay(of: $0, on: limits?.macOS ?? .everyFeature) }
    }

    // A machine with display ports connects them while it runs, as monitors plug in.
    public var isDisplayCountEditable: Bool {
        configuration != nil && !isSuspended && offersDisplayCount
    }

    public var displayCount: Int {
        configuration?.displayCount ?? 1
    }

    public static let displayCounts = DisplaySpec.counts

    public func setDisplayCount(_ count: Int) async {
        guard count != displayCount else { return }
        await enqueue(.setting(.displayCount(count)), field: .displayCount)
    }

    // MARK: - HDR (ADR-0206)

    // Where the guest's display driver draws HDR and the screen the window is on shows EDR; a machine that has it on
    // keeps the switch, so it can go off.
    public func offersHighDynamicRange(screenShowsExtendedRange: Bool) -> Bool {
        guard let configuration else { return false }
        return configuration.offersHighDynamicRange(screenShowsExtendedRange: screenShowsExtendedRange)
            || (highDynamicRange && configuration.takesHighDynamicRange)
    }

    public var highDynamicRange: Bool {
        configuration?.highDynamicRange == true
    }

    public func setHighDynamicRange(_ on: Bool) async {
        guard on != highDynamicRange else { return }
        await enqueue(.setting(.highDynamicRange(on)), field: .highDynamicRange)
    }

    // MARK: - Sound (ADR-0099, ADR-0144)

    // A Linux machine on Virtualization.framework has one only where its creation gave it settings (ADR-0144 point 10).
    public var hasSound: Bool {
        configuration?.takesSound == true
    }

    // The worker's while the machine runs, else the configuration's, with a change on its way; quiet without them.
    public var sound: SoundStatus? {
        guard hasSound else { return nil }
        let settings = configuration?.sound ?? .quiet
        guard var status = info?.sound else { return SoundStatus(settings: settings) }
        if (taken + pending).contains(where: \.changesSound) {
            status.settings = settings
        }
        return status
    }

    // A Virtualization machine's streams hold for the run.
    public var soundAppliesAtNextStart: Bool {
        hasSound && configuration?.engine == .virtualization
    }

    public func setMuted(_ muted: Bool) async {
        await enqueue(.setting(.mute(muted)), field: .mute)
    }

    public func setMicrophone(_ on: Bool) async {
        await enqueue(.setting(.microphone(on)), field: .microphone)
    }

    // MARK: - Camera (ADR-0198)

    public var hasCamera: Bool {
        configuration?.takesCamera == true
    }

    // The worker's while the machine runs, else the configuration's, with a change on its way.
    public var camera: CameraStatus? {
        guard hasCamera else { return nil }
        let settings = configuration?.camera ?? .off
        guard var status = info?.camera else { return CameraStatus(settings: settings) }
        if (taken + pending).contains(where: \.changesCamera) {
            status.settings = settings
        }
        return status
    }

    // The Mac's cameras now, the one the setting names first when it is not among them.
    public var macCameras: [MacCameraChoice] {
        var listed = cameras?.cameras() ?? []
        if let chosen = camera?.settings.device, !listed.contains(where: { $0.id == chosen || $0.name == chosen }) {
            listed.insert(MacCameraChoice(id: chosen, name: chosen), at: 0)
        }
        return listed
    }

    // The picker's choice among `macCameras`: the setting may name a camera by its name, as `vm set --camera-device`
    // takes one.
    public func macCameraSelection(among listed: [MacCameraChoice]) -> String? {
        guard let chosen = camera?.settings.device else { return nil }
        return (listed.first { $0.id == chosen } ?? listed.first { $0.name == chosen })?.id ?? chosen
    }

    public func setCamera(_ on: Bool) async {
        await enqueue(.setting(.camera(on)), field: .camera)
    }

    // Nil follows the camera macOS prefers.
    public func setCameraDevice(_ device: String?) async {
        await enqueue(.setting(.cameraDevice(device)), field: .cameraDevice)
    }

    // MARK: - Power (ADR-0109)

    public var keepsMacAwake: Bool {
        configuration?.keepsMacAwake ?? false
    }

    // The setting holds while the machine starts, runs or stops; a pause and a stop let the Mac sleep.
    public var isKeepingMacAwake: Bool {
        keepsMacAwake && info?.status.state.runsTheGuest == true
    }

    public func setKeepsMacAwake(_ on: Bool) async {
        await enqueue(.setting(.keepsMacAwake(on)), field: .keepsMacAwake)
    }

    // MARK: - Start at Login (ADR-0123)

    public var startsAtLogin: Bool {
        configuration?.startsAtLogin ?? false
    }

    public var canStartAtLogin: Bool {
        configuration != nil && startAtLoginRefusal == nil
    }

    // A temporary machine and one with an owner process end with their run.
    public var startAtLoginRefusal: String? {
        guard let configuration else { return nil }
        if configuration.isEphemeral { return StartAtLogin.temporaryRefusal }
        if configuration.owner != nil { return StartAtLogin.ownedRefusal }
        return nil
    }

    public func setStartsAtLogin(_ on: Bool) async {
        await enqueue(.setting(.startsAtLogin(on)), field: .startsAtLogin)
    }

    // MARK: - Watchdog (ADR-0158)

    public var watchdog: Bool {
        configuration?.watchdog ?? false
    }

    public var canWatch: Bool {
        configuration != nil && watchdogRefusal == nil
    }

    // A temporary machine is deleted at its stop, so nothing starts again.
    public var watchdogRefusal: String? {
        configuration?.isEphemeral == true ? Watchdog.temporaryRefusal : nil
    }

    public func setWatchdog(_ on: Bool) async {
        await enqueue(.setting(.watchdog(on)), field: .watchdog)
    }

    // Read when the pane shows: the person may change Login Items meanwhile.
    public var loginItemMissing: Bool {
        registration?.loginItemMissing ?? false
    }

    // Why the pane's last Register did not take.
    public var loginItemProblem: Explanation? {
        registration?.loginProblem
    }

    public func refreshLoginItem() {
        registration?.refresh()
    }

    public func registerLoginJob() async {
        await registration?.registerLoginJob()
    }

    // MARK: - Recording (ADR-0101)

    public var recording: RecordingSetting {
        configuration?.recording ?? .off
    }

    public func setRecording(_ setting: RecordingSetting) async {
        await enqueue(.setting(.recording(setting)), field: .recording)
    }

    // A recording opens with an agent's session, which no machine event tells, so the pane asks when it shows.
    public func refreshRecordings() async {
        guard let recordings else { return }
        do {
            recordingCount = try await recordings.recordings(machine: machine.description).count
            recordingsProblem = nil
        } catch {
            recordingCount = nil
            recordingsProblem = error
        }
    }

    // MARK: - Changes

    // An answer read before a later change cannot replace `info`; the refresh reads what changed elsewhere.
    // True when osmatesd took the change.
    @discardableResult
    private func enqueue(_ request: Mutation.Request, field: Field) async -> Bool {
        let mutation = Mutation(id: nextMutation, field: field, request: request)
        nextMutation += 1
        pending.append(mutation)
        await queue.take()
        defer { queue.pass() }
        let (answer, took) = await send(mutation)
        pending.removeAll { $0.id == mutation.id }
        guard pending.isEmpty else { return took }
        if let answer {
            info = answer
            taken = []
        }
        try? await reload()
        return took
    }

    // osmatesd's answer when it gives the machine; a change it took stays shown until then.
    private func send(_ mutation: Mutation) async -> (answer: MachineInfo?, took: Bool) {
        do {
            var answer: MachineInfo?
            var tookIt = true
            switch mutation.request {
            case .setting(let change):
                answer = try await service.change(change, of: machine.description)
            case .display(let display):
                let result = try await service.resizeDisplay(
                    of: machine.description, width: display.width, height: display.height, scale: display.scale)
                displayResult = result
                if case .failed = result.outcome { tookIt = false }
            case .restart:
                _ = try await service.restartMachine(named: machine.description)
            case .shutDown:
                try await service.stop(machine)
            case .growDisk(let size):
                await storage.start(size: size)
                return (nil, true)
            // A part that stayed on is the window's failure, which names it with why (ADR-0243).
            case .isolate(let network):
                let report = try await service.isolate(machine.description, network: network)
                if !report.failed.isEmpty {
                    failure = IsolationLeftOn(report: report)
                }
                answer = try await service.info(of: machine.description)
            }
            errors[mutation.field] = nil
            if tookIt { taken.append(mutation) }
            return (answer, true)
        } catch let error as ServiceError {
            errors[mutation.field] = error
        } catch {
            failure = error
        }
        return (nil, false)
    }

    public func error(of field: Field) -> (any Error)? {
        errors[field]
    }
}

// The pane each machine's Settings window last showed, which outlives the window, kept in the user's defaults
// (ADR-0079, ADR-0219).
public struct MachineSettingsMemory: Sendable {
    private let suite: String?

    // Nil is the app's standard defaults.
    public init(suite: String? = nil) {
        self.suite = suite
    }

    private var defaults: UserDefaults {
        suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    static let prefix = "MachineSettings.lastPane."

    public func lastPane(of machine: VirtualMachineID) -> MachineSettingsPane? {
        defaults.string(forKey: Self.prefix + machine.description).flatMap(MachineSettingsPane.init)
    }

    public func remember(_ pane: MachineSettingsPane, of machine: VirtualMachineID) {
        defaults.set(pane.rawValue, forKey: Self.prefix + machine.description)
    }

    // A deleted machine's pane goes.
    public func forget(besides machines: Set<VirtualMachineID>) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.prefix) {
            guard let machine = VirtualMachineID(String(key.dropFirst(Self.prefix.count))), machines.contains(machine)
            else {
                defaults.removeObject(forKey: key)
                continue
            }
        }
    }
}

// What a link or a menu asks a window for, which the window takes once it shows (ADR-0079).
@MainActor
@Observable
public final class WindowRequests {
    public private(set) var panes: [VirtualMachineID: MachineSettingsPane] = [:]
    public private(set) var snapshotSheets: Set<VirtualMachineID> = []

    public init() {}

    public func requestPane(_ pane: MachineSettingsPane, of machine: VirtualMachineID) {
        panes[machine] = pane
    }

    public func takePane(of machine: VirtualMachineID) -> MachineSettingsPane? {
        panes.removeValue(forKey: machine)
    }

    public func requestSnapshotSheet(of machine: VirtualMachineID) {
        snapshotSheets.insert(machine)
    }

    // Move to…, which the library window takes as its sheet (ADR-0159).
    public private(set) var moveSheet: VirtualMachineID?

    public func requestMoveSheet(of machine: VirtualMachineID) {
        moveSheet = machine
    }

    public func endMoveSheet() {
        moveSheet = nil
    }

    // Update macOS…, which the library window takes as its sheet (ADR-0133).
    public private(set) var updateMacOSSheet: VirtualMachineID?

    public func requestUpdateMacOSSheet(of machine: VirtualMachineID) {
        updateMacOSSheet = machine
    }

    public func endUpdateMacOSSheet() {
        updateMacOSSheet = nil
    }

    public func takeSnapshotSheet(of machine: VirtualMachineID) -> Bool {
        snapshotSheets.remove(machine) != nil
    }

    // Help > Collect Diagnostics…, which the library window takes as its sheet (ADR-0100 point 14).
    public private(set) var diagnostics = false

    public func requestDiagnostics() {
        diagnostics = true
    }

    public func takeDiagnostics() -> Bool {
        defer { diagnostics = false }
        return diagnostics
    }

    // New Machine from Template…, which the creator opens at the template's form (ADR-0161).
    public private(set) var creatorTemplate: VirtualMachineID?

    public func requestCreator(template: VirtualMachineID) {
        creatorTemplate = template
    }

    public func takeCreatorTemplate() -> VirtualMachineID? {
        defer { creatorTemplate = nil }
        return creatorTemplate
    }

    // The newest file until a creator takes it; the one it replaces closes its descriptor (ADR-0122).
    public private(set) var creationFile: OpenedFile?

    public func requestCreation(_ file: OpenedFile) {
        creationFile = file
    }

    public func takeCreationFile() -> OpenedFile? {
        defer { creationFile = nil }
        return creationFile
    }
}
