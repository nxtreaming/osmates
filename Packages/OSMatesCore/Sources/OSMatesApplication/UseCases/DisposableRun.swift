import Foundation
import OSMatesDomain

// One command in a throwaway clone (ADR-0033): clone, start, sign in for the desktop (ADR-0041), push a workspace,
// copy in, run, copy out, take the workspace's diff (ADR-0082), and delete the clone whatever happens, once the person
// no longer has it (ADR-0085). The run's osmatesd owns the clone, so one that dies halfway has its successor stop and
// delete it unless the person has it, and keep it while its workspace's diff was not taken (ADR-0124).
public struct DisposableRun: Sendable {
    public typealias Output = @Sendable (GuestOutputStream, Data) async throws -> Void

    // Where the run tells each step it begins, and a problem of the step it went on after (ADR-0185).
    public struct Steps: Sendable {
        public var begin: @Sendable (RunStep) async -> Void
        public var problem: @Sendable (String) async -> Void

        public init(
            begin: @escaping @Sendable (RunStep) async -> Void, problem: @escaping @Sendable (String) async -> Void
        ) {
            self.begin = begin
            self.problem = problem
        }

        public static let none = Steps(begin: { _ in }, problem: { _ in })
    }

    private let service: VirtualMachineSupervisor
    private let transfers: FileTransfers
    private let startTimeout: Duration

    public init(service: VirtualMachineSupervisor, host: any HostFileSystem, startTimeout: Duration = .seconds(180)) {
        self.service = service
        transfers = FileTransfers(service: service, host: host)
        self.startTimeout = startTimeout
    }

    // The program a run starts once its clone's agent answers, made from the request's.
    public typealias Preparation =
        @Sendable (MachineConfiguration, GuestProcessRequest) async throws
        -> GuestProcessRequest

    // A request that names no machine runs in a clone of the template for agents, which JobQueue makes first when
    // there is none (ADR-0162). A CI runner's slot names its clone, and gives its program the runner's configuration
    // once the clone's agent answers (ADR-0184).
    public func perform(
        _ request: RunRequest, named given: String? = nil, preparing: Preparation? = nil,
        progress: @escaping FileTransfers.Progress, output: @escaping Output, steps: Steps = .none
    ) async throws -> RunResult {
        if request.workspace != nil, service.workspaces() == nil {
            throw ServiceError.workspaceRefused("osmatesd has no workspaces.")
        }
        let source: String
        let sourceHostName: String
        if let named = request.source {
            source = named
            sourceHostName = (try? await service.library.machine(named: named).hostName) ?? HostName.base(from: named)
        } else {
            let template = try await service.agentTemplate()
            source = template.name
            sourceHostName = template.hostName
        }
        // A host name too, from the source's (ADR-0235).
        let name = given ?? "\(sourceHostName.prefix(40))-run-\(UUID().uuidString.prefix(8).lowercased())"
        await steps.begin(.clone)
        await progress(JobProgress(message: "Cloning \(host: source) as \(host: name)"))
        let clone = try await service.cloneMachine(
            CloneRequest(
                source: source, snapshot: request.snapshot, name: name, isEphemeral: true, clipboard: .off,
                shares: [], muted: true, keepsDisc: false),
            ownedByRun: true)
        do {
            let result = try await run(
                request, from: source, in: clone, preparing: preparing, progress: progress, output: output,
                steps: steps)
            await discard(clone, workspace: .taken, progress: progress, steps: steps)
            return result
        } catch {
            // A cancelled run's workspace goes with its clone; any other failure has the stop take the diff, and a
            // stop that cannot keeps the clone.
            let cancelled = error is CancellationError || Task.isCancelled
            await discard(clone, workspace: cancelled ? .discard : .take, progress: progress, steps: steps)
            guard !cancelled, request.workspace != nil, let diff = error as? WorkspaceDiffFailure else { throw error }
            throw ServiceError.workspaceRefused(
                "The workspace's diff failed: \(diff.error). \(clone.name) stops taking it once more, and is kept "
                    + "with its workspace if that fails too, until its diff is taken or it is deleted.")
        }
    }

