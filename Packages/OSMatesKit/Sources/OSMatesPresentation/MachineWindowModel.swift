import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The runner serves what the worker does itself; osmatesd, on the worker's own connection, what it owns (ADR-0048).
@MainActor
@Observable
public final class MachineWindowModel {
    public struct Timing: Sendable {
        // How long one request for the machine's events waits, and how long a start waits for the new worker.
        public var eventWait: Duration
        public var startWait: Duration
        // Windows' shut-down before Shut Down and Compact, read every `retry`.
        public var shutdownWait: Duration
        public var retry: Duration

        public init(
            eventWait: Duration = .seconds(30), startWait: Duration = .seconds(120),
            shutdownWait: Duration = .seconds(600), retry: Duration = .seconds(2)
        ) {
            self.eventWait = eventWait
            self.startWait = startWait
            self.shutdownWait = shutdownWait
            self.retry = retry
        }
    }

    public private(set) var report: MachineReport
    public private(set) var traits: MachineTraits
    // A Start from this window that waits for the machine to run in a new worker, and its wait for a machine to stop
    // while it has one (ADR-0104, ADR-0164).
    public private(set) var isStarting = false
    public private(set) var startWait: StartWait?
    // The workers whose failed start this window reported.
    @ObservationIgnored private var failedStarts: Set<Int32> = []

    public let spec: VirtualMachineSpec
    private let runner: VirtualMachineRunner
    private let service: any VirtualMachineService
    private let jobs: (any JobService)?
    private let worker: Int32
    private let timing: Timing
    private let discChoice: @Sendable (URL) throws -> URL

    // `origin` is known without osmatesd for an installation, from its assignment.
    public init(
        spec: VirtualMachineSpec, runner: VirtualMachineRunner, service: any VirtualMachineService,
        jobs: (any JobService)? = nil, worker: Int32, origin: MachineTraits.Origin? = nil, timing: Timing = Timing(),
        discChoice: @escaping @Sendable (URL) throws -> URL = { $0 }
    ) {
        self.discChoice = discChoice
        self.spec = spec
        self.runner = runner
        self.service = service
        self.jobs = jobs
        self.worker = worker
        self.timing = timing
        report = MachineReport(state: .starting, display: spec.display)
        traits = MachineTraits(
            engine: spec.boot.engine, system: spec.system, origin: origin, takesSound: spec.takesSound,
            acceleratedGraphics: spec.hasAcceleratedGraphics)
    }

    // What every title and sentence of the window names the machine by: the run's name until osmatesd gives it another
    // (ADR-0235).
    public var name: String {
        report.name ?? spec.name
    }

    public var commands: MachineCommands {
        MachineCommands(condition)
    }

    // The machine as the window's menus, toolbar and sheets judge it: its report with what osmatesd said of its origin,
    // a start and a disc change from here, and the disc osmatesd recorded once the run ended.
    public var condition: MachineCondition {
        var condition = MachineCondition(report, traits: traits, isStarting: isStarting)
        condition.isChangingDisc = condition.isChangingDisc || isChangingDisc
        condition.hasDisc = disc != nil
        return condition
    }

    // What the window's subtitle says of the guest's network while the machine runs (ADR-0078).
    public enum NetworkNotice: Hashable, Sendable {
        case noInternet
        case off
        // Its network access took its attachment off: until a restart by OSMates for an allowlist (ADR-0086).
        case offUntilRestart
        case blocked
    }

    public var networkNotice: NetworkNotice? {
        guard report.state == .running, let network = report.network else { return nil }
        switch network {
        case .off: return .off
        case .detached: return .offUntilRestart
        case .restricted(.blocked): return .blocked
        default: return network.warns ? .noInternet : nil
        }
    }

    // The run's path and what its policy did to it, which the Network Access menu and the subtitle follow; once the run
    // ended, what osmatesd recorded since.
    public var egress: EgressStatus? {
        guard report.state.isFinal, let recorded = recorded?.egress else { return report.egress }
        return recorded
    }

