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
        case processors, memory, processorName, display, network, clipboard, policy, recording, mute, microphone
        case keepsMacAwake, startsAtLogin, rosetta, egress, restart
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
        public var share: SharedFolder
        public var isApplying: Bool
        public var problem: String?
        // Why the guest has not mounted it, on Virtualization.framework (ADR-0082).
        public var unmounted: String?

        public var id: String { share.name.lowercased() }
    }

    // A lower keep deletes snapshots at once, so the window asks first.
    public struct KeepConfirmation: Hashable, Sendable {
        public var policy: SnapshotPolicy
        public var deletes: Int

        public init(policy: SnapshotPolicy, deletes: Int) {
            self.policy = policy
            self.deletes = deletes
        }
    }

    public let machine: VirtualMachineID
    public private(set) var info: MachineInfo? {
        didSet {
            if let info { storage.update(info) }
            // A link or the last pane may name the Sound pane for a machine without sound.
            if pane == .sound, info?.configuration != nil, !hasSound { pane = .hardware }
        }
    }
    // The Storage pane's disk growth (ADR-0088).
    public let storage: DiskGrowthModel
    public private(set) var limits: ResourceLimits?
    // The library's networks of a kind the machine can join, and its own (ADR-0148). One a spec file's machine runs
    // with settings of its own would refuse this machine at its start.
    public func knownNetworks(_ mode: NetworkSpec.Mode) -> [String] {
        var names = Set(libraryNetworks.filter { $0.spec.mode == mode && $0.spec.isPlain }.map(\.spec.name))
        if let own = network.network, own.mode == mode {
            names.insert(own.name)
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    public private(set) var snapshots: [SnapshotDetails] = []
    // Show Recordings is off until the machine has one (ADR-0107 point 6).
    public private(set) var hasRecordings = false
    // The Agents pane's clients that may use the machine, and its creator's access (ADR-0107 point 6).
    public let agents: PermissionsModel?
    public private(set) var errors: [Field: any Error] = [:]
    public private(set) var applying: Set<Field> = []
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
    public var pane: MachineSettingsPane {
        didSet { memory.remember(pane, of: machine) }
    }

    private let service: any VirtualMachineService
    private let recordings: (any RecordingService)?
    // osmatesd's LaunchAgent and the login job, which Start at Login needs (ADR-0123 point 2).
    private let registration: ServiceRegistration?
    private let memory: MachineSettingsMemory
    private let timing: Timing
    private var lastSequence: UInt64?
    private var startedAt: Date?
    private var libraryNetworks: [KnownNetwork] = []

    // A pane a link asks for wins over the one the person left the window on.
    public init(
        machine: VirtualMachineID, service: any VirtualMachineService, jobs: any JobService,
        memory: MachineSettingsMemory, requestedPane: MachineSettingsPane? = nil, timing: Timing = Timing(),
        recordings: (any RecordingService)? = nil, access: (any AgentAccessService)? = nil,
        registration: ServiceRegistration? = nil
    ) {
        self.machine = machine
        agents = access.map { PermissionsModel(access: $0) }
        storage = DiskGrowthModel(machine: machine, jobs: jobs)
        self.service = service
        self.recordings = recordings
        self.registration = registration
        self.memory = memory
        self.timing = timing
        pane = requestedPane ?? memory.lastPane(of: machine) ?? .hardware
        if let requestedPane {
            memory.remember(requestedPane, of: machine)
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

    public var configuration: MachineConfiguration? {
        info?.configuration
    }

    public var name: String {
        configuration?.name ?? info?.status.name ?? machine.description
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

    private func reload() async throws {
        let info = try await service.info(of: machine.description)
        self.info = info
        guard info.configuration != nil else { return }
        limits = try await service.resourceLimits(of: machine.description)
        snapshots = try await service.snapshots(of: machine.description, includingReclaimableBytes: true)
        await refreshRecordings()
        await agents?.load()
        libraryNetworks = try await service.library().networks
    }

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
                    try await reload()
                }
            } catch {
                return
            }
        }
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

    // Processors, memory, the processor's name, the network and Rosetta change only while the machine is stopped.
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
        await change(.cpuCount(count), field: .processors)
    }

    // A text field's value, on Return or when it loses focus.
    public func commitMemory(_ text: String) async {
        guard let bytes = ByteSizeInput.memory(text) else {
            errors[.memory] = SettingsInputProblem.memory(text)
            return
        }
        await setMemory(bytes)
    }

    public func setMemory(_ bytes: UInt64) async {
        guard bytes != configuration?.memorySize else {
            errors[.memory] = nil
            return
        }
        await change(.memorySize(bytes), field: .memory)
    }

    // Only an engine machine has a processor to name (ADR-0096).
    public var processorName: String? {
        configuration?.processor?.name
    }

    // A text field's value, on Return or when it loses focus.
    public func commitProcessorName(_ text: String) async {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != processorName else {
            errors[.processorName] = nil
            return
        }
        await change(.processorName(name), field: .processorName)
    }

    // The memory one step up or down, to a whole GiB, within the range.
    public func steppedMemory(by steps: Int) -> UInt64 {
        let gibibyte: UInt64 = 1 << 30
        let current = configuration?.memorySize ?? memoryRange.lowerBound
        let whole = steps > 0 ? current / gibibyte : (current + gibibyte - 1) / gibibyte
        let bytes = UInt64(max(Int64(whole) + Int64(steps), 0)) * gibibyte
        return min(max(bytes, memoryRange.lowerBound), memoryRange.upperBound)
    }

    // MARK: - Display (ADR-0044)

    // Sizes that fit a screen of `width` by `height` points at the machine's scale.
    public func displaySizes(screenWidth width: Int, screenHeight height: Int) -> [DisplaySpec] {
        guard let configuration, let display = configuration.display else { return [] }
        return DisplayPreset.sizes(
            engine: configuration.engine, system: configuration.operatingSystem, scale: display.scale,
            fittingPoints: width, height: height)
    }

    // Retina, two pixels a point, on Windows, whose engine takes a new scale and Windows at its next sign-in. A macOS
    // machine's window sets its own scale (ADR-0048).
    public var offersRetina: Bool {
        configuration.map { $0.engine == .hypervisor && $0.operatingSystem == .windows } ?? false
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

    // The Custom… sheet's fields, at the display's scale.
    public func commitDisplay(width: String, height: String) async {
        guard let pixelsWide = Int(width.trimmingCharacters(in: .whitespaces)),
            let pixelsHigh = Int(height.trimmingCharacters(in: .whitespaces))
        else {
            errors[.display] = SettingsInputProblem.displaySize(width: width, height: height)
            return
        }
        await setDisplay(width: pixelsWide, height: pixelsHigh, scale: configuration?.display?.scale ?? 1)
    }

    public func setDisplay(width: Int, height: Int, scale: Int) async {
        applying.insert(.display)
        defer { applying.remove(.display) }
        do {
            _ = try await service.resizeDisplay(of: machine.description, width: width, height: height, scale: scale)
            errors[.display] = nil
            try await reload()
        } catch {
            errors[.display] = error
        }
    }

    // MARK: - Network (ADR-0010, ADR-0148)

    public var network: NetworkChoice {
        NetworkChoice(configuration?.network)
    }

    public func setNetwork(_ choice: NetworkChoice) async {
        guard choice != network else { return }
        await change(.network(choice), field: .network)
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

    // The words under the mode picker, by the machine's engine, state and path: when a change applies, then on
    // Virtualization.framework what Allowed Destinations Only costs, before it is chosen too.
    public var egressFooter: [String] {
        let name = self.name
        var lines: [String] = []
        if egress.slowUntilRestart {
            lines.append(String(localized: "\(name) gets its full speed back when it restarts."))
        } else if egress.restartNeeded {
            lines.append(String(localized: "\(name)’s network is off until OSMates restarts it."))
        } else if !isRunning, configuration?.egressPolicy != .open {
            lines.append(String(localized: "Takes effect when \(name) starts."))
        }
        if configuration?.engine == .virtualization {
            lines.append(
                egress.policy.mode == .allowlist
                    ? String(localized: "Every packet of \(name) goes through OSMates. \(relayCost)")
                    : String(
                        localized:
                            "With Allowed Destinations Only, every packet of \(name) goes through OSMates. \(relayCost)"
                    ))
        }
        // What it reaches of this Mac, by the run's path rather than the policy alone (ADR-0153 point 11).
        let reach = egress.macReachLines
        if isRunning, let now = reach.now {
            lines.append(Self.sentence(now))
            if let next = reach.atNextStart {
                lines.append(String(localized: "After a restart: \(Self.sentence(next))"))
            }
        } else if !isRunning {
            lines.append(String(localized: "When it starts: \(Self.sentence(egress.macReach(atNextStart: true)))"))
        }
        return lines
    }

    static func sentence(_ reach: MacReach) -> String {
        switch reach {
        case .allButLoopback: String(localized: "It reaches this Mac’s services at every address but loopback.")
        case .onlyHostRules: String(localized: "It reaches this Mac only through its host rules, never its loopback.")
        case .none: String(localized: "It reaches none of this Mac’s services.")
        case .kernel:
            String(
                localized:
                    "macOS drops its packets to 127.0.0.0/8, but services on ::1 can receive its datagrams and services on other loopback addresses its connections."
            )
        }
    }

    // What the relay costs a Virtualization.framework machine, measured with the filter (ADR-0086 decision 6).
    public var relayCost: String {
        String(
            localized:
                "Between \(name) and this Mac that is about a sixth of the usual speed, and downloads use more of the Mac’s processor."
        )
    }

    // The footer offers a restart: to apply a waiting allowlist, or for full speed after Open.
    public var offersRestart: Bool {
        isRunning && configuration != nil && (egress.restartNeeded || egress.slowUntilRestart)
    }

    public func setEgressMode(_ mode: EgressMode) async {
        guard mode != egress.policy.mode else { return }
        await change(.egress(.mode(mode)), field: .egress)
    }

    public func allow(_ rule: EgressRule) async {
        await change(.egress(.allow([rule])), field: .egress)
    }

    public func remove(_ rules: [EgressRule]) async {
        await change(.egress(.remove(rules)), field: .egress)
    }

    public func setPreset(_ preset: EgressPreset, on: Bool) async {
        let rule = (try? EgressRule(transport: nil, destination: .preset(preset)))
        guard let rule else { return }
        await change(.egress(on ? .allow([rule]) : .remove([rule])), field: .egress)
    }

    public func usesPreset(_ preset: EgressPreset) -> Bool {
        egress.policy.rules.contains { $0.preset == preset }
    }

    // The rules a person wrote, without the presets the switches show.
    public var egressRules: [EgressRule] {
        egress.policy.rules.filter { $0.preset == nil }
    }

    public func restart() async {
        applying.insert(.restart)
        defer { applying.remove(.restart) }
        do {
            _ = try await service.restartMachine(named: machine.description)
            errors[.restart] = nil
            try await reload()
        } catch let error as ServiceError {
            errors[.restart] = error
        } catch {
            failure = error
        }
    }

    // MARK: - Forwards (ADR-0084)

    // The worker's while the machine runs, else the configuration's.
    public var forwards: [ForwardStatus] {
        info?.forwards ?? []
    }

    // MARK: - Sharing (ADR-0043, ADR-0045)

    public var offersClipboard: Bool {
        configuration?.operatingSystem == .windows
    }

    public func setClipboard(_ sharing: ClipboardSharing) async {
        await change(.clipboard(sharing), field: .clipboard)
    }

    // Every library machine has a share device: the engine's, or Virtualization.framework's (ADR-0082).
    public var offersShares: Bool {
        configuration != nil
    }

    // What the worker serves while the machine runs, else the configuration's; the one being added last.
    public var shares: [ShareRow] {
        var rows: [ShareRow] =
            if let served = info?.shares, isRunning {
                served.map {
                    ShareRow(share: $0.share, isApplying: false, problem: $0.problem, unmounted: $0.unmounted)
                }
            } else {
                (configuration?.shares ?? []).map { ShareRow(share: $0, isApplying: false, problem: nil) }
            }
        for index in rows.indices where applying.contains(.share(rows[index].id)) {
            rows[index].isApplying = true
        }
        if let adding = addingShare, !rows.contains(where: { $0.id == adding.name.lowercased() }) {
            rows.append(ShareRow(share: adding, isApplying: true, problem: nil))
        }
        return rows
    }

    // The folder's name, made unique among the machine's shares.
    public func shareName(for folder: URL) -> String {
        let base = folder.lastPathComponent.isEmpty ? "Share" : folder.lastPathComponent
        let taken = Set(shares.map(\.id))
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
        defer { addingShare = nil }
        await change(.share(share), field: .newShare)
    }

    public func removeShare(_ name: String) async {
        await change(.unshare(name: name), field: .share(name.lowercased()))
    }

    // The share again with the flag, which the worker switches live.
    public func setReadOnly(_ readOnly: Bool, of name: String) async {
        guard var share = shares.first(where: { $0.id == name.lowercased() })?.share else { return }
        share.readOnly = readOnly
        await change(.share(share), field: .share(name.lowercased()))
    }

    // MARK: - Snapshots (ADR-0079)

    public var policy: SnapshotPolicy {
        configuration?.snapshotPolicy ?? .standard
    }

    // What automatic snapshots take, at least.
    public var automaticSnapshotsSize: UInt64 {
        snapshots.filter { $0.record.origin.isAutomatic }.compactMap(\.reclaimableBytes).reduce(0, +)
    }

    // A lower keep asks first, with how many snapshots go.
    public func setPolicy(_ policy: SnapshotPolicy) async {
        let deletes = policy.prunable(snapshots.map(\.record)).count
        if policy.keep < self.policy.keep, deletes > 0 {
            keepConfirmation = KeepConfirmation(policy: policy, deletes: deletes)
            return
        }
        await change(.snapshotPolicy(policy), field: .policy)
    }

    public func confirmKeep() async {
        guard let confirmation = keepConfirmation else { return }
        keepConfirmation = nil
        await change(.snapshotPolicy(confirmation.policy), field: .policy)
    }

    // MARK: - Rosetta (ADR-0134)

    // What the Hardware pane adds under Rosetta's caption: the Mac lacks it, a suspension that has it cannot resume, or
    // the guest did not set it up.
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
        await change(.rosetta(on), field: .rosetta)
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

    // MARK: - Sound (ADR-0099, ADR-0144)

    // Engine and macOS machines have the sound device; Linux machines on Virtualization.framework get it with LX-08.
    public var hasSound: Bool {
        configuration?.takesSound == true
    }

    // The worker's while the machine runs, else the configuration's; a machine without them is quiet.
    public var sound: SoundStatus? {
        guard hasSound else { return nil }
        return info?.sound ?? SoundStatus(settings: configuration?.sound ?? .quiet)
    }

    // A Virtualization machine's streams hold for the run.
    public var soundAppliesAtNextStart: Bool {
        hasSound && configuration?.engine == .virtualization
    }

    // What this run plays and records, while it is not what the settings now give a start without a lease.
    public var soundOfThisRun: FrameworkSound? {
        guard let sound, let thisRun = sound.thisRun, !thisRun.follows(sound.settings) else { return nil }
        return thisRun
    }

    public func setMuted(_ muted: Bool) async {
        await change(.mute(muted), field: .mute)
    }

    public func setMicrophone(_ on: Bool) async {
        await change(.microphone(on), field: .microphone)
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
        await change(.keepsMacAwake(on), field: .keepsMacAwake)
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
        await change(.startsAtLogin(on), field: .startsAtLogin)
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
        await change(.recording(setting), field: .recording)
    }

    // A recording opens with an agent's session, which no machine event tells, so the pane asks when it shows.
    public func refreshRecordings() async {
        let listed = try? await recordings?.recordings(machine: machine.description)
        hasRecordings = listed?.isEmpty == false
    }

    // MARK: - Changes

    private func change(_ change: MachineSettingChange, field: Field) async {
        applying.insert(field)
        defer { applying.remove(field) }
        do {
            info = try await service.change(change, of: machine.description)
            errors[field] = nil
            if case .snapshotPolicy = change {
                snapshots = try await service.snapshots(of: machine.description, includingReclaimableBytes: true)
            }
        } catch let error as ServiceError {
            errors[field] = error
        } catch {
            failure = error
        }
    }

    public func error(of field: Field) -> (any Error)? {
        errors[field]
    }
}

// The pane each machine's Settings window last showed, which outlives the window, kept in the user's defaults
// (ADR-0079).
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

// A field's text that is not a value of its kind.
public enum SettingsInputProblem: Error, Hashable, Sendable {
    case memory(String)
    case diskSize(String)
    case displaySize(width: String, height: String)
}

// Memory or a disk as a person types it: a number of GB, or with GB or MB, rounded to whole MiB.
public enum ByteSizeInput {
    public static func memory(_ text: String) -> UInt64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).uppercased()
        let gibibyte = Double(UInt64(1) << 30)
        let mebibyte = Double(UInt64(1) << 20)
        let units: [(suffix: String, scale: Double)] = [
            ("GIB", gibibyte), ("GB", gibibyte), ("G", gibibyte), ("MIB", mebibyte), ("MB", mebibyte), ("M", mebibyte),
        ]
        var number = trimmed
        var scale = gibibyte
        for unit in units where trimmed.hasSuffix(unit.suffix) {
            number = String(trimmed.dropLast(unit.suffix.count)).trimmingCharacters(in: .whitespaces)
            scale = unit.scale
            break
        }
        guard let value = Double(number), value > 0, value.isFinite else { return nil }
        let mebibytes = (value * scale / mebibyte).rounded()
        guard mebibytes >= 1, mebibytes < Double(UInt64.max >> 21) else { return nil }
        return UInt64(mebibytes) << 20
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

    // The Agents window's section and machine, which the window takes once it shows (ADR-0107 point 1).
    public private(set) var agents: AgentsSection.Request?

    public func requestAgents(_ section: AgentsSection, machine: VirtualMachineID? = nil) {
        agents = AgentsSection.Request(section: section, machine: machine)
    }

    public func takeAgents() -> AgentsSection.Request? {
        defer { agents = nil }
        return agents
    }

    // Help > Welcome to OSMates, which the library window takes as its sheet (ADR-0106).
    public private(set) var welcome = false

    public func requestWelcome() {
        welcome = true
    }

    public func takeWelcome() -> Bool {
        defer { welcome = false }
        return welcome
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
