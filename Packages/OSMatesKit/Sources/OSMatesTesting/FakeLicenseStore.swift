import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The app's defaults in memory; `manage` sets a value as an administrator's profile does.
public final class FakeLicenseStore: LicenseStore {
    private struct State {
        var value: String?
        var isManaged = false
    }

    private let state: Mutex<State>

    public init(token: String? = nil) {
        state = Mutex(State(value: token))
    }

    public func token() -> StoredLicense? {
        state.withLock { state in state.value.map { StoredLicense(value: $0, isManaged: state.isManaged) } }
    }

    public func isManaged() -> Bool {
        state.withLock { $0.isManaged }
    }

    public func setToken(_ token: String?) throws(LicenseError) {
        try state.withLock { state throws(LicenseError) in
            guard !state.isManaged else { throw .managed }
            state.value = token
        }
    }

    public func manage(_ token: String?) {
        state.withLock { $0 = State(value: token, isManaged: true) }
    }

    // As the CLI writes the domain while the app runs.
    public func replace(with token: String?) {
        state.withLock { $0.value = token }
    }
}
