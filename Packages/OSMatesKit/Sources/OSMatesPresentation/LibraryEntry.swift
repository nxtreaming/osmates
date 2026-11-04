import Foundation
import OSMatesDomain

// What the library shows of a machine or a creation, with what can be done to it (ADR-0047).
public struct LibraryEntry: Identifiable, Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case starting, running, stopping, stopped
        // A macOS machine's start that waits for one of the two that run to stop (ADR-0104).
        case waitingToStart(MacOSWait)
        // Why the machine waits, such as a full host volume (ADR-0046).
        case paused(String?)
        case failed(String?)
        // Off with its memory saved, which Start resumes; with why a resume did not take it, if one did not (ADR-0064).
        case suspended(Suspension?, String?)
        case creating(CreationStep, job: JobID?)
        case interrupted(CreationInterruption)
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

    // A job that writes one of its disks into a file, and how far it is (ADR-0147 point 8).
    public struct Export: Hashable, Sendable {
        public var job: JobID
        public var fraction: Double
        public var message: String

        public init(job: JobID, fraction: Double = 0, message: String = "Exporting the disk") {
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
    public var configuration: MachineConfiguration?
    public var creation: MachineCreation?
    // Why a creation's installing machine is paused, while it is (ADR-0046).
    public var installationPause: String?
    // False for a machine started from a spec file.
    public var isInLibrary: Bool
    // While its disk is compacted, a machine neither starts nor goes.
    public var compaction: Compaction?
    // An export started from this app, which the machine may start during.
    public var export: Export? = nil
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

    // Why drive 1's disc cannot change now (ADR-0152).
    public enum DiscBlock: Hashable, Sendable {
        case suspended, paused, starting, stopping, creating, changing
    }

    public var disc: URL? { configuration?.disc }

    public var discBlock: DiscBlock? {
        guard !isCreation else { return .creating }
        switch state {
        case .running, .stopped, .failed: return nil
        case .suspended: return .suspended
        case .paused: return .paused
        case .starting, .waitingToStart: return .starting
        case .stopping: return .stopping
        case .creating, .interrupted: return .creating
        }
    }
    public var isTemporary: Bool { configuration?.isEphemeral == true }
    public var hasDisplay: Bool { display != nil }
    // Reached over SSH, as Linux machines from cloud images are (ADR-0056).
    public var isHeadless: Bool { !hasDisplay }

    public var isPaused: Bool {
        if case .paused = state { true } else { false }
    }

    // Start resumes it, and says so (ADR-0064).
    public var isSuspended: Bool {
        if case .suspended = state { true } else { false }
    }

    // A paused machine's worker runs and its window shows the reason.
    var hasRunningWorker: Bool { (state == .running || isPaused) && worker != nil }

    // A guest the host holds at a failed write cannot answer; a person's pause ends first and the guest is asked
    // (ADR-0048, ADR-0051), and a guest held for room is asked too, on the room it kept (ADR-0073).
    public var shutDownStopsAtOnce: Bool {
        pauseReason.map { !$0.letsTheGuestShutDown } ?? false
    }

    public var canStart: Bool {
        isStoppedInLibrary && compaction == nil
    }

    // Start's Option alternate, for a stopped Windows machine on the engine; a suspended one resumes with its GPU
    // (ADR-0114).
    public var canStartWithBasicDisplay: Bool {
        canStart && !isSuspended && system == .windows && hasDisplay
    }

    private var isStoppedInLibrary: Bool {
        guard isInLibrary, !isCreation else { return false }
        switch state {
        case .stopped, .failed, .suspended: return true
        default: return false
        }
    }

    // A disk is compacted only while its machine is stopped (ADR-0053).
    public var canCompact: Bool { canStart }

    // A disk is exported from a shut-down machine, not a suspended one (ADR-0147 point 8).
    public var canExport: Bool { canStart && !isSuspended && export == nil }

    public var diskCount: Int { 1 + (configuration?.dataDisks?.count ?? 0) }

    // What the library does of a failure's actions; the others are words (ADR-0104).
    public static let libraryActions: Set<RecoveryAction.Kind> = [
        .start, .startFromDisk, .resumeCreation, .delete, .renewHostKey, .openPage, .changeDiscAnyway,
    ]

    // A failed machine's actions, as buttons in its detail.
    public var failureActions: [RecoveryAction] {
        guard isInLibrary, !isCreation, compaction == nil else { return [] }
        return (failure?.actions ?? []).filter { Self.libraryActions.contains($0.kind) }
    }

    public var macOSWait: MacOSWait? {
        if case .waitingToStart(let wait) = state { wait } else { nil }
    }

    // Cancel Start takes it out of the line.
    public var canCancelStart: Bool { macOSWait != nil }

    // The page an interrupted creation's failure sends the person to, beside Resume and Delete.
    public var failurePage: OSMatesLink? {
        failure?.actions.lazy.compactMap { action in
            if case .openPage(let link) = action { link } else { nil }
        }.first
    }

    // What the library says of a running guest's network: a warning with its reason, or No Network.
    public var shownNetwork: GuestNetwork? {
        guard state == .running || isPaused, let network, network.warns || network == .off else { return nil }
        return network
    }

    // A worker runs it or is on its way: the menu bar extra lists it (ADR-0111).
    public var isUnderway: Bool {
        guard !isCreation else { return false }
        switch state {
        case .starting, .waitingToStart, .running, .paused, .stopping: return true
        default: return false
        }
    }

    public var canPause: Bool { state == .running && worker != nil }
    public var canResumeMachine: Bool { isPaused && pauseReason?.personCanLift == true && worker != nil }
    // The window's rule, from the worker's answer: a machine the host holds does not suspend (ADR-0064).
    public var canSuspend: Bool {
        guard isInLibrary, !isCreation, !isTemporary, workerCanSuspend, worker != nil else { return false }
        return state == .running || (isPaused && pauseReason == .person)
    }

    // Why the host holds a paused machine, which Resume does not lift.
    public var hostHold: String? {
        guard case .paused(let detail) = state, let reason = pauseReason, !reason.personCanLift else { return nil }
        return detail ?? reason.description
    }

    public var canShutDown: Bool { hasRunningWorker }
    // A library machine osmatesd stops and starts again; one from a spec file starts from its file.
    public var canRestart: Bool { isInLibrary && !isCreation && !isTemporary && (state == .running || isPaused) }
    // Take Control pauses the agent and shows the machine's window; Resume Agent gives it back (ADR-0085). A suspended
    // machine runs no agent until it resumes (ADR-0064).
    public var canTakeControl: Bool { !isSuspended && control.map { !$0.isPaused } ?? false }
    public var canResumeAgent: Bool { !isSuspended && control?.isPaused ?? false }
    public var canEndAgentSession: Bool { control != nil }
    // A machine that shuts down keeps its window, and its stop can be forced (ADR-0060).
    public var canShowWindow: Bool { (hasRunningWorker || canForceStop) && hasDisplay }
    // A library machine's Snapshots and Settings windows (ADR-0079).
    public var hasLibraryWindows: Bool { isInLibrary && !isCreation }
    public var canForceStop: Bool { state == .stopping && worker != nil }
    public var waitsForWindows: Bool { state == .stopping && shutdownWait != nil }
    // ssh reaches a running library machine; a paused guest answers nothing.
    public var canOpenSSH: Bool { isInLibrary && !isCreation && state == .running && worker != nil }

    public var canDelete: Bool {
        switch state {
        case .stopped, .failed, .suspended: isInLibrary && !isCreation && compaction == nil
        case .interrupted: true
        default: false
        }
    }

    // A creation whose worker ends is cancelled already (ADR-0063).
    public var canCancel: Bool {
        switch state {
        case .creating(.stopping, _): false
        case .creating: true
        default: false
        }
    }

    public var canResume: Bool {
        if case .interrupted = state { true } else { false }
    }

    // Resume takes the file again when its copy was cut.
    public var needsInstallationFile: Bool { canResume && creation?.needsInstallationFile == true }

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
            .creating(.startingMacOS, _), .creating(.installingGuestAgent, _):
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

    // A search matches the name, the system, and the state or step as the app words them.
    public func matches(_ search: String, statusText: (LibraryEntry) -> String) -> Bool {
        let words = search.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let fields = [name, systemTitle ?? "", statusText(self)]
        return words.allSatisfy { word in fields.contains { $0.localizedStandardContains(word) } }
    }

    // A machine from a spec file shows while it runs.
    public static func items(from listing: LibraryListing, templates: [MachineTemplate]) -> [LibraryEntry] {
        let machines = listing.machines.compactMap { item(for: $0, templates: templates) }
        let creations = listing.creations.map { item(for: $0, templates: templates) }
        return (machines + creations).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func item(for machine: ListedMachine, templates: [MachineTemplate]) -> LibraryEntry? {
        let status = machine.status
        let configuration = machine.configuration
        guard configuration != nil || !status.state.isFinal else { return nil }
        let template = configuration?.source.flatMap { source in templates.first { $0.id == source.image } }
        let state: State =
            switch status.state {
            case .starting: status.macOSWait.map(State.waitingToStart) ?? .starting
            case .running: .running
            case .paused: .paused(status.detail)
            case .stopping: .stopping
            case .stopped: .stopped
            case .failed: .failed(status.detail)
            case .suspended: .suspended(status.suspension, status.detail)
            }
        // A Windows machine is named by the edition chosen at its creation (ADR-0115).
        return LibraryEntry(
            id: status.id, name: status.name, system: configuration?.operatingSystem,
            systemTitle: configuration?.source?.windows?.editionName ?? template?.title,
            build: configuration?.source?.build, state: state, pauseReason: status.pauseReason,
            display: status.display ?? configuration?.display,
            worker: status.state.isFinal ? nil : status.workerProcessIdentifier, configuration: configuration,
            creation: nil, isInLibrary: configuration != nil,
            compaction: machine.compaction.map { LibraryEntry.Compaction(job: $0) }, ssh: machine.ssh,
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
