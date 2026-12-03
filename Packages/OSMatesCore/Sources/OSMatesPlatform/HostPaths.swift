import Dispatch
import Network

// Network.framework's path monitor, which reports a VPN's interface coming and going; each stream has its own.
enum HostPaths {
    static func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in continuation.yield() }
        continuation.onTermination = { _ in monitor.cancel() }
        monitor.start(queue: DispatchQueue(label: "com.osmates.host-paths"))
        return stream
    }
}
