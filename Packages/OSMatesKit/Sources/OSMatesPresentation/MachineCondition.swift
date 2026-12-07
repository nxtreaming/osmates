import Foundation
import OSMatesApplication
import OSMatesDomain

// One machine as every surface knows it, from the library's listing, the window's report or a paired Mac's row, so that
// `MachineActions` and `MachineStatus` answer once for all of them.
public struct MachineCondition: Hashable, Sendable {
    public enum Phase: Hashable, Sendable {
        case creating(CreationStep)
        case creationInterrupted
        // A macOS machine's start that waits for one of the two that run to stop (ADR-0104).
        case waitingToStart
        case starting, running, paused, stopping, stopped, failed, suspended
        // Its volume is not attached (ADR-0159).
        case offline

        public init(_ state: VirtualMachineState) {
            self =
                switch state {
                case .starting: .starting
                case .running: .running
                case .paused: .paused
                case .stopping: .stopping
                case .stopped: .stopped
                case .failed: .failed
                case .suspended: .suspended
                case .offline: .offline
                }
        }

        public init(_ state: LibraryEntry.State) {
            self =
                switch state {
                case .creating(let step, _): .creating(step)
                case .interrupted: .creationInterrupted
                case .waitingToStart: .waitingToStart
                case .starting: .starting
                case .running: .running
                case .paused: .paused
                case .stopping: .stopping
                case .stopped: .stopped
                case .failed: .failed
                case .suspended: .suspended
                case .offline: .offline
                }
        }

        public var isCreation: Bool {
            switch self {
            case .creating, .creationInterrupted: true
            default: false
            }
        }

        // Off: the machine has no worker, and its disks are as the stop left them.
        public var isOff: Bool {
            self == .stopped || self == .failed || self == .suspended
        }

        // A worker runs it or is on its way to.
        public var isUnderway: Bool {
            switch self {
            case .waitingToStart, .starting, .running, .paused, .stopping: true
            default: false
            }
        }
    }

    public enum Origin: Hashable, Sendable {
        case library
        // A throwaway clone, which osmatesd deletes once it stops.
        case temporary
        // Not deleted when it stops: it starts again from its file or its window, and the library lists it only while
        // it runs.
        case specFile
        // A creation, or the window of its installation (ADR-0063).
        case installation
        // A library machine that never starts or changes, which new machines are cloned from (ADR-0161).
        case template
    }

    // The agent whose lease the machine has, and whether the person took the machine from it (ADR-0085).
    public struct Agent: Hashable, Sendable {
        public var name: String
        public var isPaused: Bool

        public init(name: String, isPaused: Bool) {
            self.name = name
            self.isPaused = isPaused
        }
    }

    public var phase: Phase
    public var pauseReason: PauseReason?
    // Nil while osmatesd has not said, as a window first knows it.
    public var origin: Origin?
    // The library lists it now, so a temporary one is not deleted yet.
    public var isListed: Bool
    public var engine: VirtualMachineEngineKind?
    public var system: GuestOperatingSystem?
    public var hasDisplay: Bool
    public var hasWorker: Bool
    public var agent: Agent?
    public var canUndoAgentSession: Bool
    public var isRecorded: Bool
    // The worker's answer to whether it can save the machine now (ADR-0064, ADR-0111).
    public var canSuspendNow: Bool
    // The machine's own window, which a suspend from it keeps to resume it from. osmatesd's suspend of a spec-file
    // machine ends its window, and the library does not list it suspended.
    public var suspendKeepsWindow: Bool
    public var isSnapshotPending: Bool
    // Drive 1, which every library machine has (ADR-0152).
    public var hasDiscDrive: Bool
    public var hasDisc: Bool
    // Whether this run takes a disc while it runs; nil where only osmatesd knows, which then decides.
    public var takesDiscsWhileRunning: Bool?
    public var isChangingDisc: Bool
    // While its disk is compacted, a machine neither starts nor goes (ADR-0053).
    public var isCompacting: Bool
    public var isExporting: Bool
    // While a job moves it to another volume, a machine neither starts nor goes (ADR-0159).
    public var isMoving: Bool
    // A start from this surface that waits for the machine to run.
    public var isStartInFlight: Bool
    public var isInstallationPaused: Bool
    public var shutdownWait: ShutdownWait?
    public var isShutDownRequested: Bool
    public var isShutDownUnanswered: Bool
    public var isSuspending: Bool
    public var isInstallingDrivers: Bool
    public var showsBasicDisplay: Bool
    // The window's run, started in macOS Recovery (ADR-0237).
    public var isInRecovery: Bool
    // The window's run lacks the 4 KiB pages its Linux guest's 3D driver needs for Vulkan on the Mac's GPU, which a
    // restart by OSMates gives it (ADR-0193 point 7).
    public var isVulkanOffUntilRestart: Bool
    // The version of the osmatesd of another build that runs it (ADR-0093 point 14).
    public var otherBuild: String?
    public var network: GuestNetwork?
    public var usesMicrophone: Bool
    // The volume of a library machine on another than the startup one (ADR-0159).
    public var volume: String?

