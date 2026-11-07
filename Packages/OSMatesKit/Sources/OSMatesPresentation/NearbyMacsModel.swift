import OSMatesApplication
import Observation

// The Macs Connect to a Mac... offers, as the local network announces them while the sheet shows (ADR-0151 point 10).
@MainActor
@Observable
public final class NearbyMacsModel {
    public private(set) var names: [String] = []
    @ObservationIgnored private let nearby: any NearbyMacs

    public init(nearby: any NearbyMacs) {
        self.nearby = nearby
    }

    // Until the caller's task ends, which stops the browsing.
    public func follow() async {
        for await found in nearby.names() {
            names = found
        }
    }
}
