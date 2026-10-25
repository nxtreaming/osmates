import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakePermissionStore: PermissionStore {
    private let state = Mutex<(book: PermissionBook?, saves: Int)>((nil, 0))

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

    public func save(_ book: PermissionBook) throws {
        state.withLock { state in
            state.book = book.stored
            state.saves += 1
        }
    }
}
