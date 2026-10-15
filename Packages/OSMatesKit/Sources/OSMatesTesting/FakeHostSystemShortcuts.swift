import OSMatesApplication

// The Mac's system shortcuts, with a trust the test sets and a record of each time they went off and on.
@MainActor
public final class FakeHostSystemShortcuts: HostSystemShortcuts {
    public enum Call: Hashable, Sendable {
        case turnOff
        case turnOn
    }

    public var isTrusted: Bool
    public private(set) var calls: [Call] = []

    public init(isTrusted: Bool = false) {
        self.isTrusted = isTrusted
    }

    // The test answers the system's prompt by setting `isTrusted`.
    public func askForTrust() {}

    public func turnOff() {
        calls.append(.turnOff)
    }

    public func turnOn() {
        calls.append(.turnOn)
    }
}
