import Dispatch
import Network
import OSMatesApplication
import OSMatesDomain
import dnssd

// Needs the person's Local Network permission, which the app's entry in System Settings also gives its helper (TN3179).
public struct BonjourNearbyMacs: NearbyMacs {
    public init() {}

    public func browse() -> AsyncStream<NearbyMacsUpdate> {
        AsyncStream { continuation in
            let browser = NWBrowser(for: .bonjour(type: DeviceProtocol.serviceType, domain: nil), using: .tcp)
            // Results that drain once the person turns the permission off don't clear the refusal.
            browser.browseResultsChangedHandler = { results, _ in
                if let update = Self.update(for: browser.state, results: results) {
                    continuation.yield(update)
                }
            }
            browser.stateUpdateHandler = { state in
                if case .cancelled = state {
                    continuation.finish()
                } else if let update = Self.update(for: state, results: browser.browseResults) {
                    continuation.yield(update)
                }
            }
            continuation.onTermination = { _ in browser.cancel() }
            browser.start(queue: DispatchQueue(label: "com.osmates.nearby-macs"))
        }
    }

    // TN3179: without Local Network access a browse waits with kDNSServiceErr_PolicyDenied until the person allows it.
    static func update(for state: NWBrowser.State, results: Set<NWBrowser.Result>) -> NearbyMacsUpdate? {
        switch state {
        case .waiting(.dns(let code)) where Int(code) == kDNSServiceErr_PolicyDenied: .localNetworkDenied
        case .ready: .found(names(results))
        default: nil
        }
    }

    static func names(_ results: Set<NWBrowser.Result>) -> [String] {
        results.compactMap { result in
            if case .service(let name, _, _, _) = result.endpoint { name } else { nil }
        }.sorted()
    }
}
