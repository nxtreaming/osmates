import Foundation

// What a welcome page's buttons do; OSMatesInterface words them, so the engine holds no English (ADR-0236).
public enum WelcomeAction: Hashable, Sendable {
    case `continue`
    // Create Machine, or Create Machines for two.
    case createMachines(Int)
    case createLater
    case openLoginItems
    case openDownloadPage
    case reportProblem
    case tryAgain
    // A creation that stopped goes, and page 3 asks again.
    case chooseAnotherSystem
    case signIn
    case signInLater
    case setUpLater
    case done

    // A page's skip, which Escape takes.
    public var isSkip: Bool {
        switch self {
        case .createLater, .signInLater, .setUpLater: true
        default: false
        }
    }
}

public struct WelcomeButton: Hashable, Sendable {
    public var action: WelcomeAction
    public var isEnabled: Bool
    // A spinner in place of its title; the other buttons wait meanwhile.
    public var isBusy: Bool

    public init(_ action: WelcomeAction, isEnabled: Bool = true, isBusy: Bool = false) {
        self.action = action
        self.isEnabled = isEnabled && !isBusy
        self.isBusy = isBusy
    }
}

// Back in the title bar, then at most two in the bar: the page's skip or other action, and its primary.
public struct WelcomeButtons: Hashable, Sendable {
    public var canGoBack: Bool
    public var secondary: WelcomeButton?
    public var primary: WelcomeButton

    public init(canGoBack: Bool, secondary: WelcomeButton? = nil, primary: WelcomeButton) {
        self.canGoBack = canGoBack
        self.secondary = secondary
        self.primary = primary
    }
}

// The pages the app opens for the welcome.
public enum WelcomeLink: Hashable, Sendable {
    case downloadPage
    case reportProblem
}
