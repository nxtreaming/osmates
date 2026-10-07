import OSMatesApplication
import OSMatesContracts
import OSMatesDomain

/// `VirtualMachineService` for processes other than the daemon: the app and the command-line tool.
public struct XPCVirtualMachineService: VirtualMachineService {
    private let connection: DaemonConnection

    public init(connection: DaemonConnection) {
        self.connection = connection
    }

    public func status() async throws -> ServiceStatus {
        guard case .status(let status) = try await connection.send(.status).reply else {
            throw XPCTransportError.unexpectedReply("status")
        }
        return status
    }

    public func start(_ spec: VirtualMachineSpec) async throws -> VirtualMachineStatus {
        guard case .virtualMachine(let status) = try await connection.send(.start(spec)).reply else {
            throw XPCTransportError.unexpectedReply("start")
        }
        return status
    }

    public func stop(_ id: VirtualMachineID) async throws {
        guard case .done = try await connection.send(.stop(id)).reply else {
            throw XPCTransportError.unexpectedReply("stop")
        }
    }

    public func screenshot(of id: VirtualMachineID) async throws -> Screenshot {
        guard case .screenshot(let screenshot) = try await connection.send(.screenshot(id)).reply else {
            throw XPCTransportError.unexpectedReply("screenshot")
        }
        return screenshot
    }

    public func perform(_ actions: [InputAction], on id: VirtualMachineID) async throws {
        guard case .done = try await connection.send(.perform(actions, machine: id)).reply else {
            throw XPCTransportError.unexpectedReply("perform")
        }
    }

    public func images() async throws -> [GuestImage] {
        guard case .images(let images) = try await connection.send(.listImages).reply else {
            throw XPCTransportError.unexpectedReply("listImages")
        }
        return images
    }

    public func createMachine(_ request: MachineRequest) async throws -> MachineConfiguration {
        guard case .machine(let machine) = try await connection.send(.createMachine(request)).reply else {
            throw XPCTransportError.unexpectedReply("createMachine")
        }
        return machine
    }

    public func startMachine(named name: String) async throws -> VirtualMachineStatus {
        guard case .virtualMachine(let status) = try await connection.send(.startMachine(named: name)).reply else {
            throw XPCTransportError.unexpectedReply("startMachine")
        }
        return status
    }

    public func deleteMachine(named name: String) async throws {
        guard case .done = try await connection.send(.deleteMachine(named: name)).reply else {
            throw XPCTransportError.unexpectedReply("deleteMachine")
        }
    }

    public func createSnapshot(of machine: String, named name: String?, includingMemory: Bool) async throws
        -> SnapshotRecord
    {
        let request = DaemonRequest.createSnapshot(machine: machine, name: name, includingMemory: includingMemory)
        guard case .snapshot(let snapshot) = try await connection.send(request).reply else {
            throw XPCTransportError.unexpectedReply("createSnapshot")
        }
        return snapshot
    }

    public func snapshots(of machine: String) async throws -> [SnapshotRecord] {
        guard case .snapshots(let snapshots) = try await connection.send(.listSnapshots(machine: machine)).reply else {
            throw XPCTransportError.unexpectedReply("listSnapshots")
        }
        return snapshots
    }

    public func revert(_ machine: String, to snapshot: String) async throws -> VirtualMachineStatus {
        let request = DaemonRequest.revertSnapshot(machine: machine, snapshot: snapshot)
        guard case .virtualMachine(let status) = try await connection.send(request).reply else {
            throw XPCTransportError.unexpectedReply("revertSnapshot")
        }
        return status
    }

    public func deleteSnapshot(_ snapshot: String, of machine: String) async throws {
        let request = DaemonRequest.deleteSnapshot(machine: machine, snapshot: snapshot)
        guard case .done = try await connection.send(request).reply else {
            throw XPCTransportError.unexpectedReply("deleteSnapshot")
        }
    }

    public func virtualMachines() async throws -> [VirtualMachineStatus] {
        guard case .virtualMachines(let statuses) = try await connection.send(.listVirtualMachines).reply else {
            throw XPCTransportError.unexpectedReply("listVirtualMachines")
        }
        return statuses
    }
}
