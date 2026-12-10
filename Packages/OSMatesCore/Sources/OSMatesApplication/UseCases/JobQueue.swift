import Foundation
import OSMatesDomain

// Runs long operations as jobs in osmatesd, keeps their status and output, and forgets them a while after they end
// (ADR-0031). A job's handle works from any client and outlives the connection that started it.
public actor JobQueue {
    private struct Entry {
        var status: JobStatus
        var task: Task<Void, Never>?
        var finishedAt: SuspendingClock.Instant?
        // The progress before the guest's agent went silent, which comes back once it answers (ADR-0071).
        var beforeSilence: JobProgress??
        // A client read its final status or the end of its output (ADR-0093 point 7).
        var isRead = false
        // The call that started it, which its end in the audit trail refers to (ADR-0098).
        var ticket: AuditTicket?
    }

    // Creations run only as jobs, through the supervisor's own call for them (ADR-0047).
    private let service: VirtualMachineSupervisor
    private let output: any JobOutputStore
    private let host: any HostFileSystem
    private let retention: Duration
    private let startTimeout: Duration
    // A drain of an update takes no new job (ADR-0093 point 7).
    private let gate: UpdateGate
    private let audit: (any AuditRecorder)?
    // An agent's program's output also goes to its session's recording (ADR-0101 point 7).
    private let recording: (any SessionRecording)?
    // Update macOS…, which saves the machine before it installs (ADR-0133).
    private let macOSUpdates: MacOSUpdates?
    // Templates through OCI registries (ADR-0186).
    private let images: MachineImages?
    private var entries: [JobID: Entry] = [:]

    public init(
        service: VirtualMachineSupervisor, output: any JobOutputStore, host: any HostFileSystem,
        retention: Duration = .seconds(60 * 60), startTimeout: Duration = .seconds(180),
        gate: UpdateGate = UpdateGate(),
        audit: (any AuditRecorder)? = nil, recording: (any SessionRecording)? = nil,
        macOSUpdates: MacOSUpdates? = nil, images: MachineImages? = nil
    ) {
        self.macOSUpdates = macOSUpdates
        self.images = images
        self.gate = gate
        self.audit = audit
        self.recording = recording
        self.service = service
        self.output = output
        self.host = host
        self.retention = retention
        self.startTimeout = startTimeout
    }

    static let maximumWait = Duration.seconds(30)

    private func setProgress(_ progress: JobProgress, of id: JobID) {
        guard entries[id]?.status.state == .running else { return }
        entries[id]?.status.progress = progress
        entries[id]?.status.updatedAt = .now
    }

    // While the guest's agent does not answer, the progress says so and what the guest does (ADR-0071).
    private func noteSilence(_ silence: GuestSilence?, of id: JobID, machine: String) {
        guard let entry = entries[id], entry.status.state == .running else { return }
        if let silence {
            if entry.beforeSilence == nil {
                entries[id]?.beforeSilence = .some(entry.status.progress)
            }
            entries[id]?.status.progress = JobProgress(
                message: "Waiting for the guest agent of \(host: machine): \(silence)")
        } else if let before = entry.beforeSilence {
            entries[id]?.status.progress = before
            entries[id]?.beforeSilence = nil
        }
        entries[id]?.status.updatedAt = .now
    }

    private func silenceNote(of id: JobID, machine: String) -> FollowedProcess.Note {
        { [weak self] silence in await self?.noteSilence(silence, of: id, machine: machine) }
    }

    private func write(_ data: Data, to stream: GuestOutputStream, of id: JobID) async throws {
        guard !data.isEmpty else { return }
        try await output.append(data, to: stream, of: id)
        entries[id]?.status.output[stream, default: 0] += UInt64(data.count)
        entries[id]?.status.updatedAt = .now
        if let recording, let ticket = entries[id]?.ticket {
            await recording.output(ticket, job: id, stream, data)
        }
    }

    // The step before ends as this one begins (ADR-0185).
    private func begin(_ step: RunStep, of id: JobID) {
        guard entries[id]?.status.state == .running else { return }
        let now = Date.now
        var steps = entries[id]?.status.steps ?? []
        if let last = steps.indices.last, steps[last].ended == nil {
            steps[last].ended = now
        }
        steps.append(JobStep(step, started: now))
        entries[id]?.status.steps = steps
        entries[id]?.status.updatedAt = now
    }

    private func noteProblem(_ problem: String, of id: JobID) {
        guard entries[id]?.status.state == .running, let last = entries[id]?.status.steps?.indices.last else { return }
        entries[id]?.status.steps?[last].problem = problem
    }

    private func finish(_ id: JobID, _ state: JobState, result: JobResult? = nil, failure: ServiceFailure? = nil) {
        if let before = entries[id]?.beforeSilence {
            entries[id]?.status.progress = before
            entries[id]?.beforeSilence = nil
        }
        if let last = entries[id]?.status.steps?.indices.last, entries[id]?.status.steps?[last].ended == nil {
            entries[id]?.status.steps?[last].ended = .now
        }
        entries[id]?.status.state = state
        entries[id]?.status.result = result
        entries[id]?.status.failure = failure
        entries[id]?.status.updatedAt = .now
        entries[id]?.task = nil
        entries[id]?.finishedAt = .now
        guard let entry = entries[id], audit != nil || recording != nil else { return }
        let (audit, recording) = (audit, recording)
        Task {
            await audit?.jobEnded(entry.status, ticket: entry.ticket)
            if let ticket = entry.ticket {
                await recording?.jobEnded(ticket, entry.status)
            }
        }
    }

    private func prune() async {
        let now = SuspendingClock.now
        for (id, entry) in entries {
            guard let finished = entry.finishedAt, now - finished > retention else { continue }
            entries[id] = nil
            await output.remove(id)
        }
    }

    private func execute(_ id: JobID, _ request: JobRequest, media: HandedSource?) async {
        let progress: FileTransfers.Progress = { [weak self] progress in await self?.setProgress(progress, of: id) }
        do {
            let result = try await perform(request, id: id, media: media, progress: progress)
            try Task.checkCancellation()
            finish(id, .succeeded, result: result)
        } catch is CancellationError {
            finish(id, .cancelled)
        } catch {
            finish(
                id, Task.isCancelled ? .cancelled : .failed, failure: ServiceFailure(explanation: Explanation(error)))
        }
    }

    private func perform(
        _ request: JobRequest, id: JobID, media: HandedSource?, progress: @escaping FileTransfers.Progress
    ) async throws -> JobResult {
        let write: DisposableRun.Output = { [weak self] stream, data in try await self?.write(data, to: stream, of: id)
        }
        switch request {
        case .createMachine(let machine):
            await progress(JobProgress(.preparing))
            let made = try await following(id) { [service] steps in
                try await service.createMachine(machine, media: media, job: id, progress: steps)
            }
            return .machine(MachineDetails(made))
        case .resumeCreation(let name):
            await progress(JobProgress(.preparing))
            let made = try await following(id) { [service] steps in
                try await service.resumeCreation(named: name, media: media, job: id, progress: steps)
            }
            return .machine(MachineDetails(made))
        case .cloneMachine(var clone):
            // A clone that names no machine takes the template for agents, made first when there is none (ADR-0162).
            let source: String
            if let named = clone.source {
                source = named
            } else {
                source = try await agentTemplate(making: id)
                clone.source = source
            }
            await progress(JobProgress(message: "Cloning \(host: source) as \(host: clone.name)"))
            return .machine(try await service.cloneMachine(clone))
        case .deleteMachine(let name):
            await progress(JobProgress(message: "Deleting \(host: name)"))
            let creation =
                MachineReference(name).resolve(
                    try await service.creations(), id: \.id, name: \.name, hostName: { $0.hostName }) != nil
            try await service.deleteMachine(named: name)
            return .deleted(creation: creation)
        case .startMachine(let name, let readiness, let options):
            return try await start(name, readiness: readiness, options: options, progress: progress)
        case .suspend(let machine):
            await progress(JobProgress(message: "Saving \(host: machine)'s memory to suspend it"))
            return .suspended(try await service.suspendMachine(named: machine))
        case .snapshot(let machine, let name, let includingMemory, let force):
            await progress(JobProgress(message: "Snapshotting \(host: machine)"))
            return .snapshot(
                try await service.createSnapshot(
                    of: machine, named: name, includingMemory: includingMemory, force: force))
        case .revert(let machine, let snapshot):
            await progress(JobProgress(message: "Reverting \(host: machine) to \(host: snapshot)"))
            return .reverted(try await service.revert(machine, to: snapshot))
        case .execute(let machine, let process, let input):
            return .process(try await execute(process, input: input, in: running(machine), job: id, output: write))
        case .run(var run):
            if run.source == nil {
                run.source = try await agentTemplate(making: id)
            }
            let disposable = DisposableRun(service: service, host: host, startTimeout: startTimeout)
            let steps = DisposableRun.Steps(
                begin: { [weak self] step in await self?.begin(step, of: id) },
                problem: { [weak self] problem in await self?.noteProblem(problem, of: id) })
            return .run(try await disposable.perform(run, progress: progress, output: write, steps: steps))
        case .transfer(let transfer):
            return .transfer(
                try await FileTransfers(service: service, host: host)
                    .perform(transfer, in: running(transfer.machine).id, progress: progress))
        case .clipboard(let transfer):
            return .clipboard(try await copyClipboardFiles(transfer, progress: progress))
        case .compactDisk(let machine):
            let message: HostText = "Compacting the disk of \(host: machine)"
            await progress(JobProgress(fraction: 0, message: message))
            // The store reports from its copy's thread; the newest fraction is enough.
            let (fractions, reporter) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
            let reporting = Task {
                for await fraction in fractions {
                    await progress(JobProgress(fraction: fraction, message: message))
                }
            }
            defer { reporting.cancel() }
            let compaction = try await service.compactDisk(named: machine, job: id) { reporter.yield($0) }
            reporter.finish()
            await reporting.value
            return .compaction(compaction)
        case .growDisk(let machine, let size):
            return .diskGrowth(try await growDisk(machine, to: size, job: id, progress: progress))
        case .workspacePush(let machine, let request, let replace):
            return .workspace(
                try await service.pushWorkspace(request, to: machine, replace: replace, progress: progress))
        case .workspaceDiff(let machine, let output):
            return .workspaceDiff(try await service.diffWorkspace(of: machine, output: output, progress: progress))
        case .exportDisk(let request):
            return .exported(try await exportDisk(request, job: id, into: media, progress: progress))
        case .moveMachine(let request):
            return .moved(try await moveMachine(request, job: id, progress: progress))
        case .updateFirmware(let machine, let withoutAgent):
            return .firmwareUpdate(
                try await service.updateFirmware(
                    named: machine, withoutAgent: withoutAgent, job: id,
                    progress: { await progress(JobProgress(message: $0)) }))
        case .moveImageCache(let request):
            return .imageCacheMoved(try await moveImageCache(request, job: id, progress: progress))
        case .pushTemplate(let request):
            guard let images else { throw ServiceError.invalidInput("This osmatesd pushes no templates.") }
            return .pushed(try await images.push(request, job: id, progress: progress))
        case .pullTemplate(let request):
            guard let images else { throw ServiceError.invalidInput("This osmatesd pulls no templates.") }
            return .pulled(try await images.pull(request, progress: progress))
        case .updateMacOS(let machine, let label, let install):
            guard let macOSUpdates else { throw ServiceError.invalidInput("This osmatesd does not update macOS.") }
            return .macOSUpdate(
                try await macOSUpdates.update(
                    machine: machine, label: label, install: install,
                    progress: { await progress(JobProgress(message: $0)) }, output: write))
        }
    }

    // The copy, then its reading back; a cancel leaves the machine where it was (ADR-0159).
    private func moveMachine(
        _ request: MachineMoveRequest, job: JobID, progress: @escaping FileTransfers.Progress
    ) async throws -> MachineMoveResult {
        await progress(JobProgress(fraction: 0, message: "Moving \(host: request.machine) to \(host: request.volume)"))
        let (reports, reporter) = AsyncStream.makeStream(of: MoveProgress.self, bufferingPolicy: .bufferingNewest(1))
        let reporting = Task {
            for await report in reports {
                let message = MachineMoveResult.progress(
                    copied: report.copied, checked: report.checked, total: report.total)
                await progress(JobProgress(fraction: report.fraction, message: message))
            }
        }
        defer { reporting.cancel() }
        let result = try await service.moveMachine(request, job: job) { reporter.yield($0) }
        reporter.finish()
        await reporting.value
        return result
    }

    // The copies, then their reading back; a cancel leaves the cache where it was, and moving there again goes on from
    // the copies (ADR-0068).
    private func moveImageCache(
        _ request: ImageCacheMoveRequest, job: JobID, progress: @escaping FileTransfers.Progress
    ) async throws -> ImageCacheMoveResult {
        await progress(JobProgress(fraction: 0, message: "Moving the image cache"))
        let (reports, reporter) = AsyncStream.makeStream(of: MoveProgress.self, bufferingPolicy: .bufferingNewest(1))
        let reporting = Task {
            for await report in reports {
                let message = MachineMoveResult.progress(
                    copied: report.copied, checked: report.checked, total: report.total)
                await progress(JobProgress(fraction: report.fraction, message: message))
            }
        }
        defer { reporting.cancel() }
        let result = try await service.moveImageCache(request, job: job) { reporter.yield($0) }
        reporter.finish()
        await reporting.value
        return result
    }

    // Its creation's steps are the job's progress while it is made.
    private func agentTemplate(making id: JobID) async throws -> String {
        try await following(id) { [service] steps in
            try await service.agentTemplate(making: id, progress: steps).name
        }
    }

    // The client's file comes as the job's one handed file, kept open for the job's life (ADR-0147 point 8).
    private func exportDisk(
        _ request: DiskExportRequest, job: JobID, into media: HandedSource?,
        progress: @escaping FileTransfers.Progress
    ) async throws -> DiskExportResult {
        defer { media?.closeAll() }
        guard let destination = media?.file else {
            throw ServiceError.invalidInput("An export writes into one file the client opened.")
        }
        let message: HostText = "Exporting disk \(request.disk) of \(host: request.machine)"
        await progress(JobProgress(fraction: 0, message: message))
        let (reads, reporter) = AsyncStream.makeStream(
            of: (UInt64, UInt64).self, bufferingPolicy: .bufferingNewest(1))
        let reporting = Task {
            for await (read, total) in reads {
                let fraction = total == 0 ? 1 : min(1, Double(read) / Double(total))
                await progress(JobProgress(fraction: fraction, message: DiskExportResult.progress(read, of: total)))
            }
        }
        defer { reporting.cancel() }
        let result = try await service.exportDisk(request, into: destination, job: job) {
            reporter.yield(($0, $1))
        }
        reporter.finish()
        await reporting.value
        return result
    }

    // Only a macOS disk's recovery container reports a fraction (ADR-0088).
    private func growDisk(
        _ machine: String, to size: UInt64, job: JobID, progress: @escaping FileTransfers.Progress
    ) async throws -> DiskGrowthResult {
        await progress(JobProgress(message: "Growing the disk image of \(host: machine)"))
        let (fractions, reporter) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
        let reporting = Task {
            for await fraction in fractions {
                await progress(
                    JobProgress(fraction: fraction, message: "Moving macOS' recovery container to the disk's end"))
            }
        }
        defer { reporting.cancel() }
        let result = try await service.growDisk(named: machine, to: size, job: job) { reporter.yield($0) }
        reporter.finish()
        await reporting.value
        return result
    }

    // As the worker copies them on a paste, without its window: through osmatesd and the agent's archive as the user.
    private func copyClipboardFiles(_ transfer: ClipboardFileTransfer, progress: @escaping FileTransfers.Progress)
        async throws -> ClipboardFileCopy
    {
        let machine = try await running(transfer.machine)
        let clipboard = ServiceGuestClipboard(service: service, machine: machine.id, name: machine.name)
        let files = ClipboardFiles(clipboard: clipboard, host: host)
        let report: ClipboardFiles.Progress = { fraction in
            await progress(JobProgress(fraction: fraction, message: "Copying the files"))
        }
        switch transfer.direction {
        case .toGuest:
            return try await files.put(transfer.paths, origin: .host, concealed: false, progress: report).copy
        case .toMac:
            guard let folder = transfer.paths.first, transfer.paths.count == 1 else {
                throw ServiceError.invalidGuestRequest("Name the one folder on this Mac the files go in.")
            }
            let state = try await clipboard.state()
            if let reason = state.withholding {
                throw ServiceError.clipboardWithheld(reason)
            }
            return try await files.copyToMac(state, into: folder, progress: report)
        }
    }

    // Each step the creation reports is the job's progress in turn, none sampled away, and joins the job's steps; the
    // last stays the job's progress until the job ends.
    private func following<Made: Sendable>(
        _ id: JobID, _ creation: (@escaping VirtualMachineSupervisor.CreationProgress) async throws -> Made
    ) async throws -> Made {
        let (updates, reporter) = AsyncStream.makeStream(of: JobProgress.self, bufferingPolicy: .unbounded)
        let applying = Task {
            for await update in updates {
                setProgress(update, of: id)
                if let step = update.step, entries[id]?.status.state == .running {
                    entries[id]?.status.note(step)
                }
            }
        }
        let made: Result<Made, any Error>
        do {
            made = .success(try await creation { reporter.yield($0) })
        } catch {
            made = .failure(error)
        }
        reporter.finish()
        await applying.value
        return try made.get()
    }

    // MARK: - Updates (ADR-0093)

    // The jobs an update waits for or cancels; a creation's are the creation's, which the plan lists apart.
    public func runningJobs() -> [JobStatus] {
        entries.values.map(\.status).filter { status in
            status.state == .running && status.kind != .createMachine && status.kind != .resumeCreation
        }
        .sorted { $0.createdAt < $1.createdAt }
    }

    // An MCP client reads a task's result at its next poll.
    public func hasUnreadEnded(within grace: Duration) -> Bool {
        let now = SuspendingClock.now
        return entries.values.contains { entry in
            guard let finished = entry.finishedAt, !entry.isRead else { return false }
            return now - finished < grace
        }
    }

    // A restarted osmatesd goes on with the downloads its predecessor left, each as a job.
    public func resumeCreations() async {
        for name in await service.resumableCreations() {
            _ = try? await startJob(.resumeCreation(name), media: nil)
        }
    }

    // A machine that waits in line reports its wait as the progress, and its time to start counts from its launch;
    // a cancel takes it out of the line (ADR-0104, ADR-0164).
    private func start(
        _ name: String, readiness: MachineReadiness, options: StartOptions, progress: @escaping FileTransfers.Progress
    ) async throws -> JobResult {
        await progress(JobProgress(message: "Starting \(host: name)"))
        let earlier = try? await service.events(after: nil, of: name, waiting: .zero).last?.sequence
        var status = try await service.startMachine(named: name, options: options)
        status = try await Self.waitWhileStarting(status, within: startTimeout, in: service) { status in
            await progress(JobProgress(message: status.startWait?.text ?? "Starting \(host: name)"))
        }
        guard status.state == .running else {
            throw ServiceFailure(explanation: Self.notStarted(status))
        }
        guard readiness == .agent else { return .started(status, guest: nil, readiness: nil) }
        let waiting: HostText = "Waiting for the guest agent of \(host: name)"
        await progress(JobProgress(message: waiting))
        let drivers = Task { await Self.followDrivers(of: name, after: earlier, in: service, progress: progress) }
        defer { drivers.cancel() }
        let guest: ReadyGuest
        do {
            guest = try await service.readyGuest(status.id, timeout: startTimeout) { silence in
                await progress(JobProgress(message: silence.map { "\(waiting): \($0)" } ?? waiting))
            }
        } catch let error as ServiceError {
            guard case .guestAgentUnavailable = error else { throw error }
            throw await service.agentWaitEnded(status.id, error)
        }
        return .started(status, guest: guest.info, readiness: guest.readiness)
    }

    // The agent serves once the app's Windows drivers are in, which the start's progress says (ADR-0114).
    private static func followDrivers(
        of name: String, after earlier: UInt64?, in service: VirtualMachineSupervisor,
        progress: @escaping FileTransfers.Progress
    ) async {
        var after = earlier
        while !Task.isCancelled {
            guard let found = try? await service.events(after: after, of: name, waiting: .seconds(30)) else { return }
            for event in found {
                after = event.sequence
                switch event.kind {
                case .windowsDriversInstalling(let set, let snapshot):
                    await progress(
                        JobProgress(
                            message: "Installing Windows drivers \(host: set) after snapshot \"\(host: snapshot)\""))
                case .windowsDriversInstalled, .windowsDriversNotInstalled:
                    await progress(JobProgress(message: event.kind.text))
                    return
                default:
                    break
                }
            }
        }
    }

    // The limit counts on osmatesd's clock from the worker's launch; a start the line puts back waits again without a
    // limit. `lookUp` defaults to the listing.
    static func waitWhileStarting(
        _ started: VirtualMachineStatus, within limit: Duration, in service: VirtualMachineSupervisor,
        lookUp: ((VirtualMachineStatus) async throws -> VirtualMachineStatus)? = nil,
        noting: (VirtualMachineStatus) async -> Void
    ) async throws -> VirtualMachineStatus {
        let lookUp =
            lookUp ?? { status in try await service.virtualMachines().first { $0.id == status.id } ?? status }
        var status = started
        var deadline: SuspendingClock.Instant?
        var shown = status.startWait
        if shown != nil {
            await noting(status)
        }
        do {
            while status.state == .starting {
                if status.startWait != nil {
                    deadline = nil
                } else if deadline == nil, await service.hasLaunched(status.id) {
                    deadline = service.now + limit
                }
                if let deadline, service.now >= deadline { break }
                try await Task.sleep(for: .milliseconds(250))
                status = try await lookUp(status)
                if status.startWait != shown {
                    shown = status.startWait
                    await noting(status)
                }
            }
        } catch is CancellationError {
            await service.cancelStartWait(of: started.id)
            throw CancellationError()
        }
        return status
    }

    // Why a start did not reach running, as osmatesd recorded it.
    static func notStarted(_ status: VirtualMachineStatus) -> Explanation {
        status.failure
            ?? Explanation(
                problem: "\(status.name) is \(status.state.rawValue)" + (status.detail.map { ": \($0)" } ?? ".")
                    + (status.detail?.hasSuffix(".") == false ? "." : ""),
                kind: status.state == .starting ? .temporary : .failed)
    }

    private func running(_ machine: String) async throws -> VirtualMachineStatus {
        let found = MachineReference(machine).resolve(try await service.virtualMachines().filter { !$0.state.isFinal })
        guard let found else { throw ServiceError.noSuchMachine(machine) }
        return found
    }

    // The program starts once the agent answers, a starting machine's included, and is followed through a silent
    // agent; only a cancel kills it (ADR-0071).
    private func execute(
        _ request: GuestProcessRequest, input: Data?, in machine: VirtualMachineStatus, job: JobID,
        output: @escaping DisposableRun.Output
    ) async throws -> GuestProcessState {
        let note = silenceNote(of: job, machine: machine.name)
        try await service.waitForGuest(machine.id, rule: .exec, note: note)
        let channel = try await service.startFollowing(request, in: machine.id, machine: machine.name, note: note)
        let exit = try await channel.killingOnCancel {
            // Nobody can feed a job later, so a program that reads its input gets what there is and its end.
            async let feeding: Void = Self.feed(request.takesInput ? input ?? Data() : nil, to: channel)
            async let errors: Void = channel.receiveOutput(.standardError) { try await output(.standardError, $0) }
            try await channel.receiveOutput(.standardOutput) { try await output(.standardOutput, $0) }
            _ = try await (feeding, errors)
            return try await channel.waitForExit()
        }
        await channel.releaseWhenAnswered()
        return exit
    }

    private static func feed(_ input: Data?, to channel: FollowedProcess) async throws {
        guard let input else { return }
        var pending: Data? = input
        try await channel.sendInput {
            defer { pending = nil }
            return pending
        }
    }
}

