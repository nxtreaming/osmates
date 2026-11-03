import Foundation
import OSMatesDomain
import Testing

// Forwards of the Mac's 127.0.0.1 and ::1 to the guest: their text, rules and JSON (ADR-0084).
@Suite struct PortForwardTests {
    @Test(arguments: [
        ("8080", "8080"),
        ("8080:80", "8080:80"),
        ("15353:53/udp", "15353:53/udp"),
        ("9000:[::1]:9000", "9000:[::1]:9000"),
        ("15354:127.0.0.53:53/udp", "15354:127.0.0.53:53/udp"),
        ("8443:192.168.64.5:443", "8443:192.168.64.5:443"),
        ("8443:[fd00::5]:443", "8443:[fd00::5]:443"),
        ("8080:localhost:80/tcp", "8080:80"),
        ("8080:8080", "8080"),
        ("8443:[FD00:0:0::5]:443", "8443:[fd00::5]:443"),
    ])
    func parsesAndPrintsTheShortForm(text: String, short: String) throws {
        let forward = try PortForward(parsing: text)
        #expect(forward.description == short)
        #expect(try PortForward(parsing: short) == forward)
    }

    @Test func parsesEachPart() throws {
        let forward = try PortForward(parsing: "9000:[::1]:9001/udp")
        #expect(forward.transport == .udp && forward.hostPort == 9000 && forward.guestPort == 9001)
        #expect(forward.guest == .address(.ipv6(.loopback)))
        #expect(forward.key == PortForward.Key(transport: .udp, hostPort: 9000))
        #expect(forward.summary == "udp 9000 to [::1]:9001 in the guest")
        #expect(try PortForward(parsing: "8080").guest == .localhost)
    }

    @Test func refusesMacPortsBelow1024() throws {
        #expect(throws: PortForwardError.privilegedPort(80)) { try PortForward(parsing: "80:80") }
        #expect(throws: PortForwardError.privilegedPort(1023)) { try PortForward(parsing: "1023") }
        #expect(try PortForward(parsing: "1024").hostPort == 1024)
        #expect(
            PortForwardError.privilegedPort(80).description
                == "Mac port 80 is below 1024: macOS lets only root bind ports below 1024 to 127.0.0.1 and ::1, and "
                + "OSMates listens on no other address. Use 1024 or above, such as 8080:80.")
    }

    @Test(arguments: [
        ("8080:0.0.0.0:80", "0.0.0.0"), ("8080:[::]:80", "::"), ("8080:224.0.0.1:80", "224.0.0.1"),
        ("8080:255.255.255.255:80", "255.255.255.255"), ("8080:[fe80::1]:80", "fe80::1"),
        ("8080:[ff02::1]:80", "ff02::1"),
    ])
    func refusesAddressesThatAreNoGuests(text: String, address: String) {
        #expect(throws: PortForwardError.notAGuestAddress(address)) { try PortForward(parsing: text) }
    }

    @Test func refusesPortsOutOfRangeAndMalformedText() {
        #expect(throws: PortForwardError.invalidPort("0")) { try PortForward(parsing: "0:80") }
        #expect(throws: PortForwardError.invalidPort("0")) { try PortForward(parsing: "8080:0") }
        #expect(throws: PortForwardError.invalidPort("70000")) { try PortForward(parsing: "70000") }
        for text in [
            "8080:80/sctp", ":80", "8080:[::1:80", "8080:::1:80", "[::1]:80", "8080:[1.2.3.4]:80", "abc",
            "8080:example:80", "", "+8080:80", "8080:-0",
        ] {
            #expect(throws: PortForwardError.malformed(text)) { try PortForward(parsing: text) }
        }
    }

    @Test func refusesDuplicateKeysAndA33rdForward() throws {
        let web = PortForward(hostPort: 8080, guestPort: 80)
        try PortForward.validate([web, PortForward(transport: .udp, hostPort: 8080, guestPort: 80)])
        #expect(throws: PortForwardError.duplicate(web.key)) {
            try PortForward.validate([web, PortForward(hostPort: 8080, guestPort: 81)])
        }
        #expect(PortForwardError.duplicate(web.key).description == "Mac port 8080 (tcp) is forwarded twice.")
        let many = (0..<33).map { PortForward(hostPort: 20_000 + UInt16($0), guestPort: 80) }
        try PortForward.validate(Array(many.prefix(32)))
        #expect(throws: PortForwardError.tooMany) { try PortForward.validate(many) }
    }

    @Test func changesRemoveFirstAndNameEachPortOnce() throws {
        let web = PortForward(hostPort: 8080, guestPort: 80)
        let api = PortForward(hostPort: 8081, guestPort: 81)
        let moved = PortForward(hostPort: 8080, guestPort: 90)
        #expect(try PortForward.changing([web], adding: [moved, api], removing: [web.key], of: "dev") == [moved, api])
        #expect(try PortForward.changing([web], adding: [moved], removing: [], of: "dev") == [moved])
        #expect(throws: PortForwardError.namedTwice(web.key)) {
            try PortForward.changing([], adding: [web, moved], removing: [], of: "dev")
        }
        #expect(throws: PortForwardError.namedTwice(web.key)) {
            try PortForward.changing([web], adding: [], removing: [web.key, web.key], of: "dev")
        }
        #expect(throws: PortForwardError.noSuchForward(api.key, machine: "dev")) {
            try PortForward.changing([web], adding: [], removing: [api.key], of: "dev")
        }
        #expect(PortForwardError.namedTwice(web.key).description == "Mac port 8080 (tcp) is named twice in one change.")
    }

    @Test func parsesKeys() throws {
        #expect(try PortForward.Key(parsing: "8080") == PortForward.Key(hostPort: 8080))
        #expect(try PortForward.Key(parsing: "15353/udp") == PortForward.Key(transport: .udp, hostPort: 15353))
        #expect(try PortForward.Key(parsing: "8080/tcp").description == "8080")
        #expect(throws: PortForwardError.malformedKey("x")) { try PortForward.Key(parsing: "x") }
        #expect(throws: PortForwardError.invalidPort("0")) { try PortForward.Key(parsing: "0") }
        #expect(throws: PortForwardError.invalidPort("70000")) { try PortForward.Key(parsing: "70000") }
        for text in ["+8080", "-0", "+15353/udp", ""] {
            #expect(throws: PortForwardError.malformedKey(text)) { try PortForward.Key(parsing: text) }
        }
    }

    // config.json and spec files carry {transport, hostPort, guest, guestPort}, guest as one string.
    @Test func encodesTheDocumentedJSONShape() throws {
        let forward = try PortForward(parsing: "9000:[::1]:9000/udp")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(forward), as: UTF8.self)
        #expect(json == #"{"guest":"::1","guestPort":9000,"hostPort":9000,"transport":"udp"}"#)
        let local = Data(#"{"transport":"tcp","hostPort":8080,"guest":"localhost","guestPort":80}"#.utf8)
        #expect(try JSONDecoder().decode(PortForward.self, from: local) == PortForward(hostPort: 8080, guestPort: 80))
        let bad = Data(#"{"transport":"tcp","hostPort":8080,"guest":"example.com","guestPort":80}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(PortForward.self, from: bad) }
    }

    @Test func statusesRoundTrip() throws {
        let status = ForwardStatus(
            forward: PortForward(hostPort: 8080, guestPort: 80), state: .unavailable("in use"), connections: 2,
            dropped: 1)
        #expect(try JSONDecoder().decode(ForwardStatus.self, from: JSONEncoder().encode(status)) == status)
    }

    @Test func eventsNameTheKey() {
        #expect(
            VirtualMachineEvent.Kind.forwardUnavailable(forward: "15353/udp", reason: "in use").description
                == "Mac port 15353 (udp) is not forwarded: in use")
        #expect(
            VirtualMachineEvent.Kind.forwardRefused(forward: "8080", reason: "nothing listens").description
                == "a connection to Mac port 8080 (tcp) was refused: nothing listens")
    }
}

