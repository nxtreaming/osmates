import Foundation
import OSMatesDomain

extension VirtualMachineService {
    public func run(_ command: GuestCommand, in id: VirtualMachineID) async throws -> GuestCommandResult {
        guard case .commandResult(let result) = try await guest(.run(command), in: id) else { throw unexpected() }
        return result
    }

    public func startProcess(_ request: GuestProcessRequest, in id: VirtualMachineID) async throws -> GuestProcessID {
        guard case .process(let process) = try await guest(.startProcess(request), in: id) else { throw unexpected() }
        return GuestProcessID(machine: id, process: process)
    }

    public func writeInput(_ data: Data, closing: Bool, to process: GuestProcessID, waiting wait: Duration)
        async throws -> Int
    {
        let request = GuestRequest.writeInput(process: process.process, data: data, closing: closing, wait: wait)
        guard case .accepted(let count) = try await guest(request, in: process.machine) else { throw unexpected() }
        return count
    }

    public func readOutput(
        _ stream: GuestOutputStream, of process: GuestProcessID, at offset: UInt64, length: Int,
        waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        let request = GuestRequest.readOutput(
            process: process.process, stream: stream, offset: offset, length: length, wait: wait)
        guard case .output(let chunk) = try await guest(request, in: process.machine) else { throw unexpected() }
        return chunk
    }

    public func waitForProcess(_ process: GuestProcessID, upTo wait: Duration) async throws -> GuestProcessState {
        let request = GuestRequest.waitForProcess(process: process.process, wait: wait)
        guard case .processState(let state) = try await guest(request, in: process.machine) else {
            throw unexpected()
        }
        return state
    }

    public func signalProcess(_ process: GuestProcessID, with signal: GuestSignal) async throws {
        _ = try await guest(.signalProcess(process: process.process, signal: signal), in: process.machine)
    }

    public func releaseProcess(_ process: GuestProcessID) async throws {
        _ = try await guest(.releaseProcess(process: process.process), in: process.machine)
    }

    public func readFile(_ path: String, offset: UInt64, length: Int, in id: VirtualMachineID) async throws
        -> GuestFileChunk
    {
        let request = GuestRequest.readFile(path: path, offset: offset, length: length)
        guard case .fileChunk(let chunk) = try await guest(request, in: id) else { throw unexpected() }
        return chunk
    }

    public func writeFile(_ chunk: GuestFileWrite, in id: VirtualMachineID) async throws {
        _ = try await guest(.writeFile(chunk), in: id)
    }

    public func fileStatus(_ path: String, in id: VirtualMachineID) async throws -> GuestFileStatus {
        guard case .fileStatus(let status) = try await guest(.fileStatus(path: path), in: id) else {
            throw unexpected()
        }
        return status
    }

    public func fileDigest(_ path: String, in id: VirtualMachineID) async throws -> GuestFileDigest {
        guard case .fileDigest(let digest) = try await guest(.fileDigest(path: path), in: id) else {
            throw unexpected()
        }
        return digest
    }

    public func guestInfo(of id: VirtualMachineID) async throws -> GuestInfo {
        guard case .info(let info) = try await guest(.info, in: id) else { throw unexpected() }
        return info
    }

    public func sessionState(of id: VirtualMachineID) async throws -> GuestSessionState {
        guard case .session(let state) = try await guest(.sessionState, in: id) else { throw unexpected() }
        return state
    }

    private func unexpected() -> ServiceError {
        ServiceError.controlFailed("The guest agent sent a reply that does not fit the request.")
    }
}
