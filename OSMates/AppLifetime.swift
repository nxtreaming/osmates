import AppKit
import OSMatesApplication
import OSMatesPresentation

// What follows osmatesd for as long as the app runs, with or without a window: the library's and the questions' models,
// the license, the update's checks and its call to finish (ADR-0111).
@MainActor
final class AppLifetime {
    static var current: AppLifetime?

    private let library: LibraryModel
    private let approvals: ApprovalModel
    private let update: UpdateModel
    private let license: LicenseModel
    private let registration: ServiceRegistration
    private let commandLine: CommandLineModel
    private let askToFinishUpdate: @MainActor () -> Void
    private var isStarted = false
    private var activations: (any NSObjectProtocol)?

    init(
        library: LibraryModel, approvals: ApprovalModel, update: UpdateModel, license: LicenseModel,
        registration: ServiceRegistration, commandLine: CommandLineModel,
        askToFinishUpdate: @escaping @MainActor () -> Void
    ) {
        self.library = library
        self.approvals = approvals
        self.update = update
        self.license = license
        self.registration = registration
        self.commandLine = commandLine
        self.askToFinishUpdate = askToFinishUpdate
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
        Task { await followOtherBuilds() }
        Task { await followTheUpdate() }
        Task { await repairTheCommandLine() }
    }

    // Coming back from System Settings shows here too. A window the person's click brings forward does not wait for the
    // update's check.
    private func becameActive() {
        registration.refresh()
        license.reload()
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