    public var egressMode: EgressMode {
        egress?.policy.mode ?? spec.egressPolicy.mode
    }

    // The clipboard's choice and channel: the run's, then osmatesd's record of the machine (ADR-0045).
    public var clipboard: ClipboardStatus? {
        guard report.state.isFinal, let recorded = recorded?.clipboard else { return report.clipboard }
        return recorded
    }

    // The machine's mute and microphone: the run's, then osmatesd's record, which a change from here or another surface
    // makes while the window waits (ADR-0099, ADR-0144).
    public var sound: SoundReport? {
        guard report.state.isFinal, let recorded = recorded?.sound else { return report.sound }
        return SoundReport(
            settings: recorded.settings, thisRun: recorded.thisRun, microphone: recorded.microphone,
            access: recorded.access, output: recorded.output?.device, input: recorded.input?.device)
    }

    // The machine's camera: the run's, then osmatesd's record once the run ended (ADR-0198).
    public var camera: CameraReport? {
        guard report.state.isFinal, let recorded = recorded?.camera else { return report.camera }
        return CameraReport(settings: recorded.settings, state: recorded.state, access: recorded.access)
    }

    // Choosing Allowed Destinations Only for a run on the direct path takes its network off until OSMates restarts it,
    // which the person is asked about first (ADR-0086 decision 6).
    public func asksBeforeLimiting(to mode: EgressMode) -> Bool {
        mode == .allowlist && report.egress?.run == .direct && spec.boot.engine == .virtualization
            && (report.state == .running || report.state == .paused)
    }

    public func setEgress(_ edit: EgressEdit) async throws -> EgressStatus? {
        try await change(.egress(edit)).egress
    }

    public func restart() async throws {
        _ = try await service.restartMachine(named: spec.id.description)
    }

    // A part left on comes back as the window's failure (ADR-0243).
    public func isolate(_ network: IsolationNetwork) async throws {
        let report = try await service.isolate(spec.id.description, network: network)
        if !report.failed.isEmpty {
            throw IsolationLeftOn(report: report)
        }
    }

    // The run's recent decisions, oldest first, for Network Activity.
    public func egressActivity() async -> [EgressRecord] {
        await runner.egressActivity()
    }

    // Network Activity's model, whose Allow… adds a rule through osmatesd as every change (ADR-0086 decision 15).
    public func networkActivity() -> NetworkActivityModel {
        NetworkActivityModel(
            read: { [weak self] in await self?.egressActivity() ?? [] },
            isLimited: { [weak self] in self?.egress?.run == .filtered },
            allow: { [weak self] rule in _ = try await self?.setEgress(.allow([rule])) })
    }

    // The spec's until the runner's first report says, and once the run ended osmatesd's record (ADR-0054).
    public var shortcuts: ShortcutProfile? {
        if report.state.isFinal, let configuration = recorded?.configuration {
            return ShortcutProfile.effective(configuration.shortcuts, for: spec.system)
        }
        return report.shortcuts ?? ShortcutProfile.effective(spec.shortcuts, for: spec.system)
    }

    // Returns once the machine has stopped and its last report is in. A report supersedes what a change from here
    // said, as after the guest's own eject.
    public func follow() async {
        for await report in await runner.reports() {
            self.report = report
            if recorded != nil { recorded = nil }
        }
    }

    // Whether the machine is the library's, and a throwaway clone, from osmatesd until it has said once.
    @discardableResult
    public func learnTraits() async throws -> MachineTraits.Origin {
        if let origin = traits.origin { return origin }
        let info = try await service.info(of: spec.id.description)
        let origin = info.configuration.map { MachineTraits.Origin.library(isEphemeral: $0.isEphemeral) } ?? .specFile
        traits.origin = origin
        traits.isAgentSandbox = info.configuration?.preset == .agentSandbox
        return origin
    }