    private struct WorkspaceDiffFailure: Error {
        var error: any Error
    }

    private func run(
        _ request: RunRequest, from source: String, in clone: MachineConfiguration, preparing: Preparation?,
        progress: @escaping FileTransfers.Progress, output: @escaping Output, steps: Steps
    ) async throws -> RunResult {
        await steps.begin(.start)
        let status = try await start(clone, of: source, queue: request.queue, progress: progress)
        guard status.state == .running else {
            throw ServiceFailure(explanation: JobQueue.notStarted(status))
        }
        let waiting: HostText = "Waiting for the guest agent of \(host: clone.name)"
        // The command runs whatever the guest's network and clock are; the result says what they were (ADR-0078).
        let readiness = try await service.readyGuest(clone.id, timeout: startTimeout) { silence in
            await progress(JobProgress(message: silence.map { "\(waiting): \($0)" } ?? waiting))
        }.readiness
        let owner = try await account(for: request, from: source, in: clone, progress: progress, steps: steps)
        if let workspace = request.workspace {
            await steps.begin(.workspace)
            _ = try await service.pushWorkspace(workspace, to: clone.name, replace: false, progress: progress)
        }
        if !request.copiesIn.isEmpty {
            await steps.begin(.copyIn)
        }
        for copy in request.copiesIn {
            _ = try await transfers.perform(
                FileTransfer(machine: clone.name, direction: .push, paths: copy, owner: owner),
                in: clone.id, progress: progress)
        }
        let process = try await preparing?(clone, request.process) ?? request.process
        let running = JobProgress(message: "Running \(host: process.arguments.joined(separator: " "))")
        await steps.begin(.program)
        await progress(running)
        let channel = try await service.startFollowing(process, in: clone.id, machine: clone.name) {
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
        if !request.copiesOut.isEmpty {
            await steps.begin(.copyOut)
        }
        var copiedOut: [TransferResult] = []
        for copy in request.copiesOut {
            copiedOut.append(
                try await transfers.perform(
                    FileTransfer(machine: clone.name, direction: .pull, paths: copy), in: clone.id,
                    progress: progress))
        }
        var diff: WorkspaceDiffResult?
        if request.workspace != nil {
            await steps.begin(.diff)
            do {
                diff = try await service.diffWorkspace(
                    of: clone.name, output: request.diffOutput, progress: progress)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw WorkspaceDiffFailure(error: error)
            }
        }
        return RunResult(
            clone: clone.name, machine: clone.id, exit: exit, copiedOut: copiedOut, readiness: readiness,
            workspace: diff)
    }

    // The clone is gone once its run ends, so a refusal names its source and offers no start of it (ADR-0104,
    // ADR-0132).
    private func start(
        _ clone: MachineConfiguration, of source: String, queue: Bool, progress: @escaping FileTransfers.Progress
    ) async throws -> VirtualMachineStatus {
        await progress(JobProgress(message: "Starting \(host: clone.name)"))
        let started: VirtualMachineStatus
        do {
            started = try await service.startMachine(named: clone.name, options: StartOptions(queue: queue))
        } catch ServiceError.macOSMachineLimit(_, let running, let othersHoldSlots, _) {
            throw ServiceError.macOSMachineLimit(
                machine: "A clone of \(source)", running: running, othersHoldSlots: othersHoldSlots, canWait: false)
        } catch ServiceError.hardwareModelUnsupported(_, let installedOn, let runningOn) {
            throw ServiceError.hardwareModelUnsupported(machine: source, installedOn: installedOn, runningOn: runningOn)
        }
        let lookUp: (VirtualMachineStatus) async throws -> VirtualMachineStatus = { status in
            if let listed = try await service.virtualMachines().first(where: { $0.id == clone.id }) { return listed }
            return try await endedStatus(of: clone, after: status)
        }
        return try await JobQueue.waitWhileStarting(started, within: startTimeout, in: service, lookUp: lookUp) {
            status in
            await progress(JobProgress(message: status.startWait?.text ?? "Starting \(host: clone.name)"))
        }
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
        for request: RunRequest, from source: String, in clone: MachineConfiguration,
        progress: @escaping FileTransfers.Progress, steps: Steps
    ) async throws -> String? {
        var user = request.process.user
        if request.process.runsOnDesktop {
            var session = try await settledSession(of: clone, source: source)
            if session.showsLoginScreen {
                await steps.begin(.signIn)
                await progress(JobProgress(message: "Signing in to \(host: clone.name)"))
                session = try await signIn(clone, of: source)
            }
            user = user ?? session.user
        }
        return clone.operatingSystem == .windows ? nil : user
    }

    // A later attempt verifies a sign-in that came through late without typing again (ADR-0145).
    private func signIn(_ clone: MachineConfiguration, of source: String) async throws -> GuestSessionState {
        var attempts = 0
        while true {
            attempts += 1
            let verification: Verification
            do {
                verification = try await service.signIn(clone.name, assumingLocked: false)
            } catch ServiceError.noPassword {
                // The clone has the source's password, so it is the source's to set.
                var refusal = ServiceError.noPassword(machine: source).explanation
                refusal.problem = "\(host: source) cannot run a program on the desktop: " + refusal.problem
                throw ServiceFailure(explanation: refusal)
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
    // shows. The wait counts, on osmatesd's clock, only the time the guest writes nothing to its disks and its session
    // stays as it was, up to `startTimeout`, and 10 minutes in all (ADR-0071). A Linux desktop's account has no
    // password: its login screen waits for the autologin, and one that stays is refused (ADR-0136). A Linux clone with
    // a display waits for a session with a user, through answers early in its boot that are not graphical yet.
    private func settledSession(of clone: MachineConfiguration, source: String) async throws -> GuestSessionState {
        let started = service.now
        var counted = Duration.zero
        var last = started
        var previous: GuestSessionState?
        var reason = "it showed no login screen"
        var silence: GuestSilence?
        let waitsForAutologin = clone.operatingSystem == .linux
        let waitsForDesktop = waitsForAutologin && clone.display != nil
        while true {
            var changed = false
            do {
                let session = try await service.sessionState(of: clone.id)
                if session.user != nil { return session }
                if !session.isGraphical, !waitsForDesktop { return session }
                if session.showsLoginScreen, !waitsForAutologin { return session }
                changed = previous.map { $0 != session } ?? false
                previous = session
            } catch {
                reason = String(describing: error)
            }
            do {
                silence = try await service.waitForGuestAgent(of: clone.id, upTo: .zero).silence
            } catch ServiceError.machinePaused(let name, let detail, let reason) {
                // Only a hold of the host's, which may outlast the settle, refuses the wait (ADR-0073 point 2).
                throw ServiceError.machinePaused(name, detail, reason: reason)
            } catch {
                silence = nil
            }
            let now = service.now
            let wrote = silence?.sinceWrite.map { $0 < max(now - last, Self.writeWindow) } ?? false
            if !changed, !wrote {
                counted += now - last
            }
            last = now
            guard counted < startTimeout, now - started < Self.longestSettle else {
                if waitsForAutologin, previous?.showsLoginScreen == true {
                    throw ServiceError.controlFailed(
                        "\(source) shows its login screen, which OSMates keeps no password for; a Linux desktop signs "
                            + "in by itself only when it starts.")
                }
                if waitsForDesktop, previous?.isGraphical == false {
                    throw ServiceError.controlFailed(
                        "\(source) has no desktop: its guest reports no graphical session.")
                }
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

    // A failure is the job's last progress, and the delete step's problem.
    private func discard(
        _ clone: MachineConfiguration, workspace: WorkspaceAtStop, progress: @escaping FileTransfers.Progress,
        steps: Steps
    ) async {
        await steps.begin(.delete)
        do {
            try await service.discardRunClone(clone.id, workspace: workspace)
        } catch {
            let problem: HostText =
                "\(host: clone.name) could not be stopped and deleted: \(ServiceError.text(of: error))"
            await steps.problem(problem.description)
            await progress(JobProgress(message: problem))
        }
    }
}
