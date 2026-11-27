import AppIntents
import AppKit
import OSMatesContracts
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation

// The app's side of an intent: the person's answers through the system's dialogs, and what Shortcuts shows.
nonisolated enum IntentRun {
    // Words already in the person's language, from OSMatesInterface or osmatesd, which the catalog passes through.
    static func words(_ text: String) -> LocalizedStringResource {
        LocalizedStringResource("\(text)", comment: "Words OSMates already wrote")
    }

    static func dialog(_ text: String) -> IntentDialog {
        IntentDialog(words(text))
    }

    static func dialog(_ done: MachineShortcuts.Done) -> IntentDialog {
        dialog(ShortcutWords.outcome(done))
    }

    static func perform(
        _ intent: some AppIntent, _ body: (MachineShortcuts.Asker) async throws -> MachineShortcuts.Done
    ) async throws -> MachineShortcuts.Done {
        do {
            return try await body(asker(for: intent))
        } catch let failure as ShortcutFailure {
            throw IntentFailure(failure)
        }
    }

    // A picker or a run says why instead of listing nothing.
    static func entities(_ body: () async throws -> [LibraryEntry]) async throws -> [MachineEntity] {
        do {
            return try await body().map(MachineEntity.init)
        } catch let failure as ShortcutFailure {
            throw IntentFailure(failure)
        }
    }

    private static func asker(for intent: some AppIntent) -> MachineShortcuts.Asker {
        MachineShortcuts.Asker(
            choose: { explanation, choices in
                let options = choices.map { IntentChoiceOption(title: words($0.title())) }
                let chosen = try await intent.requestChoice(
                    between: options + [.cancel], dialog: dialog(ShortcutWords.text(of: explanation)))
                return zip(options, choices).first { $0.0 == chosen }?.1
            },
            confirmForceStop: { machine, warning in
                try await intent.requestConfirmation(
                    actionName: .turnOff, dialog: dialog(ShortcutWords.forceStopQuestion(machine, warning)))
            },
            openApp: { explanation in
                try await intent.continueInForeground(dialog(ShortcutWords.text(of: explanation)), alwaysConfirm: true)
                await openOSMates()
            },
            open: { action in await open(action) })
    }

    // As Finder opens it, so the library shows its welcome, its Register or the update's sheet.
    @MainActor private static func openOSMates() async {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try? await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
    }

    @MainActor private static func open(_ action: RecoveryAction) async {
        switch action {
        case .openLoginItems: OSMatesApp.launchAgent.openLoginItemsSettings()
        case .openPage(let link): NSWorkspace.shared.open(link.url)
        case .accountSettings: AppLinkOpener.open(AccountLink.settings.url, in: Bundle.main.bundleURL)
        default: break
        }
    }
}

// Shortcuts shows it as the action's error, and Siri reads it.
struct IntentFailure: Error, CustomLocalizedStringResourceConvertible {
    let text: String

    init(_ failure: ShortcutFailure) {
        text = ShortcutWords.failure(failure)
    }

    var localizedStringResource: LocalizedStringResource {
        IntentRun.words(text)
    }
}
