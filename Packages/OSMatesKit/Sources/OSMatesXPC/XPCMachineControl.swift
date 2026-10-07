import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import XPC

// Uses the session the worker opened to the daemon, so the worker needs no listener of its own.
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

    func run(_ command: GuestCommand) async throws -> GuestCommandResult {
        guard case .commandResult(let result) = try await send(.run(command)) else {
            throw ServiceError.controlFailed("The worker sent an unexpected reply to a command.")
        }
        return result
    }

    func readFile(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk {
        guard case .fileChunk(let chunk) = try await send(.readFile(path: path, offset: offset, length: length)) else {
            throw ServiceError.controlFailed("The worker sent an unexpected reply to a file read.")
        }
        return chunk
    }

    func writeFile(_ chunk: GuestFileWrite) async throws {
        guard case .done = try await send(.writeFile(chunk)) else {
            throw ServiceError.controlFailed("The worker sent an unexpected reply to a file write.")
        }
    }

    func guestInfo() async throws -> GuestInfo {
        guard case .guestInfo(let info) = try await send(.guestInfo) else {
            throw ServiceError.controlFailed("The worker sent an unexpected reply to a guest information request.")
        }
        return info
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