    public func pause() async throws {
        try await runner.pause()
    }

    // A size the window asks for: nil when nothing changes or a later request replaced it.
    public func windowAsks(for display: DisplaySpec, on index: Int = 0) async -> DisplayResizeResult? {
        await runner.windowAsksForDisplay(display, display: index)
    }

    // Full Screen on All Displays: a port for each screen it fills, or nil to go back to the machine's count, and the
    // Mac's arrangement of them (ADR-0226).
    public func connectFullScreenDisplays(_ ports: Set<Int>?) async throws {
        try await runner.connectFullScreenDisplays(ports)
    }

    public func arrangeDisplays(_ arrangement: MacArrangement?) async {
        await runner.arrangeDisplays(arrangement)
    }

    // The clipboard carries the guest's changes to the Mac while the window is key (ADR-0045).
    public func windowBecameKey() async {
        await runner.windowBecameKey()
    }

    public func windowResignedKey() async {
        await runner.windowResignedKey()
    }

    // Inside the person's Edit > Paste, which read the Mac's pasteboard.
    public func paste(_ content: PastedContent) async {
        await runner.paste(content)
    }

    // Once the window shows none of the stopped machine's views.
    public func releaseMachine() async {
        await runner.releaseMachine()
    }

    // After its run ended, as one still starting that cannot be stopped (ADR-0078).
    public var machineIsRunning: Bool {
        get async { await runner.machineIsRunning }
    }

    public func resume() async throws {
        try await runner.resume()
    }

    // A throwaway clone with a workspace stops through osmatesd, whose stop takes the diff first and keeps the clone
    // when it cannot (ADR-0082 point 11).
    public func shutDown() async throws {
        if await stopsThroughOsmatesd() {
            _ = try await service.stop(spec.id, force: false, workspace: .take)
            return
        }
        try await runner.requestShutDown()
    }

    // Machine > Suspend and the Dock menu's: the window stays, and Start resumes the machine (ADR-0064).
    public func suspend() async throws {
        _ = try await runner.suspend(keepingWindow: true)
    }

    // The person's quit; the refusal can wait for the guest's agent, so only a plan that uses it reads it, and the
    // report is read again after it (ADR-0079 point 13).
    public func quitPlan(choice: QuitChoice) async -> QuitPlan {
        if case .plan(let plan) = QuitPolicy.draft(report, choice: choice, origin: .person) {
            return plan
        }
        let refusal = await runner.suspendRefusal()
        return QuitPolicy.plan(report, refusal: refusal, choice: choice, origin: .person)
    }

    // Returns once the machine ended; a suspend the person chose that fails throws and keeps it. The choice the person
    // asked to keep is kept only then, so a failed suspend asks again at the next quit (ADR-0091).
    public func quit(_ way: QuitWay, remembering preference: QuitPreference? = nil) async throws {
        let quit = Task { [runner] in
            try await runner.quit(way)
            preference?.remember(way == .shutDown ? .shutDown : .suspend)
        }
        quitting = quit
        try await quit.value
    }

    // The run can end before the quit that ended it returns: the worker waits here, and ends once the choice is kept.
    public func quitSettled() async {
        _ = try? await quitting?.value
    }

    @ObservationIgnored private var quitting: Task<Void, any Error>?

    // When osmatesd does not take it, the worker turns the machine off itself.
    public func forceStop() async {
        if await stopsThroughOsmatesd() {
            do {
                _ = try await service.stop(spec.id, force: true, workspace: .take)
                return
            } catch {}
        }
        await runner.forceStop()
    }

    private func stopsThroughOsmatesd() async -> Bool {
        guard case .library(isEphemeral: true) = try? await learnTraits() else { return false }
        return (try? await service.info(of: spec.id.description))?.configuration?.workspace != nil
    }

    public func send(_ keys: SendKeys) async throws {
        try await runner.perform([.press(keys.keystroke)], by: .window)
    }

