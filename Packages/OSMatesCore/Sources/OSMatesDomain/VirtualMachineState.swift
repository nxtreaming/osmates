import Foundation

// Where a virtual machine is in its life.
public enum VirtualMachineState: String, Codable, Sendable, CaseIterable {
    // A worker has been asked to run the machine and has not reported it running yet.
    case starting
    case running
    // Its guest is held until what the detail names goes away (ADR-0046, ADR-0048, ADR-0051).
    case paused
    case stopping
    case stopped
    case failed
    // Off, with its memory and devices saved in its bundle, which `vm start` resumes (ADR-0064).
    case suspended
    // A library machine whose volume is not attached: nothing of it starts or changes until the volume is back
    // (ADR-0159).
    case offline

    // No further state follows.
    public var isFinal: Bool {
        self == .stopped || self == .failed || self == .suspended || self == .offline
    }

    public var runsTheGuest: Bool {
        self == .starting || self == .running || self == .stopping
    }
}

// What the host waits for outranks the person's pause, which resuming cannot lift (ADR-0048): the volume's and the
// TPM's, then the person's (ADR-0073), then the Mac's sleep, which a wake ends by itself (ADR-0109).
public enum PauseReason: Codable, Hashable, Sendable, CustomStringConvertible {
    // From the machine's window, its Dock menu, the menu bar extra or `osmates vm pause`.
    case person
    // The engine's write failed for room, and the machine waits at it (ADR-0046).
    case volumeFull(path: String)
    // A Virtualization.framework machine paused before its volume could fill, until the volume has `resumesAt` bytes
    // free (ADR-0073).
    case volumeLow(path: String, resumesAt: UInt64)
    // A failed save for any reason but room, which is volumeFull (ADR-0051).
    case tpmStateUnsaved(path: String, reason: String)
    // From the Mac's sleep to its next full wake, through every dark wake between (ADR-0109).
    case hostAsleep

    // What holds the guest, which a stop that turns the paused machine off names (ADR-0049).
    public var cause: String {
        switch self {
        case .person: "the person paused it"
        case .volumeFull(let path): "the volume holding \(path) is full"
        case .volumeLow(let path, _): "the volume holding \(path) is nearly full"
        case .tpmStateUnsaved(let path, let reason): "the TPM cannot save its state to \(path): \(reason)"
        case .hostAsleep: "the Mac is asleep"
        }
    }

    public var description: String {
        switch self {
        case .person: cause
        case .volumeFull: "\(cause); the machine continues once there is room"
        case .volumeLow(_, let resumesAt):
            "\(cause); the machine continues once it has \(resumesAt.formatted(.byteCount(style: .file))) free, not "
                + "counting purgeable space"
        case .tpmStateUnsaved: "\(cause); the machine continues once it can"
        case .hostAsleep: "\(cause); the machine continues once the Mac is awake"
        }
    }

    // A stop resumes the guest to ask it to shut down: the person's pause, the room a machine paused for before its
    // volume filled kept for it (ADR-0073), and the Mac's sleep once the Mac is awake (ADR-0109). A guest waiting at a
    // write it cannot make answers nothing.
    public var letsTheGuestShutDown: Bool {
        switch self {
        case .person, .volumeLow, .hostAsleep: true
        case .volumeFull, .tpmStateUnsaved: false
        }
    }

    // What Resume lifts: the person's pause and the Mac's sleep (ADR-0109, ADR-0111). The host lifts its other holds.
    public var personCanLift: Bool {
        switch self {
        case .person, .hostAsleep: true
        case .volumeFull, .volumeLow, .tpmStateUnsaved: false
        }
    }

    // The host's holds may last, so waits for the guest end with the reason; the person ends theirs (ADR-0073).
    public var refusesWaitsForTheGuest: Bool {
        switch self {
        case .person, .hostAsleep: false
        case .volumeFull, .volumeLow, .tpmStateUnsaved: true
        }
    }
}

// The current state of one virtual machine as `osmatesd` knows it.
public struct VirtualMachineStatus: Codable, Hashable, Sendable, Identifiable {
    public var id: VirtualMachineID
    public var name: String
    // A library machine's; nil for a run from a spec file (ADR-0235).
    public var hostName: String?
    public var state: VirtualMachineState
    // The worker's, once it has checked in.
    public var workerProcessIdentifier: Int32?
    // Why the machine failed, stopped or is paused, or a problem it reported while running.
    public var detail: String?
    // Why it is paused, while it is (ADR-0048).
    public var pauseReason: PauseReason?
    // What screenshots and input coordinates refer to.
    public var display: DisplaySpec?
    // A stop that waits for Windows, while it does (ADR-0060).
    public var shutdownWait: ShutdownWait?
    // The agent that drives it, for lists (ADR-0077).
    public var control: ControlSummary?
    // Why its last start failed, or why its saved memory did not load, until its next start (ADR-0104).
    public var failure: Explanation?
    // A start that waits in line for a place: a macOS one or the edition's (ADR-0104, ADR-0164).
    public var startWait: StartWait?
    // What a suspended machine saved, which its bundle keeps (ADR-0064).
    public var suspension: Suspension?
    // The version of a worker of another build that runs it (ADR-0093 point 14).
    public var workerBuild: String?
    // The worker's answer to whether it can save the machine now, until the machine ends (ADR-0111).
    public var canSuspend: Bool
    public var updatedAt: Date

