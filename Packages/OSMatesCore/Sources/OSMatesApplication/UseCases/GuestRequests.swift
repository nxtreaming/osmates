import Foundation
import OSMatesDomain

extension VirtualMachineService {
    // A command is a program the caller starts and follows to its end, then releases once the agent answers
    // (ADR-0071). `machine` names the machine in messages.
    public func run(_ command: GuestCommand, in id: VirtualMachineID, machine: String) async throws
        -> GuestCommandResult
    {
        let followed = try await startFollowing(command.process, in: id, machine: machine)
        let result = try await followed.complete(input: command.standardInput, outputLimit: command.outputLimit)
        await followed.releaseWhenAnswered()
        return result
    }

    // Starts a program under an id the host picks, and sends the start again while the agent does not answer, which
    // never starts it twice; the program is then followed by `rule`. A cancel waits for the start that went out, then
    // kills and releases what it may have started once the agent answers (ADR-0071).
    public func startFollowing(
        _ request: GuestProcessRequest, in id: VirtualMachineID, machine: String, rule: GuestWait = .following,
        note: @escaping FollowedProcess.Note = { _ in }
    ) async throws -> FollowedProcess {
        let process = GuestProcessID.make(machine: id)
        let notes = SilenceNotes(note)
        func followed(pid: UInt32?) -> FollowedProcess {
            FollowedProcess(
                channel: ServiceProcessChannel(service: self, process: process), machine: machine,
                program: request.arguments.first ?? "", pid: pid, rule: rule, notes: notes)
        }
        var again = false
        while true {
            guard !Task.isCancelled else {
                if again { await followed(pid: nil).killWhenAnswered() }
                throw CancellationError()
            }
            let start = GuestRequest.startProcess(request, id: process.process, again: again)
            let attempt = await Task { try await guest(start, in: id) }.result
            do {
                guard case .process(let started) = try attempt.get(), started.process == process.process else {
                    throw unexpected()
                }
                await notes.answered()
                guard !Task.isCancelled else {
                    await followed(pid: started.pid).killWhenAnswered()
                    throw CancellationError()
                }
                return followed(pid: started.pid)
            } catch ServiceError.guestAgentSilent(let silence) {
                let verdict = rule.verdict(silence)
                guard verdict == .wait else {
                    throw ServiceError.guestAgentStalled(
                        machine: machine, program: request.arguments.first ?? "", pid: nil, silence: silence,
                        capped: verdict == .capped)
                }
                await notes.silent(silence)
                again = true
                try? await Task.sleep(for: FollowedProcess.pause)
            }
        }
    }

    // Waits for the guest agent by `rule`, until its bound; `note` hears what the guest does each `noteEvery`, the
    // first after `firstNote`, while the agent does not answer, and nil once it does (ADR-0071).
    @discardableResult
    public func waitForGuest(
        _ id: VirtualMachineID, rule: GuestWait, firstNote: Duration = .seconds(30),
        noteEvery: Duration = .seconds(30), note: @escaping FollowedProcess.Note = { _ in }
    ) async throws -> GuestAgentIdentity {
        var noteAt = ContinuousClock.now + firstNote
        var step = firstNote
        var noted = false
        while true {
            let wait = try await waitForGuestAgent(of: id, upTo: step)
            if let agent = wait.agent {
                if noted { await note(nil) }
                return agent
            }
            guard rule.verdict(wait.silence) == .wait else {
                throw ServiceError.guestAgentUnavailable(Self.nothingAnswered(wait.silence))
            }
            if ContinuousClock.now >= noteAt {
                noted = true
                await note(wait.silence)
                noteAt = ContinuousClock.now + noteEvery
            }
            step = max(.milliseconds(100), min(noteAt - ContinuousClock.now, rule.timeLeft(wait.silence)))
        }
    }

    static func nothingAnswered(_ silence: GuestSilence) -> String {
        let hint = silence.answeredSinceStart ? "" : " \(ServiceError.whereTheAgentComesFrom)"
        return "Nothing answered in the guest. \(silence)\(hint)"
    }

    public func writeInput(
        _ data: Data, at offset: UInt64, closing: Bool, to process: GuestProcessID, waiting wait: Duration
    ) async throws -> UInt64 {
        let request = GuestRequest.writeInput(
            process: process.process, data: data, offset: offset, closing: closing, wait: wait)
        guard case .taken(let taken) = try await guest(request, in: process.machine) else { throw unexpected() }
        return taken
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

    public func clipboardState(in id: VirtualMachineID) async throws -> GuestClipboardState {
        guard case .clipboardState(let state) = try await guest(.clipboardState, in: id) else { throw unexpected() }
        return state
    }

    public func readClipboard(
        _ part: ClipboardPart, sequence: UInt64, offset: UInt64, length: Int, in id: VirtualMachineID
    ) async throws -> ClipboardChunk {
        let request = GuestRequest.readClipboard(part: part, sequence: sequence, offset: offset, length: length)
        guard case .clipboardChunk(let chunk) = try await guest(request, in: id) else { throw unexpected() }
        return chunk
    }

    public func stageClipboard(stage: UInt64, offset: UInt64, total: UInt64, data: Data, in id: VirtualMachineID)
        async throws
    {
        _ = try await guest(.stageClipboard(stage: stage, offset: offset, total: total, data: data), in: id)
    }

    public func setClipboard(_ set: ClipboardSet, in id: VirtualMachineID) async throws -> UInt64 {
        guard case .clipboardSequence(let sequence) = try await guest(.setClipboard(set), in: id) else {
            throw unexpected()
        }
        return sequence
    }

    // A tree in the read's mode, or what changed since an earlier read (ADR-0142).
    public func accessibilityRead(_ request: AccessibilityReadRequest, of id: VirtualMachineID) async throws
        -> AccessibilityRead
    {
        do {
            guard case .accessibilityTree(let read) = try await guest(.accessibilityTree(request), in: id) else {
                throw unexpected()
            }
            let fits: Bool =
                switch request {
                case .tree(_, let mode): read.mode == mode && read.tree != nil
                case .changes: read.changes != nil
                }
            // The worker, not the guest agent, makes the read.
            guard read.isWellFormed, fits else {
                throw ServiceError.controlFailed("The worker sent an element read that does not fit the request.")
            }
            return read
        } catch ServiceError.guestAccessibilityNotAllowed(nil) {
            throw ServiceError.guestAccessibilityNotAllowed(await accessibilityPane(of: id))
        }
    }

    public func act(_ action: ElementAction, in id: VirtualMachineID) async throws -> ElementActionResult {
        do {
            guard case .elementAction(let result) = try await guest(.elementAction(action), in: id) else {
                throw unexpected()
            }
            return result
        } catch ServiceError.guestAccessibilityNotAllowed(nil) {
            throw ServiceError.guestAccessibilityNotAllowed(await accessibilityPane(of: id))
        }
    }

    // The agent's refusal does not say which macOS the guest runs, which names the pane (ADR-0081).
    private func accessibilityPane(of id: VirtualMachineID) async -> MacAccessibilityPane? {
        (try? await guestInfo(of: id)).flatMap(MacAccessibilityPane.init(guest:))
    }

    private func unexpected() -> ServiceError {
        ServiceError.controlFailed("The guest agent sent a reply that does not fit the request.")
    }
}
