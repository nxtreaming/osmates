import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The suspension folders a worker writes, in memory.
public final class FakeSuspensionStore: SuspensionStore {
    private struct State {
        var suspensions: [URL: Suspension] = [:]
        // Places whose record cannot be read, and why.
        var unreadable: [URL: String] = [:]
        var staged: Set<URL> = []
        var discards: [URL] = []
        var commitFailure: (any Error)?
        var discardFailure: (any Error)?
    }

    private let state = Mutex(State())

    public init() {}

    public var suspensions: [URL: Suspension] {
        state.withLock { $0.suspensions }
    }

    public var staged: Set<URL> {
        state.withLock { $0.staged }
    }

    public var discards: [URL] {
        state.withLock { $0.discards }
    }

    public func place(_ place: SuspensionFiles, holds suspension: Suspension?) {
        state.withLock { $0.suspensions[place.url] = suspension }
    }

    // As a record a later build no longer decodes.
    public func place(_ place: SuspensionFiles, holdsUnreadable reason: String) {
        state.withLock { $0.unreadable[place.url] = reason }
    }

    public var commitFailure: (any Error)? {
        get { state.withLock { $0.commitFailure } }
        set { state.withLock { $0.commitFailure = newValue } }
    }

    public var discardFailure: (any Error)? {
        get { state.withLock { $0.discardFailure } }
        set { state.withLock { $0.discardFailure = newValue } }
    }

    public func suspension(at place: SuspensionFiles) throws -> Suspension? {
        try state.withLock { state in
            if let reason = state.unreadable[place.url] { throw ServiceError.storageFailed(reason) }
            return state.suspensions[place.url]
        }
    }

    public func stage(_ place: SuspensionFiles) throws {
        _ = state.withLock { $0.staged.insert(place.url) }
    }

    public func commit(_ suspension: Suspension, to place: SuspensionFiles) throws {
        try state.withLock { state in
            if let failure = state.commitFailure { throw failure }
            guard state.staged.remove(place.url) != nil, state.suspensions[place.url] == nil else {
                throw ServiceError.storageFailed("nothing staged for \(place.url.path)")
            }
            state.suspensions[place.url] = suspension
        }
    }

    public func discardStaged(_ place: SuspensionFiles) {
        _ = state.withLock { $0.staged.remove(place.url) }
    }

    public func discard(_ place: SuspensionFiles) throws {
        try state.withLock { state in
            if let failure = state.discardFailure { throw failure }
            state.suspensions[place.url] = nil
            state.unreadable[place.url] = nil
            state.discards.append(place.url)
        }
    }
}
