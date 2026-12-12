import Foundation
import OSMatesDomain

// The machine's shares, which the worker serves and the guest sees under its share drive or mount point (ADR-0043,
// ADR-0082).
extension VirtualMachineRunner {
    // Before the machine starts, and on Virtualization.framework before a restored machine resumes. A share whose
    // folder the worker cannot open is left out, and the events say why.
    func startShares(_ shares: [SharedFolder], outside protected: [URL], on machine: any RunningMachine) async {
        guard !shares.isEmpty else { return }
        let statuses: [ShareStatus]
        do {
            statuses = try await machine.setShares(shares, outside: protected)
        } catch {
            statuses = shares.map { ShareStatus(share: $0, problem: String(describing: error)) }
        }
        shareStatuses = statuses
        for status in statuses {
            if let problem = status.problem {
                log("The guest does not see share \(status.share.name): \(problem)")
                await record(.shareUnavailable(name: status.share.name, reason: problem))
            }
        }
    }

    // A share the worker cannot open fails the change, and the guest keeps the shares it had. The agent then mounts
    // the new set.
    func applyShares(_ change: MachineSettingChange, to current: [SharedFolder], outside protected: [URL])
        async throws
    {
        guard let machine, await machine.isRunning else { throw ServiceError.workerNotReady(machineName) }
        let statuses: [ShareStatus]
        do {
            statuses = try await machine.setShares(change.applied(to: current), outside: protected)
        } catch {
            throw ServiceError.shareUnavailable(String(describing: error))
        }
        if let name = change.givenShare,
            let problem = statuses.first(where: { $0.share.name.lowercased() == name.lowercased() })?.problem
        {
            shareStatuses = (try? await machine.setShares(current, outside: protected)) ?? shareStatuses
            throw ServiceError.shareUnavailable(problem)
        }
        shareStatuses = statuses
        startShareMount()
    }

    // A share the mount did not have when the agent mounted is not where the guest sees the others.
    public func shares() async -> [ShareStatus] {
        let eventsOff = await shareReplay?.offReason
        return shareStatuses.map { status in
            var status = status
            guard status.problem == nil else { return status }
            let share = status.share
            if let mount = shareMount, mount.shares.contains(where: { $0.isMounted(as: share) }) {
                status.guestPath =
                    SharePaths(shares: [share], guestRoot: mount.root)
                    .guestPath(of: share.folder.path(percentEncoded: false))?.path
            } else {
                status.unmounted = shareMountFailure ?? "the guest's agent has not mounted it yet"
            }
            if share.events, !share.readOnly {
                status.eventsOff = eventsOff
            }
            return status
        }
    }

    var servedShares: [SharedFolder] {
        shareStatuses.filter { $0.problem == nil }.map(\.share)
    }

    // The shares the guest sees now, by the paths the Mac and the guest give them. Nil while the guest has not
    // mounted them, or the machine has none.
    func sharePaths(with agent: any GuestAgent) async -> SharePaths? {
        let served = servedShares
        guard !served.isEmpty else { return nil }
        if let root = shareMount?.root {
            return SharePaths(shares: served, guestRoot: root)
        }
        guard let root = try? await agent.info().sharesRoot else { return nil }
        return SharePaths(shares: served, guestRoot: root)
    }

    // Once the agent answers, after a restore and after a change: the agent mounts the served shares, again when they
    // changed, and the Mac's changes are replayed there. Windows answers with its drive once virtiofs.exe has mounted
    // it, which can take a while after the agent answers. A machine that never had shares mounts nothing.
    func startShareMount() {
        guard !servedShares.isEmpty || shareMount != nil else { return }
        shareMounting?.cancel()
        shareMounting = Task { [weak self] in
            for _ in 0..<Self.shareMountAttempts {
                guard let self, !Task.isCancelled else { return }
                do {
                    if try await self.mountShares(force: false).root != nil { return }
                } catch {
                    await self.noteMountFailure(error)
                }
                try? await self.sleep(for: Self.shareMountRetry)
            }
        }
    }

    static let shareMountAttempts = 24
    static let shareMountRetry = Duration.seconds(5)

    @discardableResult
    func mountShares(force: Bool) async throws -> ShareMount {
        let served = servedShares
        let generation = ShareGeneration.of(served)
        let mount = try await withGuestAgent(waiting: timing.pasteWait) { agent in
            try await agent.mountShares(generation: generation, names: served.map(\.name), force: force)
        }
        guard let root = mount.root, mount.mounted else { return mount }
        let isNew = shareMount?.root != root || shareMount?.generation != generation || mount.remounted
        shareMount = (root, generation, served)
        shareMountFailure = nil
        if isNew {
            log("The guest mounted its shares at \(root)\(mount.remounted ? " again" : "").")
            await record(.sharesMounted(root: root, remounted: mount.remounted))
        }
        await shareEventReplay()?.serve(served, root: root)
        return mount
    }

