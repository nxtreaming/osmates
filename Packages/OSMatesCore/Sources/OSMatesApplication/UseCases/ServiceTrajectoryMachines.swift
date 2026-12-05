import Foundation
import OSMatesDomain

// The person's own requests to osmatesd, so a run can do no more than the person's `osmates vm` commands (ADR-0203).
public struct ServiceTrajectoryMachines: TrajectoryMachines {
    private let service: any VirtualMachineService & JobService & RecordingService
    private let gitLab: ServiceGitLabJobMachines

    public init(service: any VirtualMachineService & JobService & RecordingService, stopBound: Duration = .seconds(200))
    {
        self.service = service
        gitLab = ServiceGitLabJobMachines(service: service, stopBound: stopBound)
    }

    public func source(named name: String) async throws -> TrajectorySource {
        guard let machine = try await service.info(of: name).configuration else {
            throw ServiceError.noSuchMachine(name)
        }
        let listing = try await service.library()
        let inUse = listing.machines.filter { !$0.status.state.isFinal }.compactMap(\.configuration?.memorySize)
            .reduce(0, +)
        return TrajectorySource(
            name: machine.name, system: machine.operatingSystem, memorySize: machine.memorySize,
            hostMemory: try await service.status().host.memorySize, inUse: inUse)
    }

    // Closed to the Mac as a throwaway run's clone is (ADR-0033), since every client gets the source's access on it.
    public func clone(_ source: String, as name: String, owner: Int32) async throws {
        _ = try await service.cloneMachine(
            CloneRequest(
                source: source, name: name, isEphemeral: true, ownerProcess: owner, clipboard: .off, shares: [],
                recording: .trajectory, muted: true, keepsDisc: false, sharesSourceAccess: true))
    }

    public func start(_ machine: String) async throws {
        try await gitLab.start(machine) { _ in }
    }

    // The guest's shell reads the script: /bin/sh on Linux and macOS, Windows PowerShell on Windows.
    public func check(_ script: Data, in machine: String, limit: Duration) async throws -> GuestProcessState {
        guard let system = try await service.info(of: machine).configuration?.operatingSystem else {
            throw ServiceError.noSuchMachine(machine)
        }
        let program = system == .windows ? GitLabShell.powershell.program : ["/bin/sh", "-s"]
        return try await gitLab.run(
            GuestProcessRequest(program, takesInput: true, timeout: limit), input: script, in: machine,
            output: { _, _ in })
    }

    public func delete(_ machine: String) async throws -> Bool {
        try await gitLab.delete(machine)
    }

    public func identifier(of machine: String) async throws -> VirtualMachineID? {
        MachineReference(machine).resolve(try await service.library().machines.map(\.status))?.id
    }

    public func recordings(of machine: VirtualMachineID) async throws -> [RecordingSummary] {
        try await service.recordings(machine: machine.description)
    }
}
