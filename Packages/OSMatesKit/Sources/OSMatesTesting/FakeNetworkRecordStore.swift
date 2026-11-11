import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The records of the library's networks in memory, as an earlier osmatesd left them.
public final class FakeNetworkRecordStore: NetworkRecordStore, Sendable {
    public struct Refusal: Error, Hashable, Sendable {}

    private let state: Mutex<(records: NetworkRecords, failsSaves: Bool)>

    public init(_ records: NetworkRecords = NetworkRecords()) {
        state = Mutex((records, false))
    }

    public var records: NetworkRecords {
        state.withLock { $0.records }
    }

    public func failSaves(_ fails: Bool = true) {
        state.withLock { $0.failsSaves = fails }
    }

    public func load() throws -> NetworkRecords {
        state.withLock { $0.records }
    }

    public func save(_ records: NetworkRecords) throws {
        try state.withLock { state in
            guard !state.failsSaves else { throw Refusal() }
            state.records = records
        }
    }
}
