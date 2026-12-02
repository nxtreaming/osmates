import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesEgress

// A filtered run's SYNs carry no larger MSS than the Mac's route toward the other end takes (ADR-0086).
@Suite(.timeLimit(.minutes(1)))
struct SegmentSizeTests {
    static let remote4 = TestFrames.address("1.1.1.1")
    static let remote6 = TestFrames.address("2606:4700:4700::1111")

    static func mss(_ value: UInt16) -> [UInt8] {
        [2, 4, UInt8(value >> 8), UInt8(value & 0xFF)]
    }

    static func syn(
        to destination: HostAddress = remote4, options: [UInt8] = mss(1460), flags: TCPFlags = [.syn]
    ) -> [UInt8] {
        let source = destination.isIPv6 ? TestFrames.guest6 : TestFrames.guest4
        return TestFrames.tcp(
            from: source, to: destination,
            TestFrames.TCP(
                acknowledgment: flags.contains(.ack) ? 5000 : 0, flags: flags,
                options: options + [4, 2, 1, 3, 3, 7]))
    }

    static func synAck(from remote: HostAddress = remote4, options: [UInt8] = mss(1460)) -> [UInt8] {
        let guest = remote.isIPv6 ? TestFrames.guest6 : TestFrames.guest4
        return TestFrames.tcp(
            from: remote, to: guest,
            TestFrames.TCP(
                sourcePort: 443, destinationPort: 40000, sequence: 7000, acknowledgment: 1001, flags: [.syn, .ack],
                options: options),
            sourceMAC: TestFrames.macMAC, destinationMAC: TestFrames.guestMAC)
    }

    // The MSS values the frame offers, and whether its checksums hold.
    static func read(_ frame: [UInt8]) -> (mss: [UInt16], valid: Bool) {
        frame.withUnsafeBytes { bytes in
            guard let ip = FrameParser.parse(bytes)?.ip else { return ([], false) }
            return (SegmentSize.options(bytes, ip).map(\.value), Checksum.isValid(bytes, ip))
        }
    }

