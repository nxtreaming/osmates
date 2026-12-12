import OSMatesSeamlessWire

// Who opened a launcher (ADR-0249 point 13). The person waits for the app and reads why in an alert when it cannot
// open. osmatesd opens one for windows the guest already shows, which stay in the worker under the machine's Dock tile
// when the launcher cannot host them: nobody waits on it, and an alert would take the activation from the person's app.
public enum LauncherOpening: Equatable, Sendable {
    case byThePerson
    case forShownWindows

    public init(arguments: [String]) {
        self = arguments.contains(WireKeys.shownArgument) ? .forShownWindows : .byThePerson
    }

    public var alertsWhenItCannotOpen: Bool {
        self == .byThePerson
    }
}
