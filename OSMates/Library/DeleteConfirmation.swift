import AppKit
import OSMatesPresentation

// An alert that asks before something is lost for good. The destructive button is not the default, so Return does
// nothing; Cancel answers Esc and Command-Period (HIG Alerts, HIG Buttons).
enum Confirmation {
    static func ask(_ message: String, detail: String, action: String) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        let destructive = alert.addButton(withTitle: action)
        destructive.hasDestructiveAction = true
        destructive.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        cancel.keyEquivalent = "\u{1b}"
        // Every confirmation comes from the library window, which is neither key nor main while another app is
        // active. SwiftUI names the window after its scene.
        let library = NSApp.windows.first { $0.identifier?.rawValue == OSMatesApp.libraryWindow }
        guard let window = library ?? NSApp.keyWindow else {
            return alert.runModal() == .alertFirstButtonReturn
        }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
        }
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
