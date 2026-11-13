import Foundation
import OSMatesApplication
import Synchronization

// The machine's sealed file in memory.
public final class FakeSecurityKeyStorage: SecurityKeyStorage, Sendable {
    private let state: Mutex<(data: Data?, writes: Int)>

    public init(_ data: Data? = nil) {
        state = Mutex((data, 0))
    }

    public var data: Data? { state.withLock { $0.data } }
    public var writes: Int { state.withLock { $0.writes } }

    public func read() throws -> Data? {
        state.withLock { $0.data }
    }

    public func write(_ sealed: Data) throws {
        state.withLock {
            $0.data = sealed
            $0.writes += 1
        }
    }
}
