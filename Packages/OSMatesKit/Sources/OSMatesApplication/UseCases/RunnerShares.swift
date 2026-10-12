import Foundation
import OSMatesDomain

// The machine's shares, which the worker opens and the guest sees under its share drive (ADR-0043).
extension VirtualMachineRunner {
    // Before the machine starts. A share whose folder the worker cannot open is left out, and the events say why.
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

    // A share the worker cannot open fails the change, and the guest keeps the shares it had.
    func applyShares(_ change: MachineSettingChange, to current: [SharedFolder], outside protected: [URL])
        async throws
    {
        guard let machine, await machine.isRunning else { throw ServiceError.workerNotReady(id) }
        let statuses: [ShareStatus]
        do {
            statuses = try await machine.setShares(change.applied(to: current), outside: protected)
        } catch {
            throw ServiceError.shareUnavailable(String(describing: error))
        }
        if case .share(let share) = change,
            let problem = statuses.first(where: { $0.share.name == share.name })?.problem
        {
            shareStatuses = (try? await machine.setShares(current, outside: protected)) ?? shareStatuses
            throw ServiceError.shareUnavailable(problem)
        }
        shareStatuses = statuses
    }

    public func shares() async -> [ShareStatus] {
        shareStatuses
    }

    // The shares the guest sees now, by the paths the Mac and the guest give them. Nil while the guest has not
    // mounted them, or the machine has none.
    func sharePaths(with agent: any GuestAgent) async -> SharePaths? {
        let served = shareStatuses.filter { $0.problem == nil }.map(\.share)
        guard !served.isEmpty, let root = try? await agent.info().sharesRoot else { return nil }
        return SharePaths(shares: served, guestRoot: root)
    }
}

// Files the person drops on the machine's window (ADR-0043).
extension VirtualMachineRunner {
    // At a point of the display, in guest pixels: those in a share go as their path on its drive, the others are
    // copied into the guest first, and Windows' own drag and drop gives them to the window at the point. It holds the
    // machine's input turn, as a paste does, while the agent moves the pointer there.
    public func drop(
        _ files: [String], at point: DisplayPoint, progress: @escaping @Sendable (Double?) async -> Void
    ) async throws -> DropEffect {
        guard let host = clipboardHost?.files, assignment?.spec.guestSystem == .windows else {
            throw ServiceError.guestFeatureUnavailable("only a Windows guest takes files dropped on its window")
        }
        guard !files.isEmpty else { throw ServiceError.invalidInput("Nothing was dropped.") }
        return try await withInputTurnWhileRunning {
            let shown = try await withRunningMachine { try await $0.displayState() }
            guard (0..<shown.width).contains(point.x), (0..<shown.height).contains(point.y) else {
                throw ServiceError.invalidInput("\(point) is outside the display, \(shown.width) x \(shown.height).")
            }
            let system = assignment?.spec.guestSystem
            return try await withGuestAgent(waiting: timing.pasteWait) { agent in
                let clipboard = AgentGuestClipboard(agent: agent, system: system)
                let copy = try await ClipboardFiles(clipboard: clipboard, host: host).copyIntoGuest(
                    files, shares: await sharePaths(with: agent), progress: progress)
                let dropped: Result<DropEffect, any Error>
                do {
                    dropped = .success(try await agent.dropFiles(copy.paths, at: point))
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
}

// Files the person drags off the machine's window to the Mac (ADR-0043).
extension VirtualMachineRunner {
    // The files of the person's drag in the guest, which the agent ends at a pixel of the display's edge: those in a
    // share as the Mac's own files, the others to copy once the person drops them, within the clipboard's limits.
    // None when nothing drags files. It holds the machine's input turn while the agent lets the guest's button go.
    // None while the machine is paused either, since its guest takes no input then (ADR-0046).
    public func dragOut(at point: DisplayPoint) async throws -> [DraggedFile] {
        guard let host = clipboardHost?.files, assignment?.spec.guestSystem == .windows else {
            throw ServiceError.guestFeatureUnavailable("only a Windows guest gives files dragged off its window")
        }
        guard pauseReason == nil else { return [] }
        return try await withInputTurn {
            guard pauseReason == nil else { return [] }
            return try await withGuestAgent(waiting: timing.pasteWait) { agent in
                let taken = try await agent.takeDraggedFiles(at: point)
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
        guard let host = clipboardHost?.files, assignment?.spec.guestSystem == .windows else {
            throw ServiceError.guestFeatureUnavailable("only a Windows guest gives files dragged off its window")
        }
        try refuseWhilePaused()
        let folder = URL(filePath: destination).deletingLastPathComponent()
            .appending(path: ".\(ClipboardFiles.folderName()).partial").path
        let system = assignment?.spec.guestSystem
        defer { try? host.remove(folder) }
        let copy = try await withGuestAgent(waiting: timing.pasteWait) { agent in
            try await ClipboardFiles(clipboard: AgentGuestClipboard(agent: agent, system: system), host: host)
                .copyDragged(file, into: folder, progress: progress)
        }
        try host.move(copy, to: destination)
    }
}
