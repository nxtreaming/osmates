import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakePermissionStore: PermissionStore {
    private let state = Mutex<(book: PermissionBook?, saves: Int, failure: String?)>((nil, 0, nil))

    public init(_ book: PermissionBook? = nil) {
        state.withLock { $0.book = book }
    }

    public var book: PermissionBook? {
        state.withLock { $0.book }
    }

    public var saves: Int {
        state.withLock { $0.saves }
    }

    public func load() throws -> PermissionBook {
        state.withLock { $0.book } ?? PermissionBook()
    }

    // Every save fails with this reason, as on a full volume; nil saves again.
    public func fail(_ reason: String?) {
        state.withLock { $0.failure = reason }
    }

    public func save(_ book: PermissionBook) throws {
        try state.withLock { state in
            if let failure = state.failure { throw CocoaError(.fileWriteOutOfSpace, userInfo: ["reason": failure]) }
            state.book = book.stored
            state.saves += 1
        }
    }
}
