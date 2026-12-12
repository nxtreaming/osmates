import Foundation
import OSMatesDomain

// The machine's forwards and ssh's streams, through its guest agent (ADR-0084).
extension VirtualMachineRunner {
    func startForwards(_ forwards: [PortForward]) async {
        if forwarding == nil, let listening {
            let name = machineName
            forwarding = PortForwarding(
                listening: listening,
                agent: { [weak self] in
                    guard let self else { throw ServiceError.workerNotReady(name) }
                    return try await self.tunnelAgent()
                },
                record: { [weak self] in await self?.record($0) }, log: log, timing: forwardTiming)
        }
        guard let forwarding, !forwards.isEmpty else { return }
        await forwarding.start(forwards)
    }

    // The worker binds first, so a forward it cannot bind is not recorded.
    func applyForwards(_ change: MachineSettingChange) async throws {
        guard let forwarding else {
            throw ServiceError.forwardUnavailable("This worker has no sockets on the Mac's loopback for forwards.")
        }
        switch change {
        case .forward(let forward): try await forwarding.add(forward)
        case .unforward(let key): await forwarding.remove(key)
        default: break
        }
    }

    func stopForwards() async {
        await forwarding?.stop()
    }

    public func forwards() async throws -> [ForwardStatus] {
        guard let forwarding else {
            return (assignment?.spec.forwards ?? []).map { ForwardStatus(forward: $0, state: .stopped) }
        }
        return await forwarding.statuses()
    }

    // The caller gets one end of a socket pair once the agent connected the other.
    public func openGuestStream(port: UInt16) async throws -> FileHandle {
        guard let forwarding, let socketPairs else {
            throw ServiceError.forwardUnavailable("This worker cannot make streams to the guest.")
        }
        guard let machine, await machine.isRunning else { throw ServiceError.workerNotReady(machineName) }
        try refuseWhilePaused()
        let pair: (local: any HostStream, remote: FileHandle)
        do {
            pair = try socketPairs()
        } catch {
            throw ServiceError.controlFailed("A socket pair could not be made: \(error)")
        }
        try await forwarding.connect(toGuestPort: port, over: pair.local)
        return pair.remote
    }
}
