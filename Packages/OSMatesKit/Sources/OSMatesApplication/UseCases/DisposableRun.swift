import Foundation
import OSMatesDomain

// One command in a throwaway clone (ADR-0033): clone, start, sign in for the desktop (ADR-0041), copy in, run, copy
// out, and delete the clone whatever happens. The clone is ephemeral, so even a daemon that dies halfway deletes it
// once its worker stops.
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
            CloneRequest(
                source: request.source, snapshot: request.snapshot, name: name, isEphemeral: true, clipboard: .off,
                shares: []))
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
            if let listed = try await service.virtualMachines().first(where: { $0.id == clone.id }) {
                status = listed
            } else {
                status = try await endedStatus(of: clone, after: status)
            }
        }
        guard status.state == .running else {
            if let problem = status.networkProblem {
                throw ServiceError.networkUnavailable(problem)
            }
            throw ServiceError.launchFailed("\(clone.name) did not start: \(status.detail ?? status.state.rawValue)")
        }
        let waiting = "Waiting for the guest agent of \(clone.name)"
        // The command runs whatever the guest's network and clock are; the result says what they were (ADR-0078).
        let readiness = try await service.readyGuest(clone.id, timeout: startTimeout) { silence in
            await progress(JobProgress(message: silence.map { "\(waiting): \($0)" } ?? waiting))
        }.readiness
        let owner = try await account(for: request, in: clone, progress: progress)
        for copy in request.copiesIn {
            _ = try await transfers.perform(
                FileTransfer(machine: clone.name, direction: .push, paths: copy, owner: owner),
                in: clone.id, progress: progress)
        }
        let running = JobProgress(message: "Running \(request.process.arguments.joined(separator: " "))")
        await progress(running)
        let channel = try await service.startFollowing(request.process, in: clone.id, machine: clone.name) {
            silence in
            await progress(silence.map { JobProgress(message: "\(waiting): \($0)") } ?? running)
        }
        let exit = try await channel.killingOnCancel {
            async let errors: Void = channel.receiveOutput(.standardError) { try await output(.standardError, $0) }
            try await channel.receiveOutput(.standardOutput) { try await output(.standardOutput, $0) }
            try await errors
            return try await channel.waitForExit()
        }
        await channel.releaseWhenAnswered()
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
        return RunResult(clone: clone.name, exit: exit, copiedOut: copiedOut, readiness: readiness)
    }

    // osmatesd deletes a clone that ended at once, which its last state event still tells.
    private func endedStatus(of clone: MachineConfiguration, after status: VirtualMachineStatus) async throws
        -> VirtualMachineStatus
    {
        let events = try await service.events(after: nil, of: clone.id.description, waiting: .zero)
        for event in events.reversed() {
            guard case .state(let state, let detail) = event.kind else { continue }
            var ended = status
            ended.state = state
            ended.detail = detail
            return ended
        }
        return status
    }

    // The account that owns what is copied in, the one the program runs as (ADR-0041). Windows takes no owner.
    private func account(
        for request: RunRequest, in clone: MachineConfiguration,
        progress: @escaping FileTransfers.Progress
    ) async throws -> String? {
        var user = request.process.user
        if request.process.runsOnDesktop {
            var session = try await settledSession(of: clone)
            if session.showsLoginScreen {
                await progress(JobProgress(message: "Signing in to \(clone.name)"))
                session = try await signIn(clone, of: request.source)
            }
            user = user ?? session.user
        }
        return clone.operatingSystem == .windows ? nil : user
    }

    // A login screen that has just shown loses keys, more so on a busy host. Windows then says the password is
    // incorrect, which the next sign-in's Return only dismisses, so the third one signs in. A sign-in that comes
    // through late is verified by the next one without typing.
    private func signIn(_ clone: MachineConfiguration, of source: String) async throws -> GuestSessionState {
        var attempts = 0
        while true {
            attempts += 1
            let verification: Verification
            do {
                verification = try await service.signIn(clone.name, assumingLocked: false)
            } catch ServiceError.noPassword {
                // The clone has the source's password, so it is the source's to set.
                throw ServiceError.controlFailed(
                    "\(source) cannot run a program on the desktop: \(ServiceError.noPassword(machine: source))")
            } catch {
                throw ServiceError.controlFailed("\(source) cannot run a program on the desktop: \(error)")
            }
            if verification.status == .verified { return try await service.sessionState(of: clone.id) }
            guard verification.status == .failed, attempts < Self.signInAttempts else {
                throw ServiceError.controlFailed("\(clone.name) could not be signed in: \(verification)")
            }
        }
    }

    private static let signInAttempts = 3

    // A Windows clone sets up its new devices, and may restart, while its agent answers and before any login screen
    // shows. The wait counts only the time the guest writes nothing to its disks and its session stays as it was, up
    // to `startTimeout`, and 10 minutes in all (ADR-0071).
    private func settledSession(of clone: MachineConfiguration) async throws -> GuestSessionState {
        let started = ContinuousClock.now
        var counted = Duration.zero
        var last = started
        var previous: GuestSessionState?
        var reason = "it showed no login screen"
        var silence: GuestSilence?
        while true {
            var changed = false
            do {
                let session = try await service.sessionState(of: clone.id)
                if !session.isGraphical || session.user != nil || session.showsLoginScreen { return session }
                changed = previous.map { $0 != session } ?? false
                previous = session
            } catch {
                reason = String(describing: error)
            }
            silence = try? await service.waitForGuestAgent(of: clone.id, upTo: .zero).silence
            let now = ContinuousClock.now
            let wrote = silence?.sinceWrite.map { $0 < max(now - last, Self.writeWindow) } ?? false
            if !changed, !wrote {
                counted += now - last
            }
            last = now
            guard counted < startTimeout, now - started < Self.longestSettle else {
                throw ServiceError.controlFailed(
                    "\(clone.name) did not settle for a program on the desktop: \(reason)."
                        + (silence.map { " \($0)" } ?? ""))
            }
            try await Task.sleep(for: Self.settlePoll)
        }
    }

    static let longestSettle = Duration.seconds(10 * 60)
    // Longer than the worker's look at the guest's writes, every 2 s.
    static let writeWindow = Duration.seconds(3)
    static let settlePoll = Duration.milliseconds(500)

    // A running clone is deleted once it stops, a stopped one at once.
    private func discard(_ clone: MachineConfiguration) async {
        if (try? await service.virtualMachines().first(where: { $0.id == clone.id }))?.state.isFinal == false {
            try? await service.stop(clone.id)
        } else {
            try? await service.deleteMachine(named: clone.name)
        }
    }
}