    public func remountShares() async throws -> ShareMount {
        guard let machine, await machine.isRunning else { throw ServiceError.workerNotReady(machineName) }
        try refuseWhilePaused()
        do {
            return try await mountShares(force: true)
        } catch {
            await noteMountFailure(error)
            throw error
        }
    }

    // Once for each new reason; the events say it, and `vm info` until a mount succeeds.
    private func noteMountFailure(_ error: any Error) async {
        let reason = String(describing: error)
        log("The guest did not mount its shares: \(reason)")
        guard reason != shareMountFailure else { return }
        shareMountFailure = reason
        await record(.sharesNotMounted(reason: reason))
    }

    private func shareEventReplay() -> ShareEventReplay? {
        if let shareReplay { return shareReplay }
        guard let shareEvents, let spec = assignment?.spec, let system = spec.system else { return nil }
        let name = spec.name
        let replay = ShareEventReplay(
            host: shareEvents, engine: spec.boot.engine, system: system,
            send: { [weak self] items in
                guard let self else { throw ServiceError.workerNotReady(name) }
                return try await self.replayShareChanges(items)
            },
            record: { [weak self] event in await self?.record(event) }, log: log)
        shareReplay = replay
        return replay
    }

    // Only while the agent answers: a replay that waits would only come late.
    private func replayShareChanges(_ items: [ShareReplay]) async throws -> ShareReplayResult {
        guard pauseReason == nil else { return ShareReplayResult(replayed: 0, unchanged: items.count) }
        return try await withGuestAgent(waiting: .seconds(1)) { try await $0.replayShareChanges(items) }
    }

    func stopShareEvents() async {
        shareMounting?.cancel()
        shareMounting = nil
        await shareReplay?.stop()
    }
}

// The guests whose own drag and drop takes files across the window (ADR-0043).
extension VirtualMachineRunner {
    private var dragSystem: GuestOperatingSystem? {
        assignment?.spec.system.flatMap { DragAndDrop.takesFiles($0) ? $0 : nil }
    }

    // The organization's policy, then the machine's own switch, which an isolation turns off (ADR-0243).
    private func requireDragAndDrop() async throws {
        try await policy.require(.allowDragAndDrop)
        guard assignment?.spec.dragAndDrop != false else {
            throw ServiceError.invalidInput(DragAndDropError.off(machine: machineName).description)
        }
    }

    // How long each step of the host's input waits for the guest to take the one before.
    static let dragStep = Duration.milliseconds(50)
}

// Files the person drops on the machine's window (ADR-0043).
extension VirtualMachineRunner {
    // At a point of the display, in guest pixels: those in a share go as their path on its drive or mount point, the
    // others are copied into the guest first, and the guest's own drag and drop gives them to the window at the point.
    // It holds the machine's input turn, as a paste does, while the agent's helper or the host moves the pointer there.
    public func drop(
        _ files: [String], at point: DisplayPoint, progress: @escaping @Sendable (Double?) async -> Void
    ) async throws -> DropEffect {
        guard let host = clipboardHost?.files, let system = dragSystem else {
            throw ServiceError.guestFeatureUnavailable("only Windows and macOS guests take files dropped on the window")
        }
        guard !files.isEmpty else { throw ServiceError.invalidInput("Nothing was dropped.") }
        try await requireDragAndDrop()
        return try await withInputTurnWhileRunning {
            let shown = try await withRunningMachine { try await $0.displayState() }
            guard (0..<shown.width).contains(point.x), (0..<shown.height).contains(point.y) else {
                throw ServiceError.invalidInput("\(point) is outside the display, \(shown.width) x \(shown.height).")
            }
            return try await withGuestAgent(waiting: timing.pasteWait) { agent in
                let clipboard = AgentGuestClipboard(agent: agent, system: system)
                let copy = try await ClipboardFiles(clipboard: clipboard, host: host).copyIntoGuest(
                    files, shares: await sharePaths(with: agent), progress: progress)
                let dropped: Result<DropEffect, any Error>
                do {
                    if system == .macOS {
                        dropped = .success(try await dropInMacOS(copy.paths, at: point, agent: agent))
                    } else {
                        dropped = .success(try await agent.dropFiles(copy.paths, at: point))
                    }
                } catch {
                    dropped = .failure(error)
                }
                // The agent puts Windows' pointer at the point, and may have when the drop failed: the tablet goes
                // there too, so that a resize puts the pointer back from where it is (ADR-0044).
                try? await send([.move(to: point)])
                return try dropped.get()
            }
        }
    }

