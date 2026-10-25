import Foundation

// Where a virtual machine is in its life.
public enum VirtualMachineState: String, Codable, Sendable {
    // A worker has been asked to run the machine and has not reported it running yet.
    case starting
    case running
    // Its guest is held until what the detail names goes away (ADR-0046, ADR-0048, ADR-0051).
    case paused
    case stopping
    case stopped
    case failed

    // No further state follows.
    public var isFinal: Bool {
        self == .stopped || self == .failed
    }
}

// What the host waits for outranks the person's pause, which resuming cannot lift (ADR-0048).
public enum PauseReason: Codable, Hashable, Sendable, CustomStringConvertible {
    // From the machine's window, its Dock menu or `osmates vm pause`.
    case person
    case volumeFull(path: String)
    // A failed save for any reason but room, which is volumeFull (ADR-0051).
    case tpmStateUnsaved(path: String, reason: String)

    // What holds the guest, which a stop that turns the paused machine off names (ADR-0049).
    public var cause: String {
        switch self {
        case .person: "the person paused it"
        case .volumeFull(let path): "the volume holding \(path) is full"
        case .tpmStateUnsaved(let path, let reason): "the TPM cannot save its state to \(path): \(reason)"
        }
    }

    public var description: String {
        switch self {
        case .person: cause
        case .volumeFull: "\(cause); the machine continues once there is room"
        case .tpmStateUnsaved: "\(cause); the machine continues once it can"
        }
    }
}

// The current state of one virtual machine as `osmatesd` knows it.
public struct VirtualMachineStatus: Codable, Hashable, Sendable, Identifiable {
    public var id: VirtualMachineID
    public var name: String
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
    // Why the host could not give the machine its network, until its next start (ADR-0078).
    public var networkProblem: HostNetworkProblem?
    public var updatedAt: Date

    public init(
        id: VirtualMachineID,
        name: String,
        state: VirtualMachineState,
        workerProcessIdentifier: Int32? = nil,
        detail: String? = nil,
        pauseReason: PauseReason? = nil,
        display: DisplaySpec? = nil,
        shutdownWait: ShutdownWait? = nil,
        control: ControlSummary? = nil,
        networkProblem: HostNetworkProblem? = nil,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.workerProcessIdentifier = workerProcessIdentifier
        self.detail = detail
        self.pauseReason = pauseReason
        self.display = display
        self.shutdownWait = shutdownWait
        self.control = control
        self.networkProblem = networkProblem
        self.updatedAt = updatedAt
    }
}

public struct ControlSummary: Codable, Hashable, Sendable {
    public var holder: String
    public var isPaused: Bool

    public init(holder: String, isPaused: Bool) {
        self.holder = holder
        self.isPaused = isPaused
    }

    public init(_ lease: MachineLease) {
        self.init(holder: lease.holder.displayName, isPaused: lease.isPaused)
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

    public init(opensWindow: Bool = true, withoutNetwork: Bool = false) {
        self.opensWindow = opensWindow
        self.withoutNetwork = withoutNetwork
    }
}
