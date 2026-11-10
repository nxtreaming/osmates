import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

// One machine described once and read by both surfaces that know machines: the library, through osmatesd's listing as
// `LibraryEntry.items` builds it, and the machine's window, through its runner's report and its traits.
struct MachineScenario: Sendable, CustomTestStringConvertible {
    enum Agent: Sendable {
        case driving, paused
    }

    var state: VirtualMachineState = .running
    var pause: PauseReason?
    // Nil while the window has not heard from osmatesd; the library always knows.
    var origin: MachineTraits.Origin? = .library(isEphemeral: false)
    var system: GuestOperatingSystem = .linux
    var hasDisplay = true
    var hasWorker = true
    var canSuspend = false
    var agent: Agent?
    var canUndo = false
    var isCompacting = false
    var isExporting = false
    // A stop whose workspace diff was not taken keeps a temporary machine (ADR-0082 point 11).
    var keepsWorkspace = false
    var waitsInLine = false
    // The window's own: a start it waits for, a snapshot or a disc change under way, and what its run takes.
    var isStarting = false
    var isTakingSnapshot = false
    var isChangingDisc = false
    var takesDiscs = true
    var hasDiscDrive = true
    var disc: URL?
    var label = ""
    // A library machine kept as a template (ADR-0161).
    var isTemplate = false

    var testDescription: String {
        label.isEmpty ? "\(state) \(String(describing: origin))" : label
    }

    static let display = DisplaySpec(width: 1280, height: 800)
    static let lease = MachineLease(
        machine: VirtualMachineID(),
        holder: LeaseHolder(
            session: .process(MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 100))),
            clientKey: "claude", name: "claude-code", displayName: "“claude-code” by Anthropic PBC"),
        acquiredAt: Date(timeIntervalSince1970: 2_000_000_000))

    var engine: VirtualMachineEngineKind {
        system == .windows ? .hypervisor : .virtualization
    }

    // Nil for a machine the listing leaves out: a stopped spec-file machine, or the window of an installation, whose
    // creation the library lists as a creation.
    var entry: LibraryEntry? {
        if origin == .installation || (origin == .specFile && state.isFinal) { return nil }
        let id = VirtualMachineID()
        let control = agent.map {
            ControlSummary(holder: "“claude-code” by Anthropic PBC", name: "claude-code", isPaused: $0 == .paused)
        }
        let status = VirtualMachineStatus(
            id: id, name: "dev", state: state, workerProcessIdentifier: state.isFinal || !hasWorker ? nil : 7,
            detail: pause?.description, pauseReason: pause, display: hasDisplay ? Self.display : nil,
            control: control, startWait: waitsInLine ? StartWait(running: ["mac1", "mac2"], place: 1) : nil,
            canSuspend: canSuspend)
        var configuration: MachineConfiguration?
        if case .library(let isEphemeral) = origin {
            configuration = MachineConfiguration(
                id: id, name: "dev", operatingSystem: system, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                network: nil, display: hasDisplay ? Self.display : nil, account: GuestAccount(user: "ana"),
                isEphemeral: isEphemeral)
            configuration?.disc = disc
            configuration?.templateSince = isTemplate ? Date(timeIntervalSince1970: 1_800_000_000) : nil
            if keepsWorkspace {
                configuration?.workspace = WorkspaceRecord(
                    folder: "/Users/ana/src", guestPath: "/home/ana/src", isGitWorkTree: true, files: 1, bytes: 1,
                    outstanding: "the agent did not answer within 10 seconds")
            }
        }
        let listed = ListedMachine(
            status: status, configuration: configuration, compaction: isCompacting ? JobID() : nil)
        var entry = LibraryEntry.items(from: LibraryListing(machines: [listed], creations: []), templates: []).first
        if isExporting {
            entry?.export = LibraryEntry.Export(job: JobID())
        }
        return entry
    }

    var report: MachineReport {
        var lease = Self.lease
        if agent == .paused {
            lease.pausedSince = Date(timeIntervalSince1970: 2_000_000_100)
        }
        return MachineReport(
            state: state, pauseReason: pause, display: hasDisplay ? Self.display : nil,
            isTakingSnapshot: isTakingSnapshot, control: agent.map { _ in ControlState(lease, canUndo: canUndo) },
            canSuspend: canSuspend, discDrives: hasDiscDrive ? [DiscDrive(disc: disc)] : [], takesDiscs: takesDiscs,
            isChangingDisc: isChangingDisc)
    }

    var traits: MachineTraits {
        MachineTraits(engine: engine, system: system, origin: origin)
    }

    var commands: MachineCommands {
        MachineCommands(report, traits: traits, isStarting: isStarting)
    }

    var libraryCondition: MachineCondition? {
        entry?.condition
    }

    var windowCondition: MachineCondition {
        MachineCondition(report, traits: traits, isStarting: isStarting)
    }
}

// A creation as the library lists it.
func creationEntry(_ state: CreationState, display: DisplaySpec? = nil) throws -> LibraryEntry {
    let creation = CreationStatus(
        creation: MachineCreation(
            request: MachineRequest(
                name: "new", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                display: display)),
        state: state)
    return try #require(
        LibraryEntry.items(from: LibraryListing(machines: [], creations: [creation]), templates: []).first)
}