extension JobQueue: JobService {
    public func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus {
        try await gate.allowJob()
        // macOS Recovery runs no guest agent (ADR-0237).
        if case .startMachine(let name, .agent, let options) = request, options.inRecovery {
            throw ServiceError.recoveryRefused(machine: name, .waitsForAgent)
        }
        switch request {
        case .createMachine, .resumeCreation: break
        // The file a disk is written into, which the client opened (ADR-0147 point 8).
        case .exportDisk:
            guard media?.file != nil else {
                media?.closeAll()
                throw ServiceError.invalidInput("An export writes into one file the client opened.")
            }
        default:
            guard media == nil else { throw ServiceError.invalidInput("Only a creation takes an installation file.") }
        }
        if let media {
            do {
                _ = try media.checked()
            } catch {
                media.closeAll()
                throw ServiceError.importRefused(error)
            }
        }
        await prune()
        let id = JobID()
        let status = JobStatus(id: id, kind: request.kind, summary: request.summary, machine: request.machine)
        // Kept before the job's task starts, which a fast job can end first.
        entries[id] = Entry(status: status, ticket: AuditContext.ticket)
        entries[id]?.task = Task { await execute(id, request, media: media) }
        return status
    }

    public func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus {
        guard wait >= .zero, wait <= Self.maximumWait else {
            throw ServiceError.invalidInput("A wait for a job lasts at most \(Self.maximumWait).")
        }
        let deadline = ContinuousClock.now + wait
        while true {
            guard let status = entries[id]?.status else { throw ServiceError.noSuchJob(id.description) }
            if status.state.isFinal {
                entries[id]?.isRead = true
                return status
            }
            if ContinuousClock.now >= deadline {
                return status
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    public func jobOutput(
        _ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        guard (1...GuestProcessLimits.maximumChunk).contains(length), wait >= .zero, wait <= Self.maximumWait else {
            throw ServiceError.invalidInput(
                "Read 1 to \(GuestProcessLimits.maximumChunk) bytes, waiting at most \(Self.maximumWait).")
        }
        let deadline = ContinuousClock.now + wait
        while true {
            guard let status = entries[id]?.status else { throw ServiceError.noSuchJob(id.description) }
            let total = status.output[stream] ?? 0
            guard offset <= total else {
                throw ServiceError.invalidInput("The job has written \(total) bytes there, not \(offset).")
            }
            if offset < total || status.state.isFinal || ContinuousClock.now >= deadline {
                let data =
                    offset < total
                    ? try await output.read(
                        stream, of: id, at: offset, length: Int(min(UInt64(length), total - offset)))
                    : Data()
                let isEnd = status.state.isFinal && offset + UInt64(data.count) == total
                if isEnd {
                    entries[id]?.isRead = true
                }
                return GuestOutputChunk(data: data, offset: offset, isEnd: isEnd)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    public func cancelJob(_ id: JobID) async throws {
        guard let entry = entries[id] else { throw ServiceError.noSuchJob(id.description) }
        entry.task?.cancel()
    }

    public func jobs() async throws -> [JobStatus] {
        await prune()
        return entries.values.map(\.status).sorted { $0.createdAt < $1.createdAt }
    }
}
