import AppIntents
import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// What follows osmatesd for as long as the app runs, with or without a window: the library's and the questions' models,
// the update's checks and its call to finish (ADR-0111).
@MainActor
final class AppLifetime {
    static var current: AppLifetime?

    private let library: LibraryModel
    private let approvals: ApprovalModel
    private let update: UpdateModel
    private let registration: ServiceRegistration
    private let commandLine: CommandLineModel
    private let askToFinishUpdate: @MainActor () -> Void
    private let showWaitingQuestion: @MainActor () -> Void
    private var isStarted = false
    private var activations: (any NSObjectProtocol)?

    init(
        library: LibraryModel, approvals: ApprovalModel, update: UpdateModel, registration: ServiceRegistration,
        commandLine: CommandLineModel, askToFinishUpdate: @escaping @MainActor () -> Void,
        showWaitingQuestion: @escaping @MainActor () -> Void
    ) {
        self.library = library
        self.approvals = approvals
        self.update = update
        self.registration = registration
        self.commandLine = commandLine
        self.askToFinishUpdate = askToFinishUpdate
        self.showWaitingQuestion = showWaitingQuestion
    }

    // The app delegate starts it once a launch with windows finished, so a command's launch follows nothing
    // (ADR-0093 point 16).
    func start() {
        guard !isStarted else { return }
        isStarted = true
        library.follow()
        approvals.follow()
        activations = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameActive() }
        }
        // The launch's check, whichever window opens first: the library or the welcome, which keeps the library hidden
        // (ADR-0236). It finds osmatesd of an earlier build and says which copy runs the service.
        Task { await update.check() }
        Task { await followOtherBuilds() }
        Task { await followTheUpdate() }
        Task { await repairTheCommandLine() }
        Task { await followShortcutNames() }
    }

    // Siri and Spotlight learn the names the App Shortcuts offer, which leave temporary machines out (ADR-0180).
    private func followShortcutNames() async {
        var offered: [VirtualMachineID: String]?
        for await names in Observations({ self.library.isLoaded ? Self.shortcutNames(self.library.items) : nil }) {
            guard let names, names != offered else { continue }
            offered = names
            OSMatesShortcuts.updateAppShortcutParameters()
        }
    }

    private static func shortcutNames(_ items: [LibraryEntry]) -> [VirtualMachineID: String] {
        let machines = items.filter { !$0.isCreation && $0.isInLibrary && !$0.isTemporary && !$0.isTemplate }
        return Dictionary(machines.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    // Coming back from System Settings shows here too. A window the person's click brings forward does not wait for the
    // update's check; a question that waits comes in front of it (ADR-0077 point 7).
    private func becameActive() {
        showWaitingQuestion()
        registration.refresh()
        Task { await library.appBecameActive() }
        Task { await update.check() }
        Task { await commandLine.refresh() }
    }

    // Once, after the launch's first update check says which copy runs the service.
    private func repairTheCommandLine() async {
        for await checked in Observations({ self.update.hasChecked }) where checked {
            await commandLine.repairAtLaunch(after: update.situation)
            return
        }
    }

    // The library met osmatesd of another build, which the update reads (ADR-0093 point 8).
    private func followOtherBuilds() async {
        for await build in Observations({ self.library.otherBuild }) where build != nil {
            await update.check()
            if update.situation.isFinished {
                library.updateFinished()
            }
        }
    }

    // In front, the library shows the update's sheet; otherwise a notification asks to finish it.
    private func followTheUpdate() async {
        for await situation in Observations({ self.update.situation }) {
            if case .pending = situation, !library.isInFront {
                askToFinishUpdate()
            }
            if situation.isFinished {
                library.updateFinished()
            }
            // Which copy runs the service decides whether this one may link the command line (ADR-0127 point 3).
            await commandLine.refresh()
        }
    }
}
