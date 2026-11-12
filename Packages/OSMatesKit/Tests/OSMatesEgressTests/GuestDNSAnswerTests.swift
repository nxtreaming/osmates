import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesEgress

// A query a program in the guest sent its agent, answered by the filter as DNS over TCP is: the policy's verdict,
// the Mac's resolver for what it allows, the names bound to their addresses for the flows that follow, and the size
// its transport takes (ADR-0015, amended).
@Suite(.timeLimit(.minutes(1))) struct GuestDNSAnswerTests {
    static let split = "intranet.corp.example"

    static func rig(_ mode: EgressMode, _ rules: String...) -> FilterRig {
        let rig = FilterRig(policy: EgressPolicy(mode: mode, rules: rules.map { try! EgressRule($0) }))
        rig.lease()
        return rig
    }

    static func names(_ rig: FilterRig, at address: String) -> [String] {
        rig.filter.state.withLock { $0.names.names(for: TestFrames.address(address), at: rig.clock.now) }.map(\.text)
    }

    // A name only the Mac's VPN knows resolves, and its address counts for the name's rule afterwards.
    @Test func anAllowedNameResolvesThroughTheMacAndBindsItsAddress() async throws {
        let rig = Self.rig(.allowlist, Self.split, "10.0.0.0/8")
        rig.resolver.set(
            Self.split, .records([ResolvedRecord(name: Self.split, type: 1, ttl: 600, data: [10, 1, 2, 3])]))
        let bytes = await rig.filter.answerGuestDNS(TestFrames.query(Self.split, edns: 1232), overTCP: false)
        let answer = try DNSMessage.parse(bytes)
        #expect(answer.id == 0x1234 && answer.isResponse && answer.responseCode == 0)
        #expect(answer.questions == [DNSMessage.Question(name: Self.split, type: 1, recordClass: 1)])
        #expect(answer.answers.map(\.data) == [[10, 1, 2, 3]])
        #expect(answer.answers.first?.ttl == 300)
        #expect(rig.resolver.queries == ["\(Self.split) 1"])
        #expect(Self.names(rig, at: "10.1.2.3") == [Self.split])
    }

    // Without a range for it, the allowlist strips a private address, as from the network's proxy.
    @Test func anAllowlistStripsWhatItWouldFromTheProxy() async throws {
        let rig = Self.rig(.allowlist, Self.split)
        rig.resolver.set(
            Self.split, .records([ResolvedRecord(name: Self.split, type: 1, ttl: 600, data: [10, 1, 2, 3])]))
        let answer = try DNSMessage.parse(await rig.filter.answerGuestDNS(TestFrames.query(Self.split), overTCP: true))
        #expect(answer.responseCode == 0 && answer.answers.isEmpty)
        #expect(Self.names(rig, at: "10.1.2.3").isEmpty)
    }

    @Test(arguments: [EgressMode.allowlist, .blocked])
    func aNameThePolicyRefusesIsNXDOMAINWithoutAskingTheMac(_ mode: EgressMode) async throws {
        let rig = mode == .allowlist ? Self.rig(.allowlist, "example.com") : Self.rig(.blocked)
        let answer = try DNSMessage.parse(
            await rig.filter.answerGuestDNS(TestFrames.query(Self.split, edns: 1232), overTCP: false))
        #expect(answer.responseCode == DNSMessage.ResponseCode.nameError)
        #expect(answer.edns?.extendedErrors == [DNSMessage.ExtendedError.blocked])
        #expect(rig.resolver.queries.isEmpty)
        let refused = rig.filter.state.withLock { $0.pending }.filter { $0.type == .dns && $0.decision == .refused }
        #expect(refused.count == 1)
    }

    // Over UDP within 512 bytes without EDNS, cut with TC as the guest's resolver then asks again over TCP.
    @Test func anAnswerFitsItsTransport() async throws {
        let rig = Self.rig(.open)
        let records = (1...60).map {
            ResolvedRecord(name: "big.example", type: 1, ttl: 60, data: [93, 184, 0, UInt8($0)])
        }
        rig.resolver.set("big.example", .records(records))
        let overUDP = await rig.filter.answerGuestDNS(TestFrames.query("big.example"), overTCP: false)
        let cut = try DNSMessage.parse(overUDP)
        #expect(overUDP.count <= 512 && cut.isTruncated)
        let offered = await rig.filter.answerGuestDNS(TestFrames.query("big.example", edns: 4096), overTCP: false)
        let whole = try DNSMessage.parse(offered)
        #expect(offered.count <= 1232 && !whole.isTruncated)
        let overTCP = try DNSMessage.parse(
            await rig.filter.answerGuestDNS(TestFrames.query("big.example"), overTCP: true))
        #expect(!overTCP.isTruncated && overTCP.answers.count == 60)
    }

    // A direct run's filter has no port; its open policy still answers through the Mac's resolver.
    @Test func aDirectRunResolvesThroughTheMac() async throws {
        let resolver = FakeResolver()
        resolver.set(Self.split, .records([ResolvedRecord(name: Self.split, type: 1, ttl: 60, data: [10, 1, 2, 3])]))
        let filter = EgressFilter(
            machine: VirtualMachineID(), resolver: resolver, routeMTU: FakeHostRouteMTU(), listens: false)
        filter.apply(EgressPolicy(mode: .open))
        let answer = try DNSMessage.parse(await filter.answerGuestDNS(TestFrames.query(Self.split), overTCP: false))
        #expect(answer.answers.map(\.data) == [[10, 1, 2, 3]])
        filter.stop()
    }

    @Test func aStoppedFilterAnswersServerFailureWithTheQuestion() async throws {
        let rig = Self.rig(.open)
        rig.filter.stop()
        let answer = try DNSMessage.parse(await rig.filter.answerGuestDNS(TestFrames.query(Self.split), overTCP: false))
        #expect(answer.responseCode == DNSMessage.ResponseCode.serverFailure)
        #expect(answer.questions.map(\.name) == [Self.split])
        #expect(rig.resolver.queries.isEmpty)
    }

    @Test func aMalformedQueryIsAFormatError() async throws {
        let rig = Self.rig(.open)
        let bytes = await rig.filter.answerGuestDNS([0xAB, 0xCD, 1, 0, 0, 1], overTCP: false)
        #expect(Array(bytes.prefix(4)) == [0xAB, 0xCD, 0x80, DNSMessage.ResponseCode.formatError])
    }
}
