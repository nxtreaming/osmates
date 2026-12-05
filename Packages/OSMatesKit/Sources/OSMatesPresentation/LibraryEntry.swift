import Foundation
import OSMatesDomain

// What the library shows of a machine or a creation, with what can be done to it (ADR-0047).
public struct LibraryEntry: Identifiable, Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case starting, running, stopping, stopped
        // A start that waits for a machine that runs to stop (ADR-0104, ADR-0164).
        case waitingToStart(StartWait)
        // Why the machine waits, such as a full host volume (ADR-0046).
        case paused(String?)
        case failed(String?)
        // Off with its memory saved, which Start resumes; with why a resume did not take it, if one did not (ADR-0064).
        case suspended(Suspension?, String?)
        case creating(CreationStep, job: JobID?)
        case interrupted(CreationInterruption)
        // Its volume is not attached (ADR-0159).
        case offline
    }

    public enum PrimaryAction: Hashable, Sendable {
        case start, showWindow, openTerminal
    }

    // A job that compacts the machine's disk, and how far it is (ADR-0053).
    public struct Compaction: Hashable, Sendable {
        public var job: JobID
        public var fraction: Double

        public init(job: JobID, fraction: Double = 0) {
            self.job = job
            self.fraction = fraction
        }
    }

    // A job that writes one of its disks into a file, or moves the machine to another volume, and how far it is, in
    // osmatesd's words (ADR-0147 point 8, ADR-0159).
    public struct Export: Hashable, Sendable {
        public var job: JobID
        public var fraction: Double
        public var message: String

        public init(job: JobID, fraction: Double = 0, message: String = "") {
            self.job = job
            self.fraction = fraction
            self.message = message
        }
    }

    // A creation's identifier is its machine's, so a selection stays on the machine when it joins the library.
    public var id: VirtualMachineID
    public var name: String
    // Nil for a machine from a spec file, whose system osmatesd does not know.
    public var system: GuestOperatingSystem?
    public var systemTitle: String?
    // A macOS machine's build.
    public var build: String?
    public var state: State
    public var pauseReason: PauseReason?
    public var display: DisplaySpec?
    public var worker: Int32?
    public var configuration: MachineDetails?
    public var creation: MachineCreation?
    // Why a creation's installing machine is paused, while it is (ADR-0046).
    public var installationPause: String?
    // False for a machine started from a spec file.
    public var isInLibrary: Bool
    // While its disk is compacted, a machine neither starts nor goes.
    public var compaction: Compaction?
    // An export started from this app, which the machine may start during.
    public var export: Export? = nil
    // A move to another volume, which holds the machine until it ends (ADR-0159).
    public var move: Export? = nil
    // The name and UUID of its bundle's volume when that isn't the startup volume, and the bundle, which Show in Finder
    // selects.
    public var volume: String? = nil
    public var volumeID: String? = nil
    public var bundle: URL? = nil
    // The names osmatesd's ssh_config serves for a library machine (ADR-0056).
    public var ssh: SSHNames? = nil
    // What a stop waits for while Windows works on its shutdown (ADR-0060).
    public var shutdownWait: ShutdownWait? = nil
    // Why a failed machine's start failed, or a suspended one's memory did not load (ADR-0104), and the worker's check
    // of a running guest's network (ADR-0078).
    public var failure: Explanation? = nil
    public var network: GuestNetwork? = nil
    // The agent whose lease the machine has, and whether the person took the machine from it (ADR-0085).
    public var control: ControlSummary? = nil
    // The worker's answer to whether it can save the machine now (ADR-0111).
    public var workerCanSuspend = false
    // The microphone's state the machine's events or its info last gave, while it runs (ADR-0099, ADR-0111).
    public var microphone: MicrophoneState? = nil

    public var isCreation: Bool { creation != nil }

    // A library machine's, a creation's; nil for a machine from a spec file (ADR-0235).
    public var hostName: String? { configuration?.hostName ?? creation?.hostName }

    // What every surface reads of it, and what it may do now, from one rule (ADR-0047).
    public var condition: MachineCondition { MachineCondition(self) }
    public var actions: MachineActions { MachineActions(condition) }
    public var status: MachineStatus { MachineStatus(condition) }

    // Why drive 1's disc cannot change now (ADR-0152).
    public enum DiscBlock: Hashable, Sendable {
        case suspended, paused, starting, stopping, creating, changing
    }

    public var disc: URL? { configuration?.disc }

    // The listing has no stopped spec-file machine and does not say whether a run takes discs: osmatesd answers those
    // with its own refusal.
    public var discBlock: DiscBlock? {
        switch actions.discBlock {
        case .suspended: .suspended
        case .paused: .paused
        case .starting: .starting
        case .stopping: .stopping
        case .creating: .creating
        case .changing: .changing
        case .fromSpecFile, .atStart, nil: nil
        }
    }

    public var isTemporary: Bool { configuration?.isEphemeral == true }
    // A stopped machine that never starts, which new machines are cloned from (ADR-0161).
    public var isTemplate: Bool { configuration?.isTemplate == true }
    public var isAgentSandbox: Bool { configuration?.preset == .agentSandbox }
    public var hasDisplay: Bool { display != nil }
    // Reached over SSH, as Linux machines from cloud images are (ADR-0056).
    public var isHeadless: Bool { !hasDisplay }

    public var isPaused: Bool {
        if case .paused = state { true } else { false }
    }

    public var isSuspended: Bool {
        if case .suspended = state { true } else { false }
    }

    // A guest the host holds at a failed write cannot answer: osmatesd turns it off at once (ADR-0048, ADR-0051).
    public var shutDownStopsAtOnce: Bool {
        pauseReason.map { !$0.letsTheGuestShutDown } ?? false
    }

    // Start, or Resume from its saved memory (ADR-0064).
    public var canStart: Bool {
        let actions = actions
        return actions.allows(.start) || (isSuspended && actions.allows(.resume))
    }

    public var canStartWithBasicDisplay: Bool { actions.allows(.startWithBasicDisplay) }
    public var canStartInRecovery: Bool { actions.allows(.startInRecovery) }
    public var canCompact: Bool { actions.allows(.compactDisk) }
    public var canExport: Bool { actions.allows(.exportDisk) }
    public var canMove: Bool { actions.allows(.moveToVolume) }
    public var canShowInFinder: Bool { actions.allows(.showInFinder) }
    public var isOffline: Bool { state == .offline }

    public var diskCount: Int { 1 + (configuration?.dataDisks?.count ?? 0) }

    // What the library does of a failure's actions; the others are words (ADR-0104).
    public static let libraryActions: Set<RecoveryAction.Kind> = [
        .start, .startFromDisk, .resumeCreation, .delete, .renewHostKey, .openPage, .changeDiscAnyway, .insertDisc,
        .accountSettings,
    ]

    public var failureActions: [RecoveryAction] {
        guard actions.offersRecovery else { return [] }
        return (failure?.actions ?? []).filter { Self.libraryActions.contains($0.kind) }
    }

    public var startWait: StartWait? {
        if case .waitingToStart(let wait) = state { wait } else { nil }
    }

    public var canCancelStart: Bool { actions.allows(.cancelStart) }

    // The page an interrupted creation's failure sends the person to, beside Resume and Delete.
    public var failurePage: OSMatesLink? {
        failure?.actions.lazy.compactMap { action in
            if case .openPage(let link) = action { link } else { nil }
        }.first
    }

    // A warning with its reason, or No Network.
    public var shownNetwork: GuestNetwork? {
        for case .network(let network) in status.overlays { return network }
        return nil
    }

    // A worker runs it or is on its way: the menu bar extra lists it (ADR-0111).
    public var isUnderway: Bool { condition.phase.isUnderway }

    public var canPause: Bool { actions.allows(.pause) }
    public var canResumeMachine: Bool { isPaused && actions.allows(.resume) }
    public var canSuspend: Bool { actions.allows(.suspend) }

    public var canShutDown: Bool { actions.allows(.shutDown) }
    public var canRestart: Bool { actions.allows(.restart) }
    public var canTakeControl: Bool { actions.allows(.takeControl) }
    public var canResumeAgent: Bool { actions.allows(.resumeAgent) }
    public var canEndAgentSession: Bool { actions.allows(.endAgentSession) }
    public var canShowWindow: Bool { actions.allows(.showWindow) }
    // A library machine's Snapshots and Settings windows (ADR-0079).
    public var hasLibraryWindows: Bool { actions.allows(.openSettings) }
    public var canTakeSnapshot: Bool { actions.allows(.takeSnapshot) }
    public var canForceStop: Bool { actions.allows(.forceStop) }
    public var waitsForWindows: Bool { state == .stopping && shutdownWait != nil }
    public var canOpenSSH: Bool { actions.allows(.openTerminal) }
    public var canDelete: Bool { actions.allows(.delete) }
    public var canCancel: Bool { actions.allows(.stopCreating) }
    public var canResume: Bool { actions.allows(.resumeCreation) }

    // Resume takes the file again when its copy was cut.
    public var needsInstallationFile: Bool {
        guard case .interrupted = state else { return false }
        return creation?.needsInstallationFile == true
    }

    // What its open panel and its detail's drop take (ADR-0122).
    public var neededFileKind: InstallationFileKind? {
        guard needsInstallationFile else { return nil }
        if creation?.request.image == MachineTemplate.linuxImage.id { return .diskImage }
        if creation.map({ MachineTemplate.isImport($0.request.image) }) == true { return .machine }
        return system == .windows ? .iso : .ipsw
    }

    // Cancelling then loses an installation that ran for minutes, which the person confirms first.
    public var cancellingLosesAnInstallation: Bool {
        switch state {
        case .creating(.installingMacOS, _), .creating(.installingWindows, _), .creating(.installingDesktop, _),
            .creating(.installingLinux, _), .creating(.settingUpTemplate, _), .creating(.startingMacOS, _),
            .creating(.installingGuestAgent, _), .creating(.copyingXcode, _), .creating(.settingUpXcode, _),
            .creating(.downloadingSimulator, _):
            true
        default: false
        }
    }

    // A running machine's screen, and the screen of a system installing, unless its machine is paused (ADR-0046).
    public var showsLiveScreen: Bool {
        hasDisplay && (state == .running || cancellingLosesAnInstallation) && installationPause == nil
    }

    // Return and a double-click show a running machine's window, or open a terminal on a running headless one, and
    // start a stopped one.
    public var primaryAction: PrimaryAction? {
        if canShowWindow { return .showWindow }
        if isHeadless, canOpenSSH { return .openTerminal }
        if canStart { return .start }
        return nil
    }

    public var progress: CreationProgress? {
        if case .creating(let step, _) = state { CreationProgress(step) } else { nil }
    }

    // The words of its row: the name and the host name (ADR-0235), the title or else the system as `systemText` words
    // it, "Unknown system" for a machine osmatesd does not describe, the state or step as `statusText` gives it, and
    // the agent that uses it.
    public func matches(
        _ search: String, statusText: (LibraryEntry) -> String,
        systemText: (GuestOperatingSystem?) -> String? = { $0?.rawValue }
    ) -> Bool {
        let query = SearchQuery(search)
        guard !query.isEmpty else { return true }
        return query.matches([name, hostName, systemTitle ?? systemText(system), statusText(self), control?.name])
    }

    // A machine from a spec file shows while it runs.
    public static func items(from listing: LibraryListing, templates: [MachineTemplate]) -> [LibraryEntry] {
        let machines = listing.machines.compactMap { item(for: $0, templates: templates) }
        let creations = listing.creations.map { item(for: $0, templates: templates) }
        return MachineOrder.sorted(machines + creations, name: \.name, id: \.id)
    }

    static func item(for machine: ListedMachine, templates: [MachineTemplate]) -> LibraryEntry? {
        let status = machine.status
        let configuration = machine.configuration
        guard configuration != nil || !status.state.isFinal else { return nil }
        let template = configuration?.source.flatMap { source in templates.first { $0.id == source.image } }
        let state: State =
            switch status.state {
            case .starting: status.startWait.map(State.waitingToStart) ?? .starting
            case .running: .running
            case .paused: .paused(status.detail)
            case .stopping: .stopping
            case .stopped: .stopped
            case .failed: .failed(status.detail)
            case .suspended: .suspended(status.suspension, status.detail)
            case .offline: .offline
            }
        // A Windows machine is named by the edition chosen at its creation (ADR-0115).
        return LibraryEntry(
            id: status.id, name: status.name, system: configuration?.operatingSystem,
            systemTitle: configuration?.source?.windows?.editionName ?? template?.title,
            build: configuration?.source?.build, state: state, pauseReason: status.pauseReason,
            display: status.display ?? configuration?.display,
            worker: status.state.isFinal ? nil : status.workerProcessIdentifier, configuration: configuration,
            creation: nil, isInLibrary: configuration != nil,
            compaction: machine.compaction.map { LibraryEntry.Compaction(job: $0) },
            move: machine.move.map { LibraryEntry.Export(job: $0, message: "") }, volume: machine.volume,
            volumeID: machine.volumeID,
            bundle: machine.bundle.map { URL(filePath: $0, directoryHint: .isDirectory) }, ssh: machine.ssh,
            shutdownWait: status.shutdownWait,
            failure: status.lastFailure,
            control: status.control, workerCanSuspend: status.canSuspend)
    }

    static func item(for creation: CreationStatus, templates: [MachineTemplate]) -> LibraryEntry {
        let request = creation.creation.request
        let template = templates.first { $0.id == request.image }
        let state: State =
            switch creation.state {
            case .inProgress(let step, let job): .creating(step, job: job)
            case .interrupted(let interruption): .interrupted(interruption)
            }
        var failure: Explanation?
        if case .interrupted(.failed(let explanation)) = creation.state {
            failure = explanation
        }
        return LibraryEntry(
            id: creation.id, name: creation.name, system: template?.system,
            systemTitle: creation.creation.windowsSetup?.editionName ?? template?.title,
            build: creation.creation.restoreImage?.build, state: state, display: request.display ?? template?.display,
            worker: nil, configuration: nil, creation: creation.creation, installationPause: creation.pauseReason,
            isInLibrary: true, compaction: nil, failure: failure)
    }
}

// A name the library refused, with why, which an alert over the sidebar's field says (ADR-0235).
public struct MachineNameRefusal: Hashable, Sendable, Identifiable {
    public var name: String
    public var problem: MachineRequestProblem

    public init(name: String, problem: MachineRequestProblem) {
        self.name = name
        self.problem = problem
    }

    public var id: String { name }
}
