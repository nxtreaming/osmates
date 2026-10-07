import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import XPC

/// `MachineControl` for the supervisor. It reaches the worker through the session the worker opened to the daemon,
/// so the worker needs no listener of its own and both ends are already checked to be signed by the same team.
struct XPCMachineControl: MachineControl {
    let session: XPCSession

    func screenshot() async throws -> Screenshot {
        guard case .screenshot(let screenshot) = try await send(.screenshot) else {
            throw ServiceError.controlFailed("The worker sent an unexpected reply to a screenshot request.")
        }
        return screenshot
    }

    func perform(_ actions: [InputAction]) async throws {
        guard case .done = try await send(.perform(actions)) else {
            throw ServiceError.controlFailed("The worker sent an unexpected reply to an input request.")
        }
    }

    func snapshot(into directory: URL, includingMemory: Bool) async throws {
        guard case .done = try await send(.snapshot(into: directory, includingMemory: includingMemory)) else {
            throw ServiceError.controlFailed("The worker sent an unexpected reply to a snapshot request.")
        }
    }

    private func send(_ request: WorkerRequest) async throws -> WorkerReply {
        let reply: WorkerReply
        do {
            reply = try await session.request(request, replyType: WorkerReply.self).reply
        } catch {
            throw ServiceError.controlFailed(String(describing: error))
        }
        switch reply {
        case .failure(let error):
            throw error
        case .rejected(let reason):
            throw ServiceError.controlFailed(reason)
        default:
            return reply
        }
    }
}
