import Foundation
import OSMatesApplication
import OSMatesDomain

// The entitlement a test sets, read as osmatesd reads its source at each check; a failure set is thrown instead.
public final class FakeEditionSource: EditionSource {
    private struct State {
        var entitlement: Entitlement
        var failure: (any Error & Sendable)?
        var reads = 0
    }

    private let state: Locked<State>

    public init(_ entitlement: Entitlement = .free(.builtFromSource)) {
        state = Locked(State(entitlement: entitlement))
    }

    public var reads: Int {
        state.value.reads
    }

    public func set(_ entitlement: Entitlement) {
        state.withLock {
            $0.entitlement = entitlement
            $0.failure = nil
        }
    }

    public func fail(with error: any Error & Sendable) {
        state.withLock { $0.failure = error }
    }

    public func entitlement() throws -> Entitlement {
        let (entitlement, failure) = state.withLock { state in
            state.reads += 1
            return (state.entitlement, state.failure)
        }
        if let failure {
            throw failure
        }
        return entitlement
    }
}

extension Editions {
    // osmatesd's decision over a fake source, for a release of 1.0.0 that is no beta and has no release date.
    public static func over(_ source: FakeEditionSource, now: @escaping @Sendable () -> Date = { .now }) -> Editions {
        Editions(source: source, build: EditionBuild(version: "1.0.0", channel: nil, released: nil), now: now)
    }
}

extension Entitlement {
    // Pro as an account gives it, which tests make lapse.
    public static func pro(validThrough: Date? = nil, updatesThrough: Date? = nil) -> Entitlement {
        Entitlement(
            edition: .pro, basis: .account, features: Set(EditionFeature.allCases), updatesThrough: updatesThrough,
            validThrough: validThrough)
    }
}
