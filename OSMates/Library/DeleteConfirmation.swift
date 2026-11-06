import AppKit
import OSMatesDomain
import OSMatesPresentation

// An alert that asks before something is lost for good, or takes long. A destructive button is not the default, so
// Return does nothing; Cancel answers Esc and Command-Period (HIG Alerts, HIG Buttons).
enum Confirmation {
    enum Style {
        case destructive
        // The default button: Return takes it.
        case ordinary
        // What the person chose loses work, so Return does not take it by habit, without a destructive style either.
        case withoutDefault
    }

    // On `window`, else the library window: a machine's Snapshots and Settings windows ask on themselves.
    static func ask(
        _ message: String, detail: String, action: String, style: Style = .destructive, on window: NSWindow? = nil
    ) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = style == .destructive ? .warning : .informational
        alert.messageText = message
        alert.informativeText = detail
        let button = alert.addButton(withTitle: action)
        switch style {
        case .destructive:
            button.hasDestructiveAction = true
            button.keyEquivalent = ""
        case .withoutDefault:
            button.keyEquivalent = ""
        case .ordinary:
            break
        }
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        cancel.keyEquivalent = "\u{1b}"
        // The library window is neither key nor main while another app is active. SwiftUI names the window after its
        // scene.
        let library = NSApp.windows.first { $0.identifier?.rawValue == OSMatesApp.libraryWindow }
        guard let window = window ?? library ?? NSApp.keyWindow else {
            return alert.runModal() == .alertFirstButtonReturn
        }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
        }
    }

    // A start from the disk discards the saved memory, with what was open in the guest (ADR-0104).
    static func startFromDisk(_ name: String, in model: LibraryModel) async {
        guard
            await ask(
                String(localized: "Start “\(name)” from its disk?"),
                detail: String(
                    localized: "Its saved memory is discarded, with what was open in it. You can’t undo this."),
                action: String(localized: "Start From Disk"))
        else { return }
        _ = await model.perform(.startFromDisk(machine: name))
    }

    // A deleted machine takes its disk, snapshots and saved password; a deleted creation what it made so far.
    static func delete(_ item: LibraryEntry, in model: LibraryModel) async {
        let detail: String
        if item.isCreation {
            detail = String(localized: "What it made so far is deleted. You can’t undo this.")
        } else {
            let snapshots = await model.info(of: item)?.snapshots.count ?? 0
            let password = item.system != .linux
            detail =
                switch (snapshots, password) {
                case (0, false): String(localized: "Its disk is deleted. You can’t undo this.")
                case (0, true): String(localized: "Its disk and its saved password are deleted. You can’t undo this.")
                case (1, false): String(localized: "Its disk and its snapshot are deleted. You can’t undo this.")
                case (1, true):
                    String(localized: "Its disk, its snapshot and its saved password are deleted. You can’t undo this.")
                case (_, false):
                    String(localized: "Its disk and its \(snapshots) snapshots are deleted. You can’t undo this.")
                case (_, true):
                    String(
                        localized:
                            "Its disk, its \(snapshots) snapshots and its saved password are deleted. You can’t undo this."
                    )
                }
        }
        guard
            await ask(
                String(localized: "Delete “\(item.name)”?"), detail: detail, action: String(localized: "Delete"))
        else { return }
        await model.delete(item)
    }

    // Nothing is lost, but it takes minutes and room for the disk's data (ADR-0053).
    static func compact(_ item: LibraryEntry, in model: LibraryModel) async {
        let plan = await model.compactionPlan(for: item)
        var detail = String(
            localized:
                "OSMates rewrites the disk image in larger pieces, so snapshots and clones pause it for less time.")
        if let needed = plan?.neededSpace {
            detail +=
                " "
                + String(
                    localized: "It needs \(CreationText.bytes(needed)) free while it works and takes several minutes.")
        } else {
            detail += " " + String(localized: "It takes several minutes.")
        }
        if let left = plan?.littleRoomLeft {
            detail +=
                " "
                + String(
                    localized:
                        "Only \(CreationText.bytes(left)) would stay free after the copy. How few pieces the disk ends in depends on the free space, so it may stay fragmented."
                )
        }
        if let kept = plan?.keptByCopies {
            detail +=
                " "
                + String(
                    localized:
                        "Its snapshots and clones keep the old blocks, so the Mac may use up to \(CreationText.bytes(kept)) more until they are deleted."
                )
        }
        guard
            await ask(
                String(localized: "Compact the disk of “\(item.name)”?"), detail: detail,
                action: String(localized: "Compact"), style: .ordinary)
        else { return }
        await model.compact(item)
    }

    // A machine that shuts down is turned off at once; while Windows works on its shutdown that can leave it unable to
    // start (ADR-0060).
    static func forceStop(_ item: LibraryEntry, in model: LibraryModel) async {
        let detail =
            switch StopPolicy.forceStopWarning(item.shutdownWait) {
            case .powerCut:
                String(
                    localized:
                        "The machine stops at once, as a computer that loses power does. Unsaved work in it is lost.")
            case .shutdown:
                String(
                    localized:
                        "Windows has not finished shutting down. If the machine stops now, Windows may not start normally, and unsaved work in it is lost."
                )
            case .updates:
                String(
                    localized:
                        "Windows is installing updates. If the machine stops now, Windows may not start again. Force Stop only if Windows has stopped making progress."
                )
            }
        guard
            await ask(
                String(localized: "Force \(item.name) to stop?"), detail: detail,
                action: String(localized: "Force Stop"))
        else { return }
        await model.forceStop(item)
    }

    // The machine's disks go back to the session's snapshot, the person's changes since then too (ADR-0077 point 10),
    // after the machine is saved as its policy says (ADR-0079).
    static func undoAgentSession(
        _ item: LibraryEntry, to snapshot: SnapshotRecord, info: MachineInfo?, in model: LibraryModel
    ) async {
        await model.undoAgentSession(of: item, to: snapshot, info: info) { snapshot, info in
            let agent = snapshot.session?.clientName ?? String(localized: "the agent")
            let time = snapshot.createdAt.formatted(date: .omitted, time: .shortened)
            let saved = info.flatMap(SnapshotsModel.savedFirst(by:)).map { " " + SnapshotText.savedFirst($0) } ?? ""
            return await ask(
                String(localized: "Undo \(agent)’s session on \(item.name)?"),
                detail: String(
                    localized:
                        "\(item.name)’s disks return to \(time). Changes since then are lost, yours included. If it’s running, it’s turned off without shutting down, and writes to shared folders it hadn’t finished are lost too. Copies on this Mac stay as they are."
                ) + saved,
                action: String(localized: "Undo Session"), style: .withoutDefault)
        }
    }

    // Stopping a download loses nothing kept; stopping an installation loses the machine.
    static func cancel(_ item: LibraryEntry, in model: LibraryModel) async {
        if item.cancellingLosesAnInstallation {
            let message =
                item.system == .windows
                ? String(localized: "Stop installing Windows?") : String(localized: "Stop installing macOS?")
            guard
                await ask(
                    message, detail: String(localized: "The machine is deleted."),
                    action: String(localized: "Stop Installing"))
            else { return }
        }
        await model.cancel(item)
    }
}
