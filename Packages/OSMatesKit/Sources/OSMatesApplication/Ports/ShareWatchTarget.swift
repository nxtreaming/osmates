import Foundation
import OSMatesDomain

// What the share watch reads of osmatesd's machines and tells about them (ADR-0168).
public protocol ShareWatchTarget: Sendable {
    // A machine a worker runs or starts, with its shares now; nil otherwise.
    func machine(_ id: VirtualMachineID) async -> WatchedMachine?
    func announce(_ kind: VirtualMachineEvent.Kind, for id: VirtualMachineID, name: String) async
}

public struct WatchedMachine: Hashable, Sendable {
    public var name: String
    public var shares: [SharedFolder]

    public init(name: String, shares: [SharedFolder]) {
        self.name = name
        self.shares = shares
    }
}

// Where osmatesd keeps each running machine's baseline, so that the next osmatesd compares against what this one read
// (ADR-0168).
public protocol ShareWatchStore: Sendable {
    func machines() throws -> [VirtualMachineID]
    func load(_ id: VirtualMachineID) throws -> ShareBaseline?
    func save(_ baseline: ShareBaseline, of id: VirtualMachineID) throws
    func remove(_ id: VirtualMachineID) throws
}
