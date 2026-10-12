import Foundation

// Where a virtual machine is in its life.
public enum VirtualMachineState: String, Codable, Sendable {
    // A worker has been asked to run the machine and has not reported it running yet.
    case starting
    case running
    // Its vCPUs are held until what the detail names goes away, such as a full host volume (ADR-0046).
    case paused
    case stopping
    case stopped
    case failed

    // No further state follows.
    public var isFinal: Bool {
        self == .stopped || self == .failed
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
    // What screenshots and input coordinates refer to.
    public var display: DisplaySpec?
    public var updatedAt: Date

    public init(
        id: VirtualMachineID,
        name: String,
        state: VirtualMachineState,
        workerProcessIdentifier: Int32? = nil,
        detail: String? = nil,
        display: DisplaySpec? = nil,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.workerProcessIdentifier = workerProcessIdentifier
        self.detail = detail
        self.display = display
        self.updatedAt = updatedAt
    }
}