    // osmatesd checks the change, the worker applies it, then osmatesd records it, as for `osmates vm set` (ADR-0045).
    public func setClipboard(_ sharing: ClipboardSharing) async throws {
        _ = try await change(.clipboard(sharing))
    }

    // The machine's mute and microphone, as from the Sound pane (ADR-0099).
    public func setMuted(_ muted: Bool) async throws {
        _ = try await change(.mute(muted))
    }

    public func setMicrophone(_ on: Bool) async throws {
        _ = try await change(.microphone(on))
    }

    // The machine's camera, as from the Devices pane (ADR-0198).
    public func setCamera(_ on: Bool) async throws {
        _ = try await change(.camera(on))
    }

    // How Command reaches a Windows or Linux guest from the window; the runner's report tells the window (ADR-0054).
    public func setShortcuts(_ profile: ShortcutProfile) async throws {
        _ = try await change(.shortcuts(profile))
    }

    // While the machine runs its reports carry a change; once the run ended the window shows what osmatesd answers.
    private func change(_ setting: MachineSettingChange) async throws -> MachineInfo {
        let request = nextRecordRequest()
        changesUnderWay += 1
        let info: MachineInfo
        do {
            info = try await service.change(setting, of: spec.id.description)
        } catch {
            await changeEnded()
            throw error
        }
        if report.state.isFinal, !show(info, answering: request) {
            // osmatesd serialized the changes in an order this window cannot tell.
            readsAfterChanges = true
        }
        await changeEnded()
        return info
    }

    private func changeEnded() async {
        changesUnderWay -= 1
        guard changesUnderWay == 0, readsAfterChanges else { return }
        readsAfterChanges = false
        await readRecord()
    }

    // A snapshot of a machine the person paused leaves memory out only when asked, and is crash-consistent then; a
    // stopped one's saves its disks.
    public func takeSnapshot(named name: String?, includingMemory: Bool, force: Bool = false) async throws
        -> SnapshotRecord
    {
        try await service.createSnapshot(
            of: spec.id.description, named: name, includingMemory: includingMemory, force: force)
    }

    // The worker keeps its window once the machine stops, so the wait runs on here (ADR-0053).
    public func shutDownAndCompact() async throws {
        guard let jobs else { return }
        try await shutDown()
        _ = try await CompactionAfterShutDown.start(
            of: spec.id.description, named: name, service: service, jobs: jobs, waiting: timing.shutdownWait,
            every: timing.retry)
    }

    // The names the sheet keeps a new snapshot from; none when osmatesd does not answer, which then refuses a taken one.
    public func snapshotNames() async -> Set<String> {
        guard let info = try? await service.info(of: spec.id.description) else { return [] }
        return Set(info.snapshots.map(\.name))
    }

    // Take Snapshot's sheet over the machine as it is now; the window passes it the machine's changes while it shows.
    public func snapshotSheet() -> SnapshotSheetModel {
        SnapshotSheetModel(condition: condition) { [weak self] name, memory in
            _ = try await self?.takeSnapshot(named: name, includingMemory: memory)
        } names: { [weak self] in
            await self?.snapshotNames() ?? []
        }
    }

    // A library machine's snapshots and settings are the app's windows (ADR-0079).
    public var hasLibraryWindows: Bool {
        if case .library = traits.origin { true } else { false }
    }

    // The person's click, scroll or key in the display counts for the lease that starts next, and takes the machine
    // from an agent that drives it (ADR-0077 point 9).
    public func personUsedWindow() async {
        await runner.personUsedWindow()
    }

    // Take Control: the runner stops the agent's input before osmatesd hears of it (ADR-0085).
    public func takeControl() async {
        await runner.personTookControl()
    }

    // Resume Agent and End Agent Session, as `osmates vm control` does.
    public func resumeAgent() async throws {
        _ = try await service.control(.resume, of: spec.id.description)
    }

