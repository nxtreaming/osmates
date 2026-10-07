import Foundation
import OSMatesDomain

/// Keeps track of every virtual machine and the worker that runs it. Runs inside `osmatesd`.
///
/// Clients start and stop machines through `VirtualMachineService`; workers check in and report state
/// through `WorkerCoordinator`.
public actor VirtualMachineSupervisor {
    private struct Record {
        var spec: VirtualMachineSpec
        var status: VirtualMachineStatus
        var sharedNetwork: NetworkLease?
    }

    private let networks: any NetworkProvider
    private let launcher: any WorkerLauncher
    private let identity: (processIdentifier: Int32, version: String, startedAt: Date)
    private var records: [VirtualMachineID: Record] = [:]

    public init(
        networks: any NetworkProvider,
        launcher: any WorkerLauncher,
        processIdentifier: Int32,
        version: String,
        startedAt: Date = .now
    ) {
        self.networks = networks
        self.launcher = launcher
        identity = (processIdentifier, version, startedAt)
    }

    private func update(_ id: VirtualMachineID, _ change: (inout VirtualMachineStatus) -> Void) {
        guard var record = records[id] else { return }
        change(&record.status)
        record.status.updatedAt = .now
        records[id] = record
    }

    /// Marks machines whose worker has exited without a final report as failed.
    private func reapExitedWorkers() {
        for (id, record) in records where !record.status.state.isFinal {
            guard let worker = record.status.workerProcessIdentifier, !launcher.isRunning(worker) else { continue }
            update(id) { status in
                status.state = .failed
                status.detail = "The worker exited without reporting a final state."
            }
        }
    }
}

extension VirtualMachineSupervisor: VirtualMachineService {
    public func status() async throws -> ServiceStatus {
        ServiceStatus(
            processIdentifier: identity.processIdentifier,
            startedAt: identity.startedAt,
            version: identity.version,
            sharedNetworks: await networks.networkNames()
        )
    }

    public func start(_ spec: VirtualMachineSpec) async throws -> VirtualMachineStatus {
        do {
            try spec.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        reapExitedWorkers()
        if let existing = records[spec.id], !existing.status.state.isFinal {
            throw ServiceError.alreadyRunning(spec.id)
        }
        let status = VirtualMachineStatus(id: spec.id, name: spec.name, state: .starting)
        records[spec.id] = Record(spec: spec, status: status)
        do {
            try await launcher.launch(spec.id)
        } catch {
            update(spec.id) { status in
                status.state = .failed
                status.detail = String(describing: error)
            }
            throw ServiceError.launchFailed(String(describing: error))
        }
        return records[spec.id]?.status ?? status
    }

    public func stop(_ id: VirtualMachineID) async throws {
        reapExitedWorkers()
        guard let record = records[id], !record.status.state.isFinal else { throw ServiceError.unknownMachine(id) }
        guard let worker = record.status.workerProcessIdentifier else { throw ServiceError.workerNotReady(id) }
        update(id) { $0.state = .stopping }
        await launcher.terminate(worker)
    }

    public func virtualMachines() async throws -> [VirtualMachineStatus] {
        reapExitedWorkers()
        return records.values.map(\.status).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

extension VirtualMachineSupervisor: WorkerCoordinator {
    public func checkIn(_ id: VirtualMachineID, worker: Int32) async throws -> MachineAssignment {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        update(id) { $0.workerProcessIdentifier = worker }

        var sharedNetwork: NetworkLease?
        if case .vmnet(let network, .daemon, _) = record.spec.network {
            do {
                sharedNetwork = try await networks.acquire(network)
            } catch {
                throw ServiceError.networkUnavailable(String(describing: error))
            }
            records[id]?.sharedNetwork = sharedNetwork
        }
        return MachineAssignment(spec: record.spec, sharedNetwork: sharedNetwork)
    }

    public func report(_ state: VirtualMachineState, detail: String?, for id: VirtualMachineID) async throws {
        guard records[id] != nil else { throw ServiceError.unknownMachine(id) }
        update(id) { status in
            status.state = state
            status.detail = detail
        }
    }
}
