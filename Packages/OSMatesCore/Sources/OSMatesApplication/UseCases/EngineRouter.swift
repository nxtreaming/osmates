import Foundation
import OSMatesDomain

// A worker runs each machine on the engine its boot method needs.
public struct EngineRouter: VirtualMachineEngine {
    private let engines: [VirtualMachineEngineKind: any VirtualMachineEngine]

    public init(_ engines: [VirtualMachineEngineKind: any VirtualMachineEngine]) {
        self.engines = engines
    }

    public func makeMachine(
        for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?, networkPath: EgressPath, discs: MachineDiscs,
        macOS: HostMacOS
    ) async throws -> any RunningMachine {
        try await engine(for: spec).makeMachine(
            for: spec, sharedNetwork: sharedNetwork, networkPath: networkPath, discs: discs, macOS: macOS)
    }

    public func installMacOS(for spec: VirtualMachineSpec, progress: @escaping @Sendable (Double) -> Void) async throws
    {
        try await engine(for: spec).installMacOS(for: spec, progress: progress)
    }

    private func engine(for spec: VirtualMachineSpec) throws -> any VirtualMachineEngine {
        guard let engine = engines[spec.boot.engine] else {
            throw ServiceError.launchFailed("This worker has no \(spec.boot.engine.rawValue) engine.")
        }
        return engine
    }
}
