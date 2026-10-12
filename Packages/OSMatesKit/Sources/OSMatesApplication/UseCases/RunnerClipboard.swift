import Foundation
import OSMatesDomain

// For osmatesd: the parts of one sequence as they move in chunks, and the stage of a set (ADR-0045).
struct RunnerClipboard {
    var sync: ClipboardSync?
    var sequence: UInt64?
    var parts: [ClipboardPart: Task<StagedPart, any Error>] = [:]
    var stage: ClipboardStage?
}

struct StagedPart: Sendable {
    var data: Data
    var digest: String
}

extension VirtualMachineRunner {
    // MARK: - The machine's window

    public func windowBecameKey() async {
        await clipboardSync()?.windowBecameKey()
    }

    public func windowResignedKey() async {
        await clipboardSync()?.windowResignedKey()
    }

    // Inside the person's paste, which read the pasteboard. Like a paste of the host's tools (ADR-0035), it holds the
    // input turn from its look at the guest's clipboard to the shortcut. A paused guest takes none, as it takes no
    // input; the clipboard's status says why (ADR-0046).
    public func paste(_ pasted: PastedContent) async {
        guard pauseReason == nil, let sync = clipboardSync() else { return }
        await withInputTurn {
            guard pauseReason == nil else { return }
            await sync.paste(pasted)
        }
    }

    public func clipboardUpdates() async -> AsyncStream<ClipboardStatus> {
        guard let sync = clipboardSync() else { return AsyncStream { $0.finish() } }
        return await sync.updates()
    }

    // A choice in the machine's window, which osmatesd applies and records as any other change.
    public func requestClipboardSharing(_ sharing: ClipboardSharing) async throws {
        try await coordinator.requestChange(.clipboard(sharing), for: id)
    }

    func clipboardSync() -> ClipboardSync? {
        if let sync = clipboard.sync { return sync }
        guard let clipboardHost else { return nil }
        let sync = ClipboardSync(
            sharing: assignment?.spec.clipboard ?? .off, host: clipboardHost,
            guest: { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.agentClipboard()
            },
            pressPaste: { [weak self] in try await self?.pressPasteShortcut() },
            shares: { [weak self] agent in await self?.sharePaths(with: agent) })
        clipboard.sync = sync
        return sync
    }

    func startClipboard(_ sharing: ClipboardSharing) async {
        guard let sync = clipboardSync() else { return }
        await sync.start()
        await sync.apply(sharing)
    }

    // Nil while the agent does not answer.
    func noteClipboard(_ session: GuestSessionState?) async {
        let user = session.flatMap { $0.showsLoginScreen ? nil : $0.user }
        await clipboard.sync?.observe(agentIsReady: session != nil, user: user, isLocked: session?.isLocked == true)
    }

    func agentClipboard() async throws -> AgentGuestClipboard {
        let system = assignment?.spec.guestSystem
        return try await withGuestAgent(waiting: timing.pasteWait) { AgentGuestClipboard(agent: $0, system: system) }
    }

    // A paste of the host's tools (ADR-0035), with origin host.
    func pasteText(_ text: String) async throws {
        _ = try await agentClipboard().set(ClipboardContent(text: text), origin: .host, concealed: false)
    }

    // MARK: - Requests through osmatesd

    func serveClipboard(_ request: GuestRequest, with agent: any GuestAgent) async throws -> GuestReply {
        let guestClipboard = AgentGuestClipboard(agent: agent, system: assignment?.spec.guestSystem)
        switch request {
        case .clipboardState:
            let state = try await guestClipboard.state()
            return .clipboardState(state.withholding == nil ? state : state.withheld)
        case .readClipboard(let part, let sequence, let offset, let length):
            return .clipboardChunk(
                try await clipboardChunk(part, of: sequence, at: offset, length: length, from: guestClipboard))
        case .stageClipboard(let stage, let offset, let total, let data):
            do {
                if clipboard.stage?.number != stage || clipboard.stage?.total != total {
                    clipboard.stage = try ClipboardStage(number: stage, total: total)
                }
                try clipboard.stage?.write(data, at: offset)
            } catch let error as ClipboardError {
                throw ServiceError.invalidGuestRequest(error.description)
            }
            return .done
        case .setClipboard(let set):
            return .clipboardSequence(try await setClipboard(set, on: guestClipboard))
        default:
            throw ServiceError.invalidGuestRequest("\(request) is not a clipboard request.")
        }
    }