    public init(
        phase: Phase, pauseReason: PauseReason? = nil, origin: Origin? = .library, isListed: Bool = false,
        engine: VirtualMachineEngineKind? = nil, system: GuestOperatingSystem? = nil, hasDisplay: Bool = true,
        hasWorker: Bool = false, agent: Agent? = nil, canUndoAgentSession: Bool = false, isRecorded: Bool = false,
        canSuspendNow: Bool = false, suspendKeepsWindow: Bool = false, isSnapshotPending: Bool = false,
        hasDiscDrive: Bool = true, hasDisc: Bool = false, takesDiscsWhileRunning: Bool? = nil,
        isChangingDisc: Bool = false, isCompacting: Bool = false, isExporting: Bool = false, isMoving: Bool = false,
        isStartInFlight: Bool = false, isInstallationPaused: Bool = false,
        shutdownWait: ShutdownWait? = nil, isShutDownRequested: Bool = false, isShutDownUnanswered: Bool = false,
        isSuspending: Bool = false, isInstallingDrivers: Bool = false, showsBasicDisplay: Bool = false,
        isInRecovery: Bool = false, isVulkanOffUntilRestart: Bool = false, otherBuild: String? = nil,
        network: GuestNetwork? = nil, usesMicrophone: Bool = false, volume: String? = nil
    ) {
        self.phase = phase
        self.pauseReason = pauseReason
        self.origin = origin
        self.isListed = isListed
        self.engine = engine
        self.system = system
        self.hasDisplay = hasDisplay
        self.hasWorker = hasWorker
        self.agent = agent
        self.canUndoAgentSession = canUndoAgentSession
        self.isRecorded = isRecorded
        self.canSuspendNow = canSuspendNow
        self.suspendKeepsWindow = suspendKeepsWindow
        self.isSnapshotPending = isSnapshotPending
        self.hasDiscDrive = hasDiscDrive
        self.hasDisc = hasDisc
        self.takesDiscsWhileRunning = takesDiscsWhileRunning
        self.isChangingDisc = isChangingDisc
        self.isCompacting = isCompacting
        self.isExporting = isExporting
        self.isMoving = isMoving
        self.isStartInFlight = isStartInFlight
        self.isInstallationPaused = isInstallationPaused
        self.shutdownWait = shutdownWait
        self.isShutDownRequested = isShutDownRequested
        self.isShutDownUnanswered = isShutDownUnanswered
        self.isSuspending = isSuspending
        self.isInstallingDrivers = isInstallingDrivers
        self.showsBasicDisplay = showsBasicDisplay
        self.isInRecovery = isInRecovery
        self.isVulkanOffUntilRestart = isVulkanOffUntilRestart
        self.otherBuild = otherBuild
        self.network = network
        self.usesMicrophone = usesMicrophone
        self.volume = volume
    }

    public var isPausedByThePerson: Bool {
        phase == .paused && pauseReason == .person
    }

