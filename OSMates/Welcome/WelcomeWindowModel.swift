import AppKit
import OSMatesPresentation
import SwiftUI

// The Welcome window's journey, made for how the window opened: at launch while the welcome isn't finished, from
// Help > Welcome to OSMates, or from the library's Get Started… An open window keeps its journey (ADR-0236).
@MainActor
@Observable
final class WelcomeWindowModel {
    static let windowID = "welcome"
    // Read once: the library stays hidden at launch while the welcome isn't finished, which a profile or
    // `-WelcomeFinished YES` skips.
    static let opensAtLaunch = !WelcomeRecord(suite: nil).isFinished

    private(set) var journey: WelcomeJourney?
    // The New Machine or Collect Diagnostics sheet on the window.
    var sheet: Sheet?
    @ObservationIgnored private var opening = WelcomeJourney.Opening.firstLaunch
    @ObservationIgnored private let make: @MainActor (WelcomeJourney.Opening) -> WelcomeJourney
    // The window's close opens the library before the last-window rule would quit (AppDelegate).
    private(set) static var handsOver = false
    @ObservationIgnored private var isTerminating = false

    enum Sheet: Identifiable {
        case otherSystems(URL?)
        case customize(MachineCreatorModel)
        case diagnostics(DiagnosticsModel)

        var id: String {
            switch self {
            case .otherSystems(let url): "other \(url?.path ?? "")"
            case .customize: "customize"
            case .diagnostics: "diagnostics"
            }
        }
    }

    init(make: @escaping @MainActor (WelcomeJourney.Opening) -> WelcomeJourney) {
        self.make = make
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.isTerminating = true }
        }
    }

    // Help > Welcome to OSMates and Get Started…; an open window comes forward as it is.
    func open(_ opening: WelcomeJourney.Opening, with openWindow: OpenWindowAction) {
        if journey == nil {
            self.opening = opening
        }
        openWindow(id: Self.windowID)
    }

    // The window's content appeared: its journey, new unless the window kept one.
    func journeyForWindow() -> WelcomeJourney {
        if let journey {
            return journey
        }
        let journey = make(opening)
        self.journey = journey
        opening = .help
        return journey
    }

    // Done, or the window's close, which finishes it later; a quit leaves the welcome to the next launch.
    func windowClosed(openLibrary: () -> Void, select: @escaping @MainActor (WelcomeJourney.Exit) -> Void) {
        guard !isTerminating, let journey else { return }
        Self.handsOver = true
        openLibrary()
        self.journey = nil
        sheet = nil
        Task {
            select(await journey.closed())
            Self.handsOver = false
        }
    }
}