    static func clamp(_ frame: [UInt8], to limit: UInt16) -> (frame: [UInt8], changed: Bool) {
        var bytes = frame
        let changed = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let ip = FrameParser.parse(UnsafeRawBufferPointer(buffer))?.ip else { return false }
            return SegmentSize.clamp(buffer, ip, to: limit)
        }
        return (bytes, changed)
    }

    static func rig(mtu: Int?, policy: EgressPolicy = EgressPolicy(mode: .open)) -> FilterRig {
        rig(FakeHostRouteMTU(known: mtu.map(RouteMTU.mtu) ?? .unavailable), policy: policy)
    }

    // Every route has to be looked up, and each lookup waits for the test's answer.
    static func unreadRig(policy: EgressPolicy = EgressPolicy(mode: .open)) -> FilterRig {
        rig(FakeHostRouteMTU(known: nil), policy: policy)
    }

    static func rig(_ routes: FakeHostRouteMTU, policy: EgressPolicy) -> FilterRig {
        let rig = FilterRig(policy: policy, routeMTU: routes)
        rig.lease()
        return rig
    }

    // The filter's queue runs the lookup it started, then what the answer let through.
    static func answer(_ rig: FilterRig, _ route: RouteMTU) {
        rig.filter.queue.sync {}
        rig.routeMTU.answer(route)
        rig.filter.queue.sync {}
    }

    static func isSYN(_ frame: [UInt8]) -> Bool {
        TestFrames.parsed(frame)?.tcp?.flags.contains(.syn) == true
    }

    // MARK: - The option

    @Test func theLargestIsTheMTULessTheFixedHeaders() {
        #expect(SegmentSize.largest(mtu: 1492, ipv6: false) == 1452)
        #expect(SegmentSize.largest(mtu: 1492, ipv6: true) == 1432)
        #expect(SegmentSize.largest(mtu: 1500, ipv6: false) == 1460)
        #expect(SegmentSize.largest(mtu: 16384, ipv6: false) == 16344)
        #expect(SegmentSize.largest(mtu: 67, ipv6: false) == nil)
        #expect(SegmentSize.largest(mtu: 1279, ipv6: true) == nil)
    }

    @Test(arguments: [false, true]) func lowersTheOptionWithAValidChecksum(ipv6: Bool) {
        let (frame, changed) = Self.clamp(Self.syn(to: ipv6 ? Self.remote6 : Self.remote4), to: 1432)
        #expect(changed)
        #expect(Self.read(frame).mss == [1432])
        #expect(Self.read(frame).valid)
    }

    // A lone NOP before the option puts its value across two of the checksum's 16-bit words.
    @Test func keepsTheChecksumWhenTheValueSitsAtAnOddOffset() {
        let original = Self.syn(options: [1] + Self.mss(1460) + [1, 1, 1])
        #expect(Self.read(original).valid)
        let (frame, changed) = Self.clamp(original, to: 1452)
        #expect(changed)
        #expect(Self.read(frame).mss == [1452])
        #expect(Self.read(frame).valid)
    }

    @Test func neverRaisesAnOption() {
        let original = Self.syn(options: Self.mss(1200))
        let (frame, changed) = Self.clamp(original, to: 1452)
        #expect(!changed)
        #expect(frame == original)
    }

    @Test func leavesASegmentWithoutTheOption() {
        let original = Self.syn(options: [1, 1, 1, 1])
        #expect(!Self.clamp(original, to: 536).changed)
        let data = TestFrames.tcp(
            to: Self.remote4, TestFrames.TCP(flags: [.ack], options: Self.mss(1460), payload: [1, 2, 3]))
        #expect(Self.read(data).mss.isEmpty, "only a SYN's option counts")
        #expect(Self.clamp(data, to: 536).frame == data)
    }

    // An option whose length is short, runs past the header, or an MSS that is not four bytes.
    @Test(arguments: [[2, 4, 5, 0xB4, 8, 1], [2, 4, 5, 0xB4, 8, 12, 0, 0], [2, 3, 5, 1], [2, 4, 5, 0xB4, 30, 0]])
    func leavesOptionsThatDoNotParse(options: [UInt8]) {
        let original = TestFrames.tcp(to: Self.remote4, TestFrames.TCP(options: options))
        #expect(Self.read(original).mss.isEmpty)
        #expect(Self.clamp(original, to: 536).frame == original)
    }

    // MARK: - The filter

    @Test(arguments: [false, true]) func clampsTheGuestsSYNToTheMacsRoute(ipv6: Bool) {
        let rig = Self.rig(mtu: 1492)
        let destination = ipv6 ? Self.remote6 : Self.remote4
        let sent = rig.send(Self.syn(to: destination))
        #expect(sent.count == 1)
        #expect(sent.map(Self.read).map(\.mss) == [[ipv6 ? 1432 : 1452]])
        #expect(sent.allSatisfy { Self.read($0).valid })
        #expect(rig.routeMTU.asked == [destination.domain])
        let again = rig.send(Self.syn(to: destination))
        #expect(again.map(Self.read).map(\.mss) == [[ipv6 ? 1432 : 1452]], "a SYN sent again")
    }

    @Test(arguments: [false, true]) func clampsTheServersSYNACKToTheMacsRoute(ipv6: Bool) {
        let rig = Self.rig(mtu: 1492)
        let remote = ipv6 ? Self.remote6 : Self.remote4
        rig.send(Self.syn(to: remote))
        let back = rig.fromNetwork([Self.synAck(from: remote)])
        #expect(back.map(Self.read).map(\.mss) == [[ipv6 ? 1432 : 1452]])
        #expect(back.allSatisfy { Self.read($0).valid })
    }

    @Test func passesASYNAsItCameWhenTheRouteTakes1500() {
        let rig = Self.rig(mtu: 1500)
        let syn = Self.syn()
        #expect(rig.send(syn) == [syn])
        let synAck = Self.synAck()
        #expect(rig.fromNetwork([synAck]) == [synAck])
    }

    @Test func passesASYNAsItCameWithoutARoute() {
        let rig = Self.rig(mtu: nil)
        let syn = Self.syn()
        #expect(rig.send(syn) == [syn])
    }

    @Test func passesASYNWithoutTheOption() {
        let rig = Self.rig(mtu: 1492)
        let syn = Self.syn(options: [1, 1, 1, 1])
        #expect(rig.send(syn) == [syn])
        #expect(rig.routeMTU.asked.isEmpty, "nothing to clamp asks for no route")
    }

    @Test func leavesASYNWhoseOptionsDoNotParseToTheChecks() {
        let options: [UInt8] = [2, 4, 5, 0xB4, 30, 0]
        let syn = TestFrames.tcp(to: Self.remote4, TestFrames.TCP(options: options))
        #expect(Self.rig(mtu: 1492).send(syn) == [syn])
        let allowlist = EgressPolicy(mode: .allowlist, rules: [TestFrames.fixture(try? EgressRule("1.1.1.0/24"))])
        #expect(Self.rig(mtu: 1492, policy: allowlist).send(syn) == [syn])
        #expect(Self.rig(mtu: 1492, policy: EgressPolicy(mode: .blocked)).send(syn).isEmpty)
    }

    // The guest's link and the Mac itself are reached without the uplink.
    @Test func leavesTheLinkAndTheMacAlone() {
        let rig = Self.rig(mtu: 1280)
        for destination in [TestFrames.peer4, TestFrames.gateway4, TestFrames.macLAN] {
            let syn = Self.syn(to: destination)
            #expect(rig.send(syn) == [syn], "\(destination)")
        }
        #expect(rig.routeMTU.asked.isEmpty)
    }

    // A flow held for its server name gets the clamp too, with the SYN's Fast Open data taken off.
    @Test func clampsAHeldFlowsSYN() {
        let rig = Self.rig(
            mtu: 1492,
            policy: EgressPolicy(mode: .allowlist, rules: [TestFrames.fixture(try? EgressRule("example.com"))]))
        EgressFilterTests.resolve(rig, "example.com", to: ["1.1.1.1"])
        let syn = TestFrames.tcp(
            to: Self.remote4, TestFrames.TCP(options: Self.mss(1460) + [34, 2], payload: [1, 2, 3]))
        let sent = rig.send(syn)
        #expect(sent.map(Self.read).map(\.mss) == [[1452]])
        #expect(sent.allSatisfy { Self.read($0).valid })
    }

    // MARK: - The wait for the route

    @Test(arguments: [false, true]) func aSYNWaitsForItsRouteWithoutHoldingThePump(ipv6: Bool) {
        let rig = Self.unreadRig()
        let destination = ipv6 ? Self.remote6 : Self.remote4
        #expect(rig.send(Self.syn(to: destination)).isEmpty)
        #expect(rig.send(Self.syn(to: destination)).isEmpty, "a SYN sent again while the first waits")
        rig.filter.queue.sync {}
        #expect(rig.routeMTU.waiting == [destination.domain], "one lookup")
        Self.answer(rig, .mtu(1492))
        #expect(rig.link.frames.map(Self.read).map(\.mss) == [[ipv6 ? 1432 : 1452]])
        #expect(rig.link.frames.allSatisfy { Self.read($0).valid })
        #expect(rig.send(Self.syn(to: destination)).map(Self.read).map(\.mss) == [[ipv6 ? 1432 : 1452]])
    }

    @Test func aSYNACKWaitsForItsRoute() {
        let rig = Self.unreadRig()
        let syn = Self.syn(options: [1, 1, 1, 1])
        #expect(rig.send(syn) == [syn], "nothing to clamp waits for nothing")
        #expect(rig.fromNetwork([Self.synAck()]).isEmpty)
        Self.answer(rig, .mtu(1492))
        let back = rig.fromNetwork()
        #expect(back.map(Self.read).map(\.mss) == [[1452]])
        #expect(back.allSatisfy { Self.read($0).valid })
    }

    @Test func aSYNWithoutARouteGoesAsItCame() {
        let rig = Self.unreadRig()
        let syn = Self.syn()
        rig.send(syn)
        Self.answer(rig, .unavailable)
        #expect(rig.link.frames == [syn])
    }

    @Test func aSYNPastTheWaitGoesAsItCame() async throws {
        let rig = Self.unreadRig()
        let syn = Self.syn()
        rig.send(syn)
        rig.clock.advance(seconds: Double(EgressFilter.routeWait) / 1e9)
        try await eventually(timeout: .seconds(2)) { !rig.link.frames.isEmpty }
        #expect(rig.link.frames == [syn])
        Self.answer(rig, .mtu(1492))
        #expect(rig.link.frames == [syn], "the late answer finds nothing waiting")
    }

    // The flow the policy ended gets its resets, never the SYN that waited.
    @Test func aSYNWhoseFlowThePolicyEndedNeverLeaves() {
        let rig = Self.unreadRig()
        rig.send(Self.syn())
        rig.filter.apply(EgressPolicy(mode: .blocked))
        Self.answer(rig, .mtu(1492))
        #expect(rig.link.frames.contains { EgressFilterTests.isReset($0, to: Self.remote4) })
        #expect(!rig.link.frames.contains(where: Self.isSYN))
    }

    @Test func nothingWaitingLeavesOnceTheRunStops() {
        let rig = Self.unreadRig()
        rig.send(Self.syn())
        rig.filter.stop()
        Self.answer(rig, .mtu(1492))
        #expect(rig.link.frames.isEmpty)
    }

    @Test func aFullWaitDropsTheSYNsPastIt() {
        let rig = Self.unreadRig()
        let limit = EgressFilter.Limits().awaitingRoute
        for port in 0..<(limit + 1) {
            let syn = TestFrames.tcp(
                to: Self.remote4,
                TestFrames.TCP(sourcePort: 40000 + UInt16(port), options: Self.mss(1460) + [4, 2, 1, 3, 3, 7]))
            #expect(rig.send(syn).isEmpty)
        }
        Self.answer(rig, .mtu(1492))
        #expect(rig.link.frames.count == limit)
        #expect(rig.link.frames.allSatisfy { Self.read($0).mss == [1452] })
    }
}