    // Resume lifts the person's pause and the Mac's sleep (ADR-0109, ADR-0111).
    public var personCanLiftPause: Bool {
        phase == .paused && pauseReason?.personCanLift == true
    }

    // What the host holds the guest for, which Resume does not lift.
    public var hostHold: PauseReason? {
        guard phase == .paused, let pauseReason, !pauseReason.personCanLift else { return nil }
        return pauseReason
    }
}

extension MachineCondition {
    // The library's entry; `info`, the selected machine's, adds the session Undo Agent Session returns to.
    public init(_ entry: LibraryEntry, info: MachineInfo? = nil) {
        let phase = Phase(entry.state)
        let origin: Origin =
            if entry.isCreation {
                .installation
            } else if !entry.isInLibrary {
                .specFile
            } else if entry.isTemporary {
                .temporary
            } else if entry.isTemplate {
                .template
            } else {
                .library
            }
        self.init(
            phase: phase, pauseReason: entry.pauseReason, origin: origin, isListed: true,
            engine: entry.configuration?.engine, system: entry.system, hasDisplay: entry.hasDisplay,
            hasWorker: entry.worker != nil,
            agent: entry.control.map { Agent(name: $0.name, isPaused: $0.isPaused) },
            canUndoAgentSession: info?.sessionSnapshot != nil, canSuspendNow: entry.workerCanSuspend,
            hasDiscDrive: entry.configuration != nil, hasDisc: entry.disc != nil,
            isCompacting: entry.compaction != nil, isExporting: entry.export != nil, isMoving: entry.move != nil,
            isInstallationPaused: entry.installationPause != nil, shutdownWait: entry.shutdownWait,
            network: entry.network, usesMicrophone: entry.microphone?.reachesGuest == true, volume: entry.volume)
    }

    // The machine's window: its worker's report, with what the window knows of it and a start it waits for. Without
    // traits, as for its status line, origin, engine and system stay unknown.
    public init(_ report: MachineReport, traits: MachineTraits? = nil, isStarting: Bool = false) {
        let origin: Origin? =
            switch traits?.origin {
            case .library(isEphemeral: false)?: .library
            case .library(isEphemeral: true)?: .temporary
            case .specFile?: .specFile
            case .installation?: .installation
            case nil: nil
            }
        self.init(
            phase: Phase(report.state), pauseReason: report.pauseReason, origin: origin, engine: traits?.engine,
            system: traits?.system, hasDisplay: report.display != nil, hasWorker: true,
            agent: report.control.map { Agent(name: $0.lease.holder.name, isPaused: $0.isPaused) },
            canUndoAgentSession: report.control?.canUndo ?? false, isRecorded: report.control?.recorded ?? false,
            canSuspendNow: report.canSuspend, suspendKeepsWindow: true, isSnapshotPending: report.isTakingSnapshot,
            hasDiscDrive: !(report.discDrives ?? []).isEmpty, hasDisc: report.discDrives?.first?.disc != nil,
            takesDiscsWhileRunning: report.takesDiscs, isChangingDisc: report.isChangingDisc,
            isStartInFlight: isStarting, shutdownWait: report.shutdownWait,
            isShutDownRequested: report.isShutDownRequested, isShutDownUnanswered: report.isShutDownUnanswered,
            isSuspending: report.isSuspending, isInstallingDrivers: report.isInstallingDrivers,
            showsBasicDisplay: report.showsBasicDisplay, isInRecovery: report.isInRecovery,
            isVulkanOffUntilRestart: report.vulkanOffUntilRestart, otherBuild: report.otherBuild,
            network: report.network, usesMicrophone: report.sound?.microphone.reachesGuest == true)
    }

    // A paired Mac's machine, which this Mac only shows (ADR-0151).
    public init(_ machine: RemoteMachine) {
        self.init(
            phase: Phase(machine.state), origin: nil, system: machine.system,
            agent: machine.control.map { Agent(name: $0.name, isPaused: $0.isPaused) })
    }
}
