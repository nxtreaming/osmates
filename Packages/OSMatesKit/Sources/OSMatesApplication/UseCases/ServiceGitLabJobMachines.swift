import Foundation
import OSMatesDomain
import Synchronization

// The custom executor's machines through the person's own requests to osmatesd, as `osmates vm clone --ephemeral
// --owner-pid`, `vm start --wait agent --queue`, `vm exec --stdin` and `vm delete` make them (ADR-0184).
public struct ServiceGitLabJobMachines: GitLabJobMachines {
    private let service: any VirtualMachineService & JobService
    private let stopBound: Duration

    public init(service: any VirtualMachineService & JobService, stopBound: Duration = .seconds(200)) {
        self.service = service
        self.stopBound = stopBound
    }

    public func source(named name: String) async throws -> CIRunnerSource {
        guard let machine = try await service.info(of: name).configuration else {
            throw ServiceError.noSuchMachine(name)
        }
        return CIRunnerSource(system: machine.operatingSystem, user: machine.account.user)
    }

    // As a throwaway run's clone: no shares, the clipboard off, muted and without a disc (ADR-0033).
    public func clone(_ source: String, as name: String, owner: Int32) async throws {
        _ = try await service.cloneMachine(
            CloneRequest(
                source: source, name: name, isEphemeral: true, ownerProcess: owner, clipboard: .off, shares: [],
                muted: true, keepsDisc: false))
    }

    public func start(_ machine: String, progress: @escaping @Sendable (String) async -> Void) async throws {
        let job = try await service.startJob(
            .startMachine(name: machine, readiness: .agent, options: StartOptions(opensWindow: false, queue: true)))
        var told: String?
        while true {
            let status = try await service.job(job.id, waiting: .seconds(10))
            if let message = status.progress?.message.description, message != told {
                told = message
                await progress(message)
            }
            switch status.state {
            case .running: continue
            case .succeeded: return
            case .failed:
                throw status.failure ?? ServiceFailure(explanation: Explanation(problem: "\(machine) did not start."))
            case .cancelled: throw CancellationError()
            }
        }
    }

    // A cancel kills the program once the guest agent answers.
    public func run(
        _ process: GuestProcessRequest, input: Data, in machine: String,
        output: @escaping @Sendable (GuestOutputStream, Data) async throws -> Void
    ) async throws -> GuestProcessState {
        let id = try await service.info(of: machine).status.id
        let channel = try await service.startFollowing(process, in: id, machine: machine)
        let exit = try await channel.killingOnCancel {
            let pending = Pending(input)
            async let feeding: Void = channel.sendInput { pending.next() }
            async let errors: Void = channel.receiveOutput(.standardError) { try await output(.standardError, $0) }
            try await channel.receiveOutput(.standardOutput) { try await output(.standardOutput, $0) }
            try await errors
            try await feeding
            return try await channel.waitForExit()
        }
        await channel.releaseWhenAnswered()
        return exit
    }

    // An ephemeral clone goes once it stops; one that stopped already, or is not ephemeral, is deleted.
    public func delete(_ machine: String) async throws -> Bool {
        guard let status = try await listed(machine) else { return false }
        if !status.state.isFinal {
            _ = try await service.stop(status.id, force: true, workspace: .discard, discardingMemory: true)
        }
        let deadline = ContinuousClock.now + stopBound
        while let current = try await listed(machine), ContinuousClock.now < deadline {
            if current.state.isFinal {
                do {
                    try await service.deleteMachine(named: machine)
                } catch ServiceError.noSuchMachine {
                    return true
                }
                return true
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        guard try await listed(machine) == nil else {
            throw ServiceError.controlFailed("\(machine) did not stop within \(stopBound.components.seconds) seconds.")
        }
        return true
    }

    private func listed(_ machine: String) async throws -> VirtualMachineStatus? {
        try await service.library().machines.first { $0.status.name == machine }?.status
    }

    // The script in chunks the agent takes, then the end of the input.
    private final class Pending: Sendable {
        private let chunks: Mutex<[Data]>

        init(_ data: Data) {
            var chunks: [Data] = []
            var start = data.startIndex
            while start < data.endIndex {
                let end =
                    data.index(start, offsetBy: GuestProcessLimits.maximumChunk, limitedBy: data.endIndex)
                    ?? data.endIndex
                chunks.append(data[start..<end])
                start = end
            }
            self.chunks = Mutex(chunks)
        }

        func next() -> Data? {
            chunks.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }
    }
}