@Suite struct IPv6AddressTests {
    @Test func classifies() throws {
        #expect(try #require(IPv6Address("::1")).isLoopback)
        #expect(try #require(IPv6Address("fe80::1")).isLinkLocal)
        #expect(try #require(IPv6Address("febf::1")).isLinkLocal)
        #expect(try !#require(IPv6Address("fec0::1")).isLinkLocal)
        #expect(try #require(IPv6Address("ff02::1")).isMulticast)
        #expect(try #require(IPv6Address("::")).isUnspecified)
        #expect(try !#require(IPv6Address("fd00::5")).isLoopback)
    }

    @Test func writesTheCanonicalForm() throws {
        #expect(try #require(IPv6Address("FD00:0000:0000::0005")).description == "fd00::5")
        #expect(try #require(IPv6Address("0:0:0:0:0:0:0:1")).description == "::1")
        for text in ["", "1.2.3.4", "::1%en0", "[::1]", "fe80::1/64", "12345::", "::1\u{0}osmcanary", " ::1"] {
            #expect(IPv6Address(text) == nil, "\(text)")
        }
    }

    @Test func addressesSayWhatIsLoopback() {
        #expect(IPAddress("127.0.0.53")?.isLoopback == true)
        #expect(IPAddress("::1")?.isLoopback == true)
        #expect(IPAddress("10.0.0.2")?.isLoopback == false)
        #expect(IPAddress("192.168.64.5")?.isForwardable == true)
        #expect(IPAddress("239.1.1.1")?.isForwardable == false)
        #expect(IPAddress("example") == nil)
    }
}

@Suite struct GuestTunnelFramesTests {
    @Test func framesAndSplitsDatagrams() throws {
        let datagrams = [Data("dns".utf8), Data(), Data(count: GuestTunnelFrames.maximumDatagram)]
        let frames = datagrams.map(GuestTunnelFrames.frame).reduce(Data(), +)
        #expect(GuestTunnelFrames.split(frames) == datagrams)
    }

    @Test func refusesAPartialOrOverlongFrame() {
        #expect(GuestTunnelFrames.split(Data([0, 5, 1, 2])) == nil)
        #expect(GuestTunnelFrames.split(Data([0])) == nil)
        #expect(GuestTunnelFrames.split(Data([0xFF, 0xFF]) + Data(count: 0xFFFF)) == nil)
        #expect(GuestTunnelFrames.split(Data()) == [])
    }

    @Test func idsAreSixteenHexDigits() {
        let id = GuestTunnelRequest.newID()
        #expect(GuestTunnelRequest.isID(id))
        #expect(!GuestTunnelRequest.isID("0123456789ABCDEF"))
        #expect(!GuestTunnelRequest.isID("0123"))
        // 16 bytes of UTF-8 with a fullwidth 0.
        #expect(!GuestTunnelRequest.isID(String(repeating: "0", count: 13) + "\u{FF10}"))
    }
}
