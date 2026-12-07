import OSMatesApplication
import Observation

// The Macs Connect to a Mac... offers, as the local network announces them while the sheet shows (ADR-0151 point 10).
@MainActor
@Observable
public final class NearbyMacsModel {
    public private(set) var names: [String] = []
    // macOS keeps OSMates off the local network, so no Mac is listed until the person allows it.
    public private(set) var isLocalNetworkDenied = false
    @ObservationIgnored private let nearby: any NearbyMacs

    public init(nearby: any NearbyMacs) {
        self.nearby = nearby
    }

    // Until the caller's task ends, which stops the browsing.
    public func follow() async {
        for await update in nearby.browse() {
            switch update {
            case .found(let found):
                names = found
                isLocalNetworkDenied = false
            case .localNetworkDenied:
                names = []
                isLocalNetworkDenied = true
            }
        }
    }
}