    public func endAgentSession() async throws {
        _ = try await service.control(.end, of: spec.id.description)
    }

    // Closing only hides the window; a run's throwaway clone osmatesd kept for the person goes then (ADR-0085).
    public func windowShown() async {
        await runner.windowShown()
    }

    public func windowClosed() async {
        await runner.personClosedWindow()
    }

    // The snapshot Undo Agent Session returns to, and what the revert saves first, for its question (ADR-0079).
    public struct SessionUndo: Sendable {
        public var snapshot: SnapshotRecord
        public var savedFirst: SavedBeforeRevert?
    }

    public func sessionUndo() async throws -> SessionUndo? {
        let info = try await service.info(of: spec.id.description)
        return info.sessionSnapshot.map { SessionUndo(snapshot: $0, savedFirst: SnapshotsModel.savedFirst(by: info)) }
    }

    // A refusal for a newer session snapshot asks the person again, about that one (ADR-0077 point 10).
    public func undoAgentSession(from way: SessionUndo, confirming confirm: (SessionUndo) async -> Bool) async throws {
        var way = way
        while await confirm(way) {
            do {
                _ = try await service.undoAgentSession(of: spec.id.description, expecting: way.snapshot.id)
                return
            } catch let error as ServiceError where error.encodedCase == .sessionSnapshotChanged {
                guard let next = try await sessionUndo(), next.snapshot.id != way.snapshot.id else { throw error }
                way = next
            }
        }
    }

    // MARK: - USB devices (ADR-0191)

    // The run's devices, which its report carries; none outside a run.
    public var usb: USBDeviceListing? {
        report.state.isFinal ? nil : report.usb
    }

    // Through osmatesd, as `osmates vm usb` does, so that the machine remembers the device.
    public func attachUSB(_ entry: USBDeviceEntry) async throws {
        _ = try await service.attachUSB(Self.selector(for: entry, among: usb?.devices ?? []), to: spec.id.description)
    }

    public func detachUSB(_ entry: USBDeviceEntry) async throws {
        _ = try await service.detachUSB(Self.selector(for: entry, among: usb?.devices ?? []), from: spec.id.description)
    }

    // One of two devices of a model by its serial.
    static func selector(for entry: USBDeviceEntry, among entries: [USBDeviceEntry]) -> USBDeviceSelector {
        let device = entry.device
        let twins = entries.filter { $0.device.vendorID == device.vendorID && $0.device.productID == device.productID }
        return USBDeviceSelector(
            vendorID: device.vendorID, productID: device.productID, serial: twins.count > 1 ? device.serial : nil)
    }

    // MARK: - Discs (ADR-0152)

    // The disc in drive 1: the run's while it runs, and once it ended what osmatesd recorded since, from here, the
    // library or the command line.
    public var disc: URL? {
        guard report.state.isFinal, let recorded else { return report.discDrives?.first?.disc }
        return recorded.discDrives?.first?.disc
    }

    // osmatesd's record of the machine once the run ended and it answered; nil leaves the run's last report.
    private var recorded: MachineInfo?
    // osmatesd's reads do not wait for its changes: a read that began before a change answered must not replace that
    // answer, and one asked while a change is under way waits for it to end.
    @ObservationIgnored private var recordRequests: UInt64 = 0
    @ObservationIgnored private var recordShown: UInt64 = 0
    @ObservationIgnored private var changesUnderWay = 0
    @ObservationIgnored private var readsAfterChanges = false
    public private(set) var isChangingDisc = false

    // The file as chosen: a link or an alias is refused, and the rest of its path resolved, before it is sent.
    public func insertDisc(_ file: URL) async throws {
        try await changeDisc(.insert(try discChoice(file), drive: 1, force: false))
    }

    public func ejectDisc() async throws {
        try await changeDisc(.eject(drive: 1, force: false))
    }

