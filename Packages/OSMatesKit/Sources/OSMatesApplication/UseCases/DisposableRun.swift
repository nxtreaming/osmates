import Foundation
import OSMatesDomain

// One command in a throwaway clone (ADR-0033): clone, start, copy in, run, copy out, and delete the clone whatever
// happens. The clone is ephemeral, so even a daemon that dies halfway deletes it once its worker stops.
public struct DisposableRun: Sendable {
    public typealias Output = @Sendable (GuestOutputStream, Data) async throws -> Void

    private let service: any VirtualMachineService
    private let transfers: FileTransfers
    private let startTimeout: Duration

    public init(service: any VirtualMachineService, host: any HostFileSystem, startTimeout: Duration = .seconds(180)) {
        self.service = service
        transfers = FileTransfers(service: service, host: host)
        self.startTimeout = startTimeout
    }

    public func perform(_ request: RunRequest, progress: @escaping FileTransfers.Progress, output: @escaping Output)
        async throws -> RunResult
    {
        let name = "\(request.source.prefix(40))-run-\(UUID().uuidString.prefix(8).lowercased())"
        await progress(JobProgress(message: "Cloning \(request.source) as \(name)"))
        let clone = try await service.cloneMachine(
            CloneRequest(source: request.source, snapshot: request.snapshot, name: name, isEphemeral: true))
        do {
            let result = try await run(request, in: clone, progress: progress, output: output)
            await discard(clone)
            return result
        } catch {
            await discard(clone)
            throw error
        }
    }

    private func run(
        _ request: RunRequest, in clone: MachineConfiguration, progress: @escaping FileTransfers.Progress,
        output: @escaping Output
    ) async throws -> RunResult {
        await progress(JobProgress(message: "Starting \(clone.name)"))
        let started = try await service.startMachine(named: clone.name)
        let deadline = ContinuousClock.now + startTimeout
        var status = started
        while status.state == .starting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(250))
            status = try await service.virtualMachines().first { $0.id == clone.id } ?? status
        }
        guard status.state == .running else {
            throw ServiceError.launchFailed("\(clone.name) did not start: \(status.detail ?? status.state.rawValue)")
        }
        _ = try await service.readyGuest(clone.id, timeout: startTimeout)
        for copy in request.copiesIn {
            _ = try await transfers.perform(
                FileTransfer(machine: clone.name, direction: .push, paths: copy, owner: request.process.user),
                in: clone.id, progress: progress)
        }
        await progress(JobProgress(message: "Running \(request.process.arguments.joined(separator: " "))"))
        let process = try await service.startProcess(request.process, in: clone.id)
        let channel = ServiceProcessChannel(service: service, process: process)
        let exit = try await channel.killingOnCancel {
            async let errors: Void = channel.receiveOutput(.standardError) { try await output(.standardError, $0) }
            try await channel.receiveOutput(.standardOutput) { try await output(.standardOutput, $0) }
            try await errors
            return try await channel.waitForExit()
        }
        try? await channel.release()
        // A cancelled run copies nothing out.
        try Task.checkCancellation()
        // Artifacts come back whether the command succeeded or not.
        var copiedOut: [TransferResult] = []
        for copy in request.copiesOut {
            copiedOut.append(
                try await transfers.perform(
                    FileTransfer(machine: clone.name, direction: .pull, paths: copy), in: clone.id,
                    progress: progress))
        }
        return RunResult(clone: clone.name, exit: exit, copiedOut: copiedOut)
    }

    // A running clone is deleted once it stops, a stopped one at once.
    private func discard(_ clone: MachineConfiguration) async {
        if (try? await service.virtualMachines().first(where: { $0.id == clone.id }))?.state.isFinal == false {
            try? await service.stop(clone.id)
        } else {
            try? await service.deleteMachine(named: clone.name)
        }
    }
}
