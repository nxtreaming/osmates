import Network
import OSMatesApplication
import Testing
import dnssd

@testable import OSMatesPlatform

// TN3179: a browse without Local Network access waits with kDNSServiceErr_PolicyDenied, which is the one reason Connect
// to a Mac and the helper name; every other wait or failure says nothing.
@Suite struct BonjourNearbyMacsTests {
    static func waiting(_ code: Int) -> NWBrowser.State {
        .waiting(.dns(DNSServiceErrorType(code)))
    }

    @Test func aBrowseMacOSRefusesIsTheLocalNetworkDenied() {
        #expect(
            BonjourNearbyMacs.update(for: Self.waiting(kDNSServiceErr_PolicyDenied), results: []) == .localNetworkDenied
        )
    }

    @Test func readyAgainListsWhatItFound() {
        #expect(BonjourNearbyMacs.update(for: .ready, results: []) == .found([]))
    }

    @Test func otherStatesSayNothing() {
        for state: NWBrowser.State in [
            .setup, .cancelled, Self.waiting(kDNSServiceErr_NoSuchRecord), Self.waiting(kDNSServiceErr_Timeout),
            .waiting(.posix(.ENETDOWN)), .failed(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))),
        ] {
            #expect(BonjourNearbyMacs.update(for: state, results: []) == nil, "\(state)")
        }
    }
}