    // Through osmatesd, as `osmates vm disc` does: the running machine's worker changes it, a shut-down one's is
    // recorded.
    public func changeDisc(_ disc: DiscChange) async throws {
        isChangingDisc = true
        defer { isChangingDisc = false }
        _ = try await change(.disc(disc))
    }

    // What the window does of a failure's actions; the others are words (ADR-0104). A page opens in the browser,
    // Account Settings… opens Settings > Account in the app (ADR-0164 point 18), and Insert Disc… the window's Open
    // panel (ADR-0204).
    public static let windowActions: Set<RecoveryAction.Kind> = [
        .start, .startFromDisk, .changeDiscAnyway, .insertDisc, .openPage, .accountSettings, .compactDisk,
        .goAheadWhileRunning,
    ]

    // A model without jobs, as in tests, offers no compaction.
    public func recoverable(title: String, _ error: any Error) -> RecoverableFailure {
        RecoverableFailure(
            title: title, error: error,
            performing: jobs == nil ? Self.windowActions.subtracting([.compactDisk]) : Self.windowActions)
    }

    // A failure's action, run from the window: a start, once without its network or waiting in line, or a start from
    // the disk, which the window confirmed, as the window's own Start does.
    public func perform(_ action: RecoveryAction, forThePerson: Bool) async throws -> Int32? {
        if case .changeDiscAnyway(_, let change) = action {
            try await changeDisc(change)
            return nil
        }
        return switch action {
        case .start(_, let withoutNetwork, let queue):
            try await start(forThePerson: forThePerson, withoutNetwork: withoutNetwork, queue: queue)
        case .startFromDisk(_, let inRecovery):
            try await start(forThePerson: forThePerson, fromDisk: true, inRecovery: inRecovery)
        default:
            nil
        }
    }

    // Starts the stopped machine in a new worker and returns that worker once the machine runs in it; without its
    // network for that run only (ADR-0078), after a wait in line (ADR-0104), from its disk once its saved memory is
    // discarded, or in macOS Recovery (ADR-0237). For a window the person came to, osmatesd shows the new worker's
    // window for them; one it does not reach waits for a click (ADR-0074). A wait that ends without a start, as Cancel
    // Start, throws CancellationError.
    public func start(
        forThePerson: Bool, withoutNetwork: Bool = false, queue: Bool = false, fromDisk: Bool = false,
        basicDisplay: Bool = false, inRecovery: Bool = false
    ) async throws -> Int32 {
        isStarting = true
        defer {
            isStarting = false
            startWait = nil
        }
        let since = try await latestEvent()
        if fromDisk {
            _ = try await service.stop(spec.id, force: false, workspace: .take, discardingMemory: true)
        }
        switch try await learnTraits() {
        case .library(isEphemeral: false):
            let status = try await service.startMachine(
                named: spec.id.description,
                options: StartOptions(
                    withoutNetwork: withoutNetwork, queue: queue, basicDisplay: basicDisplay, inRecovery: inRecovery))
            startWait = status.startWait
        case .library(isEphemeral: true):
            throw ServiceError.noSuchMachine(spec.name)
        case .specFile:
            var spec = spec
            let resumes = report.state == .suspended && spec.suspension != nil && !fromDisk
            spec.savedState = resumes ? .suspension : nil
            if withoutNetwork {
                spec.network = nil
            }
            _ = try await service.start(spec)
        case .installation:
            throw ServiceError.creationExists(spec.name, interrupted: false)
        }
        let worker = try await runsElsewhere(after: since, within: timing.startWait)
        if forThePerson {
            try? await service.showWindow(of: spec.id)
        }
        return worker
    }

    // Cancel Start: a stop takes the waiting start out of the line, and the start ends without a worker.
    public func cancelStart() async throws {
        guard startWait != nil else { return }
        try await service.stop(spec.id)
    }

