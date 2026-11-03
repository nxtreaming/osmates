import Foundation
import OSMatesDomain
import Testing

@Suite struct IPv4AddressTests {
    @Test(arguments: ["0.0.0.0", "10.0.0.1", "192.168.205.10", "255.255.255.255"])
    func roundTripsDottedQuad(_ text: String) throws {
        let address = try #require(IPv4Address(text))
        #expect(address.description == text)
    }

    @Test(arguments: [
        "", "1.2.3", "1.2.3.4.5", "256.0.0.1", "1..2.3", "01.2.3.4", "a.b.c.d", " 1.2.3.4", "1.2.3.-4", "+1.2.3.4",
        "1.2.3.+4", "-0.2.3.4",
    ])
    func rejectsMalformedText(_ text: String) {
        #expect(IPv4Address(text) == nil)
    }

    @Test func buildsMasks() {
        #expect(IPv4Address.mask(prefixLength: 24).description == "255.255.255.0")
        #expect(IPv4Address.mask(prefixLength: 0).description == "0.0.0.0")
        #expect(IPv4Address.mask(prefixLength: 32).description == "255.255.255.255")
    }

    @Test func encodesAsString() throws {
        let data = try JSONEncoder().encode([IPv4Address("10.1.2.3")])
        #expect(data == Data(#"["10.1.2.3"]"#.utf8))
        #expect(try JSONDecoder().decode([IPv4Address].self, from: data) == [IPv4Address("10.1.2.3")])
    }
}

@Suite struct MACAddressTests {
    @Test func roundTripsText() throws {
        let address = try #require(MACAddress("52:54:00:AB:cd:0f"))
        #expect(address.description == "52:54:00:ab:cd:0f")
    }

    @Test(arguments: [
        "", "52:54:00:ab:cd", "52:54:00:ab:cd:0f:11", "5:54:00:ab:cd:0f", "zz:54:00:ab:cd:0f", "52-54-00-ab-cd-0f",
        "+f:54:00:ab:cd:0f", "52:54:00:ab:cd:-0",
    ])
    func rejectsMalformedText(_ text: String) {
        #expect(MACAddress(text) == nil)
    }

    @Test func randomAddressesAreLocallyAdministeredUnicast() {
        for _ in 0..<100 {
            let address = MACAddress.randomLocallyAdministered()
            #expect(address.isLocallyAdministered)
            #expect(!address.isMulticast)
        }
    }
}
