import AppKit
import OSMatesDomain
import OSMatesPresentation

// What only the app has for the Welcome window: its icon, the site's links, New Machine and Collect Diagnostics on the
// window, Settings > Account, the library and the question window (ADR-0236).
public struct WelcomeHandlers {
    public var appIcon: NSImage
    public var privacyPolicy: URL
    public var termsOfService: URL
    // Builds without Sparkle say they don't update themselves; a beta asks for crash reports.
    public var updatesItself: Bool
    public var isBeta: Bool
    public var opened: @MainActor (URL, [InstallationFileKind]) -> OpenedFile
    // Other Systems…, or a file of another kind dropped on the page, which New Machine opens with.
    public var otherSystems: @MainActor (URL?) -> Void
    // New Machine at the form of the desktop chosen.
    public var customize: @MainActor (MachineCreatorModel) -> Void
    public var collectDiagnostics: @MainActor () -> Void
    public var manageMacs: @MainActor () -> Void
    public var showInLibrary: @MainActor (String) -> Void
    public var answer: @MainActor (WaitingQuestion) -> Void
    // Done: the app closes the window and opens the library on the machine the journey names.
    public var finished: @MainActor (WelcomeJourney.Exit) -> Void

    public init(
        appIcon: NSImage, privacyPolicy: URL, termsOfService: URL, updatesItself: Bool, isBeta: Bool,
        opened: @escaping @MainActor (URL, [InstallationFileKind]) -> OpenedFile,
        otherSystems: @escaping @MainActor (URL?) -> Void = { _ in },
        customize: @escaping @MainActor (MachineCreatorModel) -> Void = { _ in },
        collectDiagnostics: @escaping @MainActor () -> Void = {}, manageMacs: @escaping @MainActor () -> Void = {},
        showInLibrary: @escaping @MainActor (String) -> Void = { _ in },
        answer: @escaping @MainActor (WaitingQuestion) -> Void = { _ in },
        finished: @escaping @MainActor (WelcomeJourney.Exit) -> Void = { _ in }
    ) {
        self.appIcon = appIcon
        self.privacyPolicy = privacyPolicy
        self.termsOfService = termsOfService
        self.updatesItself = updatesItself
        self.isBeta = isBeta
        self.opened = opened
        self.otherSystems = otherSystems
        self.customize = customize
        self.collectDiagnostics = collectDiagnostics
        self.manageMacs = manageMacs
        self.showInLibrary = showInLibrary
        self.answer = answer
        self.finished = finished
    }
}