    // Returns once the machine is no longer this window's: another worker took it, as after a start from the CLI, and
    // runs it or ended its start there, or it left the library. A Start from here hands over or says why itself.
    // Meanwhile its drive, sound, clipboard, keyboard shortcuts and network access follow osmatesd's record, which a
    // change from the library or the command line makes, and the record of the run's last disc event.
    public func waitUntilReplaced() async throws {
        var sequence = try await latestEvent()
        await readRecord()
        while true {
            let status = try await service.virtualMachines().first { $0.id == spec.id }
            if !isStarting, let status, let pid = status.workerProcessIdentifier, pid != worker,
                !failedStarts.contains(pid), status.state != .starting
            {
                return
            }
            let events = try await service.events(after: sequence, of: spec.id.description, waiting: timing.eventWait)
            if events.contains(where: { $0.kind == .deleted }) { return }
            if events.contains(where: { Self.changesRecord($0.kind) }) {
                await readRecord()
            }
            sequence = events.last?.sequence ?? sequence
            try Task.checkCancellation()
        }
    }

    private static func changesRecord(_ kind: VirtualMachineEvent.Kind) -> Bool {
        switch kind {
        case .settingsChanged, .discInserted, .discEjected, .discUnavailable: true
        default: false
        }
    }

    // An answer that does not come keeps what shows.
    private func readRecord() async {
        guard changesUnderWay == 0 else {
            readsAfterChanges = true
            return
        }
        let request = nextRecordRequest()
        guard let info = try? await service.info(of: spec.id.description) else { return }
        show(info, answering: request)
    }

    private func nextRecordRequest() -> UInt64 {
        recordRequests += 1
        return recordRequests
    }

    // False for an answer to a request older than the one shown.
    @discardableResult
    private func show(_ info: MachineInfo, answering request: UInt64) -> Bool {
        guard request > recordShown else { return false }
        recordShown = request
        recorded = info
        return true
    }

    private func latestEvent() async throws -> UInt64? {
        try await service.events(after: nil, of: spec.id.description, waiting: .zero).last?.sequence
    }

    // A wait in line counts for nothing; one that ends unlaunched leaves the last run's record, maybe of this worker.
    private func runsElsewhere(after sequence: UInt64?, within limit: Duration?) async throws -> Int32 {
        var deadline = limit.map { ContinuousClock.now + $0 }
        var sequence = sequence
        var waited = startWait != nil
        while true {
            let status = try await service.virtualMachines().first { $0.id == spec.id }
            startWait = status?.startWait
            if status?.startWait != nil {
                waited = true
                deadline = limit.map { ContinuousClock.now + $0 }
            } else if waited, let status, status.state.isFinal,
                status.workerProcessIdentifier == nil || status.workerProcessIdentifier == worker
            {
                if let failure = status.failure { throw ServiceFailure(explanation: failure) }
                throw CancellationError()
            }
            if let status, let pid = status.workerProcessIdentifier, pid != worker {
                switch status.state {
                case .running, .paused: return pid
                case .failed:
                    failedStarts.insert(pid)
                    throw ServiceFailure(
                        explanation: status.failure
                            ?? Explanation(problem: status.detail ?? "The machine failed to start."))
                // A resume whose memory did not load leaves the machine suspended, with why.
                case .suspended:
                    failedStarts.insert(pid)
                    throw ServiceFailure(
                        explanation: status.failure
                            ?? Explanation(problem: status.detail ?? "The machine stayed suspended."))
                case .starting, .stopping, .stopped, .offline: break
                }
            }
            if let deadline, ContinuousClock.now >= deadline {
                throw ServiceError.launchFailed("The machine did not start within \(limit ?? .zero).")
            }
            // Its place in line changes without an event.
            let eventWait = startWait == nil ? timing.eventWait : min(timing.eventWait, .seconds(2))
            let wait = deadline.map { min(eventWait, max(.zero, $0 - .now)) } ?? eventWait
            let events = try await service.events(after: sequence, of: spec.id.description, waiting: wait)
            sequence = events.last?.sequence ?? sequence
            try Task.checkCancellation()
        }
    }
}
