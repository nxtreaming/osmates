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

    public func virtualMachines() async throws -> [VirtualMachineStatus] {
        guard case .virtualMachines(let statuses) = try await connection.send(.listVirtualMachines).reply else {
            throw XPCTransportError.unexpectedReply("listVirtualMachines")
        }
        return statuses
    }
}