    // macOS begins a drag only at a press: the helper's window under the point holds the files, the host's press there
    // begins their drag, and the release a step's move later drops them on whatever window is under the pointer. The
    // answer comes once that drag ended. A press that went down goes up whatever fails.
    private func dropInMacOS(_ paths: [String], at point: DisplayPoint, agent: any GuestAgent) async throws
        -> DropEffect
    {
        async let effect = agent.dropFiles(paths, at: point)
        do {
            try await agent.dragWindowReady()
        } catch {
            // The drop's own failure says why no window waits, such as a locked screen or a missing file.
            _ = try await effect
            throw error
        }
        var pressed = true
        do {
            try await send([.move(to: point), .buttonDown(.left, at: point)])
            try await Task.sleep(for: Self.dragStep)
            try await send([.move(to: FileDragOut.aside(of: point)), .move(to: point)])
            try await Task.sleep(for: Self.dragStep)
            pressed = false
            try await send([.buttonUp(.left, at: point)])
        } catch {
            if pressed {
                try? await send([.buttonUp(.left, at: point)])
            }
            _ = try? await effect
            throw error
        }
        return try await effect
    }
}

// Files the person drags off the machine's window to the Mac (ADR-0043).
extension VirtualMachineRunner {
    // The files of the person's drag in the guest, which the agent ends at a pixel of the display's edge: those in a
    // share as the Mac's own files, the others to copy once the person drops them, within the clipboard's limits.
    // None when nothing drags files. In Windows it holds the machine's input turn while the agent lets the guest's
    // button go; in macOS the window's view lets it go after the turn ends. A macOS guest's drag finds the helper's
    // window at that edge only as the pointer moves: `nudge` moves it once the window waits there. None while the
    // machine is paused either, since its guest takes no input then (ADR-0046).
    public func dragOut(at point: DisplayPoint, nudge: @escaping FileDragOut.Nudge = {}) async throws
        -> [DraggedFile]
    {
        guard let host = clipboardHost?.files, let system = dragSystem else {
            throw ServiceError.guestFeatureUnavailable("only Windows and macOS guests give files dragged out")
        }
        try await policy.require(.allowDragAndDrop)
        // A drag that leaves the window of a machine with drag and drop off carries nothing, without an alert.
        guard pauseReason == nil, assignment?.spec.dragAndDrop != false else { return [] }
        return try await withInputTurn {
            guard pauseReason == nil else { return [] }
            return try await withGuestAgent(waiting: timing.pasteWait) { agent in
                let taken: [GuestDraggedFile]
                if system == .macOS {
                    async let files = agent.takeDraggedFiles(at: point)
                    do {
                        try await agent.dragWindowReady()
                    } catch {
                        _ = try await files
                        throw error
                    }
                    await nudge()
                    taken = try await files
                } else {
                    taken = try await agent.takeDraggedFiles(at: point)
                }
                guard !taken.isEmpty else { return [] }
                let shares = await sharePaths(with: agent)
                let files = taken.map { file in
                    if let (share, named) = shares?.macPath(of: file.path),
                        let path = host.plainPath(named, inside: share.folder.path(percentEncoded: false))
                    {
                        return DraggedFile(
                            name: URL(filePath: path).lastPathComponent, isFolder: file.isFolder,
                            source: .mac(path: path))
                    }
                    return DraggedFile(
                        name: GuestFile.lastComponent(of: file.path), isFolder: file.isFolder, source: .guest(file))
                }
                let copied = files.compactMap { file -> GuestDraggedFile? in
                    guard case .guest(let guest) = file.source else { return nil }
                    return guest
                }
                let count = copied.reduce(0) { $0 + $1.count }
                let bytes = copied.reduce(UInt64(0)) { $0 &+ $1.bytes }
                guard ClipboardLimits.filesFit(count: count, bytes: bytes) else {
                    throw ServiceError.clipboardLeftOut(
                        ClipboardError.filesTooLarge(count: count, bytes: bytes).description)
                }
                return files
            }
        }
    }

    // A file of the drag that the person dropped on the Mac, copied from the guest to `destination`, where nothing is
    // yet. It unpacks into a hidden folder beside it, which the clipboard's copies never prune, and moves from there.
    public func copyDragged(
        _ file: GuestDraggedFile, to destination: String, progress: @escaping @Sendable (Double?) async -> Void
    ) async throws {
        guard let host = clipboardHost?.files, let system = dragSystem else {
            throw ServiceError.guestFeatureUnavailable("only Windows and macOS guests give files dragged out")
        }
        try await requireDragAndDrop()
        try refuseWhilePaused()
        let folder = URL(filePath: destination).deletingLastPathComponent()
            .appending(path: ".\(ClipboardFiles.folderName()).partial").path
        defer { try? host.remove(folder) }
        let copy = try await withGuestAgent(waiting: timing.pasteWait) { agent in
            try await ClipboardFiles(clipboard: AgentGuestClipboard(agent: agent, system: system), host: host)
                .copyDragged(file, into: folder, progress: progress)
        }
        try host.move(copy, to: destination)
    }
}
