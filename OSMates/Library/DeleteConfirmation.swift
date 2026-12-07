import AppKit
import OSMatesDomain
import OSMatesInterface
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

    static func ask(_ words: ConfirmationWords, style: Style = .destructive, on window: NSWindow? = nil) async -> Bool {
        await ask(words.title, detail: words.message, action: words.action, style: style, on: window)
    }

    static func startFromDisk(_ name: String, inRecovery: Bool = false, in model: LibraryModel) async {
        guard await ask(.startFromDisk(machine: name, inRecovery: inRecovery)) else { return }
        _ = await model.perform(.startFromDisk(machine: name, inRecovery: inRecovery))
    }

    // osmatesd's count of its snapshots, or none when it does not answer: the alert then names them without one.
    static func delete(_ item: LibraryEntry, in model: LibraryModel) async {
        var snapshots: Int? = 0
        if !item.isCreation {
            snapshots = await model.info(of: item)?.snapshots.count
        }
        let words = ConfirmationWords.delete(
            machine: item.name, isCreation: item.isCreation, snapshots: snapshots, savesPassword: item.system != .linux)
        guard await ask(words) else { return }
        await model.delete(item)
    }

    static func isolate(_ item: LibraryEntry, in model: LibraryModel) {
        let library = NSApp.windows.first { $0.identifier?.rawValue == OSMatesApp.libraryWindow }
        let mode = item.configuration?.egress?.mode ?? .open
        IsolateQuestion.ask(machine: item.name, mode: mode, on: library ?? NSApp.keyWindow) { network in
            guard let network else { return }
            Task { _ = await model.isolate(item, network: network) }
        }
    }

    static func compact(_ item: LibraryEntry, in model: LibraryModel) async {
        let plan = await model.compactionPlan(for: item)
        guard await ask(.compact(machine: item.name, plan: plan), style: .ordinary) else { return }
        await model.compact(item)
    }

    static func forceStop(_ item: LibraryEntry, in model: LibraryModel) async {
        let words = ConfirmationWords.forceStop(
            machine: item.name, warning: StopPolicy.forceStopWarning(item.shutdownWait))
        guard await ask(words) else { return }
        await model.forceStop(item)
    }

    // Undo Session is not the default button: what the person chose loses work (ADR-0077 point 10).
    static func undoAgentSession(
        _ item: LibraryEntry, to snapshot: SnapshotRecord, info: MachineInfo?, in model: LibraryModel
    ) async {
        await model.undoAgentSession(of: item, to: snapshot, info: info) { snapshot, info in
            await ask(.undoAgentSession(of: item.name, to: snapshot, info: info), style: .withoutDefault)
        }
    }

    static func cancel(_ item: LibraryEntry, in model: LibraryModel) async {
        if let words = ConfirmationWords.stopCreating(item) {
            guard await ask(words) else { return }
        }
        await model.cancel(item)
    }
}
