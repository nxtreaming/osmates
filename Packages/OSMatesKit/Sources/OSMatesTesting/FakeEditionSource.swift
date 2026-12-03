import Foundation
import OSMatesApplication
import OSMatesDomain

// The entitlement a test sets, read as osmatesd reads its source at each check; a failure set is thrown instead.
public final class FakeEditionSource: EditionSource {
    private struct State {
        var entitlement: Entitlement
        var failure: (any Error & Sendable)?
        var reads = 0
        // Reads that wait for `release()`, while it holds them.
        var held: [CheckedContinuation<Void, Never>]?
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

    // Reads from now on wait until `release()`, as a source slow to answer.
    public func hold() {
        state.withLock { $0.held = $0.held ?? [] }
    }

    public func release() {
        let held = state.withLock { state in
            defer { state.held = nil }
            return state.held ?? []
        }
        for read in held {
            read.resume()
        }
    }

    public func entitlement() async throws -> Entitlement {
        await withCheckedContinuation { read in
            let waits = state.withLock { state in
                state.held?.append(read)
                return state.held != nil
            }
            if !waits {
                read.resume()
            }
        }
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
    public static func pro(
        validThrough: Date? = nil, updateWindows: [UpdateWindow]? = nil, updatesFrom: String? = nil
    ) -> Entitlement {
        Entitlement(
            edition: .pro, basis: .account, features: Set(EditionFeature.allCases), updateWindows: updateWindows,
            updatesFrom: updatesFrom, validThrough: validThrough)
    }
}
