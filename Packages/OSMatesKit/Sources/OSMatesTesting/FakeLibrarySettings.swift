import OSMatesApplication
import Synchronization

// osmatesd's library settings in memory, with every change a test made.
public final class FakeLibrarySettings: LibrarySettings {
    private let state: Mutex<(backsUp: Bool, changes: [Bool])>

    public init(backsUpMachines: Bool = false) {
        state = Mutex((backsUpMachines, []))
    }

    public var backsUpMachines: Bool {
        state.withLock { $0.backsUp }
    }

    public var changes: [Bool] {
        state.withLock { $0.changes }
    }

    public func setBacksUpMachines(_ on: Bool) {
        state.withLock { state in
            state.backsUp = on
            state.changes.append(on)
        }
    }
}
