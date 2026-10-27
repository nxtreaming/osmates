import Foundation

// The worker that holds a bundle's `worker.lock`, which osmatesd checks before it acts on the bundle (ADR-0063). Its
// keys are part of the update's bootstrap (ADR-0093 point 4); a holder may name its process alone.
public struct WorkerLock: Codable, Hashable, Sendable {
    public var pid: Int32
    // The holder's build, as AppBuild describes it.
    public var build: String?
    public var machine: VirtualMachineID?
    public var name: String?

    public init(pid: Int32, build: String? = nil, machine: VirtualMachineID? = nil, name: String? = nil) {
        self.pid = pid
        self.build = build
        self.machine = machine
        self.name = name
    }
}