    public init(
        id: VirtualMachineID,
        name: String,
        hostName: String? = nil,
        state: VirtualMachineState,
        workerProcessIdentifier: Int32? = nil,
        detail: String? = nil,
        pauseReason: PauseReason? = nil,
        display: DisplaySpec? = nil,
        shutdownWait: ShutdownWait? = nil,
        control: ControlSummary? = nil,
        failure: Explanation? = nil,
        startWait: StartWait? = nil,
        suspension: Suspension? = nil,
        workerBuild: String? = nil,
        canSuspend: Bool = false,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.hostName = hostName
        self.state = state
        self.workerProcessIdentifier = workerProcessIdentifier
        self.detail = detail
        self.pauseReason = pauseReason
        self.display = display
        self.shutdownWait = shutdownWait
        self.control = control
        self.failure = failure
        self.startWait = startWait
        self.suspension = suspension
        self.workerBuild = workerBuild
        self.canSuspend = canSuspend
        self.updatedAt = updatedAt
    }
}

extension VirtualMachineStatus {
    // What a machine that stays failed or suspended shows of its last start; one that ran since shows none (ADR-0104).
    public var lastFailure: Explanation? {
        state == .failed || state == .suspended ? failure : nil
    }
}

public struct ControlSummary: Codable, Hashable, Sendable {
    // “claude-code” by Anthropic PBC, and claude-code where a line is short (ADR-0085).
    public var holder: String
    public var name: String
    public var isPaused: Bool

    public init(holder: String, name: String, isPaused: Bool) {
        self.holder = holder
        self.name = name
        self.isPaused = isPaused
    }

    public init(_ lease: MachineLease) {
        self.init(holder: lease.holder.displayName, name: lease.holder.name, isPaused: lease.isPaused)
    }

    public var summary: String {
        isPaused ? "\(holder) is paused" : "\(holder) is driving"
    }
}

// How one start of a library machine differs from its configuration, for that run only.
public struct StartOptions: Codable, Hashable, Sendable {
    // Without a window, the machine's window waits for the Dock icon or Show Window (ADR-0071).
    public var opensWindow: Bool
    // The machine runs without its network device, as a PC with its network card out (ADR-0078).
    public var withoutNetwork: Bool
    // A macOS machine past the framework's two waits for one to stop, instead of being refused (ADR-0104).
    public var queue: Bool
    // A Windows machine on the engine runs without its virtio GPU, on Windows' basic display; and installs the app's
    // Windows drivers at this cold start, after a snapshot, whatever its record says (ADR-0114).
    public var basicDisplay: Bool
    public var installsDrivers: Bool
    // A shut-down macOS machine starts in macOS Recovery, where its guest agent doesn't run (ADR-0237).
    public var inRecovery: Bool

    public init(
        opensWindow: Bool = true, withoutNetwork: Bool = false, queue: Bool = false, basicDisplay: Bool = false,
        installsDrivers: Bool = false, inRecovery: Bool = false
    ) {
        self.opensWindow = opensWindow
        self.withoutNetwork = withoutNetwork
        self.queue = queue
        self.basicDisplay = basicDisplay
        self.installsDrivers = installsDrivers
        self.inRecovery = inRecovery
    }
}

extension PauseReason: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case person, volumeFull, volumeLow, tpmStateUnsaved, hostAsleep
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .person: .person
        case .volumeFull: .volumeFull
        case .volumeLow: .volumeLow
        case .tpmStateUnsaved: .tpmStateUnsaved
        case .hostAsleep: .hostAsleep
        }
    }
}

extension PauseReason {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .person: self = .person
        case .volumeFull: self = .volumeFull(path: try coded.value("path"))
        case .volumeLow: self = .volumeLow(path: try coded.value("path"), resumesAt: try coded.value("resumesAt"))
        case .tpmStateUnsaved: self = .tpmStateUnsaved(path: try coded.value("path"), reason: try coded.value("reason"))
        case .hostAsleep: self = .hostAsleep
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .person, .hostAsleep: try CaseEncoder.name(encodedCase, to: encoder)
        case .volumeFull(let path):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(path, "path")
        case .volumeLow(let path, let resumesAt):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(path, "path")
            try values.encode(resumesAt, "resumesAt")
        case .tpmStateUnsaved(let path, let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(path, "path")
            try values.encode(reason, "reason")
        }
    }
}
