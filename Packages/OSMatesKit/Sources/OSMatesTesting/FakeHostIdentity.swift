import OSMatesApplication
import Synchronization

public final class FakeHostIdentity: HostIdentity {
    // What SystemHostIdentity gives a Mac whose hardware UUID is 00112233-4455-6677-8899-AABBCCDDEEFF.
    public static let sampleID = "6dd629f38e8b45fdec1b354eb6576b227261c33b7e8f38c62cabbdd59a3f87d6"

    private struct State {
        var machineID: String
        var computerName: String?
        var failure: (any Error & Sendable)?
    }

    private let state: Mutex<State>

    public init(machineID: String = FakeHostIdentity.sampleID, computerName: String? = "Build Mac") {
        state = Mutex(State(machineID: machineID, computerName: computerName))
    }

    public func rename(to name: String?) {
        state.withLock { $0.computerName = name }
    }

    // Reads of the ID throw `error` from now on, or answer again with nil.
    public func fail(with error: (any Error & Sendable)?) {
        state.withLock { $0.failure = error }
    }

    public var machineID: String {
        get throws {
            let (machineID, failure) = state.withLock { ($0.machineID, $0.failure) }
            if let failure {
                throw failure
            }
            return machineID
        }
    }

    public var computerName: String? {
        state.withLock { $0.computerName }
    }
}
