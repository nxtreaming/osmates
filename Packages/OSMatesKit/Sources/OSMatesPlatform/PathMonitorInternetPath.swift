import Dispatch
import Network
import OSMatesApplication
import Synchronization

// The Mac's own path, from Network.framework's path monitor on a queue of its own (ADR-0109). A satisfied path has a
// usable route; it does not say that the internet answers, as behind a captive portal.
public final class PathMonitorInternetPath: HostInternetPath {
    private struct State {
        var isSatisfied = false
        var interfaces: [String] = []
        var changedAt = SuspendingClock.now
    }

    private let monitor = NWPathMonitor()
    private let state = Mutex(State())

    public init() {
        monitor.pathUpdateHandler = { [weak self] path in self?.update(path) }
        monitor.start(queue: DispatchQueue(label: "com.osmates.OSMates.path"))
    }

    deinit {
        monitor.cancel()
    }

    public func steadiness() -> Duration? {
        state.withLock { $0.isSatisfied ? SuspendingClock.now - $0.changedAt : nil }
    }

    private func update(_ path: NWPath) {
        let isSatisfied = path.status == .satisfied
        let interfaces = path.availableInterfaces.map(\.name)
        state.withLock { state in
            if state.isSatisfied != isSatisfied || state.interfaces != interfaces {
                state.changedAt = .now
            }
            state.isSatisfied = isSatisfied
            state.interfaces = interfaces
        }
    }
}