    // The part is read and converted once for all its chunks.
    private func clipboardChunk(
        _ part: ClipboardPart, of sequence: UInt64, at offset: UInt64, length: Int,
        from guestClipboard: AgentGuestClipboard
    ) async throws -> ClipboardChunk {
        if clipboard.sequence != sequence {
            clipboard.sequence = sequence
            clipboard.parts = [:]
        }
        let reading =
            clipboard.parts[part]
            ?? Task { try await Self.stagedPart(part, of: sequence, from: guestClipboard) }
        clipboard.parts[part] = reading
        let staged: StagedPart
        do {
            staged = try await reading.value
        } catch {
            if clipboard.parts[part] == reading {
                clipboard.parts[part] = nil
            }
            throw error
        }
        guard offset <= UInt64(staged.data.count) else {
            throw ServiceError.invalidGuestRequest("The part has \(staged.data.count) bytes, not \(offset).")
        }
        let end = min(Int(offset) + length, staged.data.count)
        return ClipboardChunk(
            total: UInt64(staged.data.count), digest: staged.digest, data: staged.data.subdata(in: Int(offset)..<end))
    }

    private static func stagedPart(
        _ part: ClipboardPart, of sequence: UInt64, from guestClipboard: AgentGuestClipboard
    ) async throws -> StagedPart {
        let state = try await guestClipboard.state()
        guard state.sequence == sequence else { throw ServiceError.clipboardChanged }
        if let reason = state.withholding { throw ServiceError.clipboardWithheld(reason) }
        let (parts, leftOut) = state.fitting()
        guard parts.contains(part), let digest = state.digest(of: part) else {
            let reason = leftOut.first { $0.part == part }?.reason
            throw ServiceError.clipboardLeftOut(reason ?? "The guest's clipboard holds no \(part.rawValue).")
        }
        let content = try await guestClipboard.read(part, of: state)
        guard let data = ClipboardEncoding.data(of: part, in: content) else {
            throw ServiceError.guestRequestFailed("The guest's clipboard sent no \(part.rawValue).")
        }
        return StagedPart(data: data, digest: digest)
    }

    private func setClipboard(_ set: ClipboardSet, on guestClipboard: AgentGuestClipboard) async throws -> UInt64 {
        var stage: ClipboardStage?
        if let number = set.stage {
            guard let staged = clipboard.stage, staged.number == number, staged.isComplete else {
                throw ServiceError.invalidGuestRequest("Stage \(number) is not complete.")
            }
            stage = staged
        }
        clipboard.stage = nil
        let bytes = { (range: ClipboardRange) throws -> Data in
            guard range.length > 0 else { return Data() }
            guard let stage else { throw ClipboardError.malformed("the set names bytes but no stage") }
            return try stage.bytes(range)
        }
        var content = ClipboardContent(files: set.files)
        do {
            if let range = set.text {
                guard let text = String(data: try bytes(range), encoding: .utf8) else {
                    throw ClipboardError.malformed("the text is not UTF-8")
                }
                content.text = text
            }
            if let range = set.png {
                let image = try ClipboardImage(png: try bytes(range))
                try image.validate()
                content.image = image
            }
        } catch let error as ClipboardError {
            throw ServiceError.invalidGuestRequest(error.description)
        }
        return try await guestClipboard.set(content, origin: set.origin, concealed: set.isConcealed)
    }

    // MARK: - MachineControl

    public func clipboardStatus() async -> ClipboardStatus {
        if let sync = clipboardSync() { return await sync.status }
        let sharing = assignment?.spec.clipboard ?? .off
        return ClipboardStatus(
            sharing: sharing,
            channel: sharing == .off ? .off : .unavailable("The worker has no window to share the clipboard from."))
    }
}
