import Dispatch
import Network
import OSMatesApplication
import OSMatesDomain

// Needs the person's Local Network permission (TN3179).
public struct BonjourNearbyMacs: NearbyMacs {
    public init() {}

    public func names() -> AsyncStream<[String]> {
        AsyncStream { continuation in
            let browser = NWBrowser(for: .bonjour(type: DeviceProtocol.serviceType, domain: nil), using: .tcp)
            browser.browseResultsChangedHandler = { results, _ in
                continuation.yield(
                    results.compactMap { result in
                        if case .service(let name, _, _, _) = result.endpoint { name } else { nil }
                    }.sorted())
            }
            browser.stateUpdateHandler = { state in
                if case .cancelled = state {
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in browser.cancel() }
            browser.start(queue: DispatchQueue(label: "com.osmates.nearby-macs"))
        }
    }
}
