import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// A machine's forwards in its worker: the Mac's sockets, the peer check, the tunnel slots and the pumps (ADR-0084).
@Suite(.timeLimit(.minutes(1))) struct PortForwardingTests {
    let listening = FakeLoopbackListening()
    let guest = FakeGuestAgent()
    let events = Recorded<VirtualMachineEvent.Kind>()
    let logs = Recorded<String>()

    static let quick = PortForwarding.Timing(
        slotWait: .milliseconds(300), readWait: .milliseconds(50), udpIdle: .milliseconds(400),
        retries: [.milliseconds(20), .milliseconds(40)], retryEvery: .milliseconds(60),
        silentAgent: .seconds(5), roomPoll: .milliseconds(20))

    // UDP flows that outlast a loaded host's pauses.
    static let lastingFlows = {
        var timing = quick
        timing.udpIdle = .seconds(30)
        return timing
    }()

    // Reads wait as long as the agent allows, as in the app: 24 idle tunnels polling every 50 ms kept a loaded runner
    // too busy to open all 24 within 10 s.
    static let idleReads = GuestTunnelLimits.maximumWait

    static let web = PortForward(hostPort: 18_080, guestPort: 80)
    static let dns = PortForward(transport: .udp, hostPort: 15_353, guestPort: 53)
    static let mac = HostPeer(address: .ipv4(IPv4Address(0x7F00_0001)), port: 50_000)
    static let macIPv6 = HostPeer(address: .ipv6(.loopback), port: 50_001)

    func forwarding(
        timing: PortForwarding.Timing = quick,
        agent: (@Sendable () async throws -> any GuestAgent)? = nil
    ) -> PortForwarding {
        let guest = guest
        let (events, logs) = (events, logs)
        return PortForwarding(
            listening: listening, agent: agent ?? { guest }, record: { events.append($0) },
            log: { logs.append($0) }, timing: timing)
    }

    func connect(_ port: UInt16 = web.hostPort, from peer: HostPeer = mac) throws -> FakeClient {
        try #require(listening.connect(to: port, from: peer))
    }

    static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        var data = Data(capacity: count + 8)
        while data.count < count {
            withUnsafeBytes(of: generator.next() as UInt64) { data.append(contentsOf: $0) }
        }
        return data.prefix(count)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - TCP

    @Test func pumpsBothWays() async throws {
        guest.tunnels.serve(.echo, on: 80)
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        let client = try connect()
        let sent = Self.random(4 << 20)
        let writer = Task {
            var offset = 0
            while offset < sent.count {
                let end = min(offset + 300_000, sent.count)
                try client.write(sent[offset..<end])
                offset = end
                try await Task.sleep(for: .milliseconds(1))
            }
            client.finish()
        }
        let received = try await client.readAll()
        try await writer.value
        #expect(Self.sha256(received) == Self.sha256(sent))
        #expect(Self.sha256(guest.tunnels.received(on: 80)) == Self.sha256(sent))
        #expect(guest.tunnels.opened.map(\.target) == [.localhost])
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            guest.tunnels.closed.contains { !$0.reset }
        }
    }

    @Test func halfClosesEachWay() async throws {
        guest.tunnels.serve(.sendsAndCloses(Data("listing".utf8)), on: 80)
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        let client = try connect()
        // The guest's side closed first; the Mac's side still writes, and the guest takes it.
        #expect(try await client.readAll() == Data("listing".utf8))
        try client.write(Data("late".utf8))
        client.finish()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            guest.tunnels.received(on: 80) == Data("late".utf8)
        }
        #expect(!client.wasReset)
    }

    @Test func aGuestResetResetsTheMac() async throws {
        guest.tunnels.serve(.resets, on: 80)
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        let client = try connect()
        await #expect(throws: POSIXError.self) { _ = try await client.readAll() }
        #expect(client.wasReset)
    }

    // A guest's frame to [::1] reaches the Mac's stack: only the Mac's own loopback is served.
    @Test func dropsPeersOffTheMacsLoopback() async throws {
        guest.tunnels.serve(.echo, on: 80)
        guest.tunnels.serve(.datagramEcho, on: 53, transport: .udp)
        let forwarding = forwarding()
        await forwarding.start([Self.web, Self.dns])
        let stranger = try connect(from: HostPeer(address: try #require(IPAddress("fd00::5")), port: 4000))
        let lan = HostPeer(address: .ipv4(IPv4Address(0x0A00_0002)), port: 4001)
        listening.send(Data("query".utf8), to: Self.dns.hostPort, from: lan)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { stranger.wasReset }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            await forwarding.statuses().map(\.dropped).reduce(0, +) == 2
        }
        #expect(guest.tunnels.opened.isEmpty, "no tunnel opened")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            events.values.filter {
                if case .forwardRefused(_, let reason) = $0 {
                    reason.hasPrefix("not from the Mac's loopback")
                } else {
                    false
                }
            }.count == 2
        }
    }

    @Test func aRefusedConnectResetsAndRecordsOnce() async throws {
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        for _ in 1...3 {
            let client = try connect()
            try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { client.wasReset }
        }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { !events.values.isEmpty }
        try await Task.sleep(for: .milliseconds(50))
        #expect(
            events.values == [.forwardRefused(forward: "18080", reason: "nothing listens on localhost:80 in the guest")]
        )
    }

    @Test func resetsAConnectionWhileTheAgentDoesNotAnswer() async throws {
        let forwarding = forwarding(agent: {
            throw ServiceError.guestAgentSilent(
                GuestSilence(agentSilentFor: .seconds(10), quietFor: .seconds(10), answeredSinceStart: true))
        })
        await forwarding.start([Self.web])
        let client = try connect()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { client.wasReset }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            events.values.contains {
                if case .forwardRefused(_, let reason) = $0 {
                    reason.hasPrefix("the guest agent is not answering")
                } else {
                    false
                }
            }
        }
    }

    @Test func the25thConnectionWaitsForASlot() async throws {
        guest.tunnels.serve(.sink(capacity: 1 << 20), on: 80)
        guest.tunnels.serve(.echo, on: 81)
        let echo = PortForward(hostPort: 18_081, guestPort: 81)
        let forwarding = forwarding(
            timing: {
                var timing = Self.quick
                timing.slotWait = .seconds(5)
                timing.readWait = Self.idleReads
                return timing
            }())
        await forwarding.start([Self.web, echo])
        let held = try (1...PortForwarding.maximumTunnels).map { _ in try connect() }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            guest.tunnels.openTunnels == PortForwarding.maximumTunnels
        }
        let waiting = try connect(echo.hostPort)
        try waiting.write(Data("next".utf8))
        try await Task.sleep(for: .milliseconds(200))
        #expect(guest.tunnels.openTunnels == PortForwarding.maximumTunnels, "it waits")
        held[0].reset()
        waiting.finish()
        #expect(try await waiting.readAll() == Data("next".utf8))
    }

    @Test func the25thConnectionIsResetWhenNoSlotFrees() async throws {
        guest.tunnels.serve(.sink(capacity: 1 << 20), on: 80)
        let forwarding = forwarding(
            timing: {
                var timing = Self.quick
                timing.readWait = Self.idleReads
                return timing
            }())
        await forwarding.start([Self.web])
        let held = try (1...PortForwarding.maximumTunnels).map { _ in try connect() }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            guest.tunnels.openTunnels == PortForwarding.maximumTunnels
        }
        let late = try connect()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { late.wasReset }
        #expect(held.allSatisfy { !$0.wasReset })
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            events.values.contains {
                if case .forwardRefused(_, let reason) = $0 {
                    reason.hasPrefix("24 connections are open")
                } else {
                    false
                }
            }
        }
    }

    // Sends never wait in the agent, so connections a stalled guest holds leave opens and other tunnels moving.
    @Test func sendNeverBlocksOpens() async throws {
        guest.tunnels.serve(.sink(capacity: 64 * 1024), on: 80)
        guest.tunnels.serve(.echo, on: 81)
        let echo = PortForward(hostPort: 18_081, guestPort: 81)
        let forwarding = forwarding()
        await forwarding.start([Self.web, echo])
        let stalled = try (1...8).map { _ in try connect() }
        for client in stalled {
            try client.write(Self.random(512 * 1024))
        }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            guest.tunnels.received(on: 80).count == 8 * 64 * 1024
        }
        let started = ContinuousClock.now
        let client = try connect(echo.hostPort)
        try client.write(Data("open".utf8))
        client.finish()
        #expect(try await client.readAll() == Data("open".utf8))
        #expect(ContinuousClock.now - started < .seconds(2))
        _ = stalled
    }

    // Held answers pile requests up to each limit, and no further: opens first, then the opened tunnels' sends.
    @Test func neverMoreThanThirtyTwoRequestsInFlight() async throws {
        guest.tunnels.serve(.echo, on: 80)
        guest.answering = .silent
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        let clients = try (1...PortForwarding.maximumTunnels).map { _ in try connect() }
        let pumped = Task {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for client in clients {
                    group.addTask {
                        try client.write(Self.random(600_000))
                        client.finish()
                        _ = try await client.readAll()
                    }
                }
                try await group.waitForAll()
            }
        }
        // An open counts before its answer is held, and one released before that would wait forever.
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            guest.heldAnswers == PortForwarding.opensAtOnce
        }
        guest.answerHeld()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            guest.tunnels.mostSendsAndCloses == PortForwarding.sendsAtOnce
        }
        guest.answerAgain()
        try await pumped.value
        let most = guest.tunnels.mostInFlight
        #expect(most.opens == PortForwarding.opensAtOnce)
        #expect(guest.tunnels.mostSendsAndCloses == PortForwarding.sendsAtOnce, "sends and closes share their 4")
        #expect(most.reads <= PortForwarding.maximumTunnels)
        #expect(guest.tunnels.mostAtOnce <= 32)
    }

    // A full queue costs empty sends that ask for room, never bytes sent again.
    @Test func sendsNoMoreThanTheQueuesRoom() async throws {
        let capacity = 64 * 1024
        guest.tunnels.serve(.sink(capacity: capacity), on: 80)
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        let client = try connect()
        try client.write(Self.random(512 * 1024))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            guest.tunnels.received(on: 80).count == capacity
        }
        for drained in 1...3 {
            guest.tunnels.drain()
            try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
                guest.tunnels.received(on: 80).count == (drained + 1) * capacity
            }
        }
        let sent = guest.tunnels.sentBytes
        #expect(sent.dropFirst().allSatisfy { $0 <= capacity }, "\(sent)")
        #expect(sent.reduce(0, +) <= PortForwarding.macChunk + 3 * capacity)
    }

    // An open given up on may still go through in the agent, which would hold the tunnel for 2 minutes.
    @Test func closesATunnelWhoseOpenWasGivenUp() async throws {
        guest.tunnels.serve(.datagramEcho, on: 53, transport: .udp)
        // On a clock that never moves: only the removal ends the wait.
        guest.tunnels.clock = ManualClock()
        guest.tunnels.openAnswerDelay = .seconds(120)
        let forwarding = forwarding()
        await forwarding.start([Self.dns])
        listening.send(Data("query".utf8), to: Self.dns.hostPort, from: Self.mac)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { guest.tunnels.openTunnels == 1 }

        await forwarding.remove(Self.dns.key)

        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { guest.tunnels.openTunnels == 0 }
        #expect(guest.tunnels.closed.map(\.reset) == [true])
        #expect(guest.tunnels.opened.map(\.again) == [false, true])
        #expect(events.values.isEmpty, "a flow the forward's removal ended is no refusal")
    }

    @Test func sendsAgainAfterALostAnswer() async throws {
        guest.tunnels.serve(.echo, on: 80)
        guest.loseAnswers(of: "tunnel/send", count: 2)
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        let client = try connect()
        let sent = Self.random(700_000)
        try client.write(sent)
        client.finish()
        #expect(try await client.readAll() == sent)
        #expect(guest.tunnels.received(on: 80) == sent, "each byte once")
    }

    @Test func opensAgainAfterALostAnswerWithoutASecondTunnel() async throws {
        guest.tunnels.serve(.echo, on: 80)
        guest.loseAnswers(of: "tunnel/open")
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        let client = try connect()
        try client.write(Data("one".utf8))
        client.finish()
        #expect(try await client.readAll() == Data("one".utf8))
        #expect(guest.tunnels.opened.map(\.again) == [false, true])
    }

    @Test func anAgentRestartResetsWithTheReason() async throws {
        guest.tunnels.serve(.echo, on: 80)
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        let client = try connect()
        try client.write(Data("before".utf8))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            guest.tunnels.received(on: 80).count == 6
        }
        guest.restartAgent()
        guest.reconnect()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { client.wasReset }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            logs.values.contains {
                $0.contains("The guest agent no longer holds the tunnel and says there is no tunnel \"")
                    && $0.contains("\": it or the guest restarted")
            }
        }
    }

    @Test func refusesATargetTheGuestDoesNotHave() async throws {
        guest.tunnels.serve(.fails("route\u{1B}[2J\u{202E}" + String(repeating: "x", count: 500)), on: 80)
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        let client = try connect()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { client.wasReset }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { !events.values.isEmpty }
        let reason = try #require(
            events.values.compactMap { event -> String? in
                if case .forwardRefused(_, let reason) = event { reason } else { nil }
            }.first)
        #expect(reason.count <= GuestText.maximumReason)
        #expect(reason.hasPrefix("route\\u{1b}[2J\\u{202e}"))
        #expect(!reason.unicodeScalars.contains { $0.properties.generalCategory == .control })
    }

    // MARK: - UDP

    @Test func udpRepliesGoToTheirPeerOnly() async throws {
        guest.tunnels.serve(.datagramEcho, on: 53, transport: .udp)
        let forwarding = forwarding(timing: Self.lastingFlows)
        await forwarding.start([Self.dns])
        listening.send(Data("from v4".utf8), to: Self.dns.hostPort, from: Self.mac)
        listening.send(Data("from v6".utf8), to: Self.dns.hostPort, from: Self.macIPv6)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            listening.replies(on: Self.dns.hostPort, to: Self.mac) == [Data("from v4".utf8)]
                && listening.replies(on: Self.dns.hostPort, to: Self.macIPv6) == [Data("from v6".utf8)]
        }
        #expect(await forwarding.statuses().first?.connections == 2)
    }

    // Idle counts from a flow's last datagram either way, not from its open, on the forwarding's clock.
    @Test func udpFlowIdlesOutOnlyOnceIdle() async throws {
        guest.tunnels.serve(.datagramEcho, on: 53, transport: .udp)
        let clock = ManualClock()
        var timing = Self.quick
        timing.udpIdle = .seconds(1)
        timing.clock = clock
        let forwarding = forwarding(timing: timing)
        await forwarding.start([Self.dns])
        func exchange(_ text: String, from peer: HostPeer) async throws {
            let before = listening.replies(on: Self.dns.hostPort, to: peer).count
            listening.send(Data(text.utf8), to: Self.dns.hostPort, from: peer)
            try await eventually(every: .milliseconds(5)) {
                listening.replies(on: Self.dns.hostPort, to: peer).count > before
            }
        }
        // Each flow's read looks at the clock once a round.
        func lookedAgain(_ times: Int) async throws {
            let looks = clock.looks
            try await eventually(every: .milliseconds(5)) { clock.looks >= looks + times }
        }
        try await exchange("once", from: Self.mac)
        try await exchange("busy", from: Self.macIPv6)
        clock.advance(by: .milliseconds(600))
        try await exchange("busy", from: Self.macIPv6)
        clock.advance(by: .milliseconds(399))
        try await lookedAgain(4)
        #expect(guest.tunnels.closed.isEmpty, "the first peer was quiet for 999 ms")

        clock.advance(by: .milliseconds(1))
        try await eventually(every: .milliseconds(5)) { guest.tunnels.closed.count == 1 }
        // Only the second peer's flow reads now.
        try await lookedAgain(2)
        #expect(guest.tunnels.closed.count == 1, "only the idle peer's tunnel closed")
        #expect(await forwarding.statuses().first?.connections == 1)
        let opens = guest.tunnels.opened.count
        try await exchange("still", from: Self.macIPv6)
        #expect(guest.tunnels.opened.count == opens, "the busy peer kept its tunnel")

        clock.advance(by: .seconds(1))
        try await eventually(every: .milliseconds(5)) { await forwarding.statuses().first?.connections == 0 }
        try await eventually(every: .milliseconds(5)) { guest.tunnels.closed.count == 2 }
    }

    @Test func udpEvictsTheLeastRecentlyUsedFlowAtTheCap() async throws {
        guest.tunnels.serve(.datagramEcho, on: 53, transport: .udp)
        let forwarding = forwarding(timing: Self.lastingFlows)
        await forwarding.start([Self.dns])
        let peers = (0...PortForwarding.maximumTunnels).map {
            HostPeer(address: .ipv4(IPv4Address(0x7F00_0001)), port: 40_000 + UInt16($0))
        }
        func answered(_ peer: HostPeer, _ count: Int) async throws {
            try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
                listening.replies(on: Self.dns.hostPort, to: peer).count == count
            }
        }
        for peer in peers.dropLast() {
            listening.send(Data("hi".utf8), to: Self.dns.hostPort, from: peer)
            try await answered(peer, 1)
        }
        // The oldest peer is used again, so the second oldest is the least recently used.
        listening.send(Data("again".utf8), to: Self.dns.hostPort, from: peers[0])
        try await answered(peers[0], 2)
        listening.send(Data("last".utf8), to: Self.dns.hostPort, from: peers[PortForwarding.maximumTunnels])
        try await answered(peers[PortForwarding.maximumTunnels], 1)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { guest.tunnels.closed.count == 1 }
        #expect(await forwarding.statuses().first?.connections == PortForwarding.maximumTunnels)

        let opens = guest.tunnels.opened.count
        listening.send(Data("still".utf8), to: Self.dns.hostPort, from: peers[0])
        try await answered(peers[0], 3)
        #expect(guest.tunnels.opened.count == opens, "the peer used again kept its tunnel")
        listening.send(Data("back".utf8), to: Self.dns.hostPort, from: peers[1])
        try await answered(peers[1], 2)
        #expect(guest.tunnels.opened.count == opens + 1, "the least recently used peer lost its tunnel")
    }

    @Test func udpDropsDatagramsAbove65507Bytes() async throws {
        guest.tunnels.serve(.datagramEcho, on: 53, transport: .udp)
        let forwarding = forwarding()
        await forwarding.start([Self.dns])
        listening.send(Data(count: GuestTunnelFrames.maximumDatagram + 1), to: Self.dns.hostPort, from: Self.macIPv6)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            await forwarding.statuses().first?.dropped == 1
        }
        listening.send(Data(count: GuestTunnelFrames.maximumDatagram), to: Self.dns.hostPort, from: Self.macIPv6)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            listening.replies(on: Self.dns.hostPort, to: Self.macIPv6).map(\.count) == [
                GuestTunnelFrames.maximumDatagram
            ]
        }
    }

    // The guest sets the count, so no value of it can trap the worker.
    @Test func countsTheAgentsDropsWithoutOverflow() async throws {
        guest.tunnels.serve(.datagramEcho, on: 53, transport: .udp)
        let forwarding = forwarding(timing: Self.lastingFlows)
        await forwarding.start([Self.dns])
        for peer in [Self.mac, Self.macIPv6] {
            listening.send(Data("ping".utf8), to: Self.dns.hostPort, from: peer)
            try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
                !listening.replies(on: Self.dns.hostPort, to: peer).isEmpty
            }
        }
        guest.tunnels.reportDropped(3, on: 53)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            await forwarding.statuses().first?.dropped == 6
        }
        guest.tunnels.reportDropped(.max, on: 53)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            await forwarding.statuses().first?.dropped == .max
        }
    }

    @Test func aRefusedDatagramRecordsTheForward() async throws {
        guest.tunnels.serve(.datagramRefused, on: 53, transport: .udp)
        let forwarding = forwarding()
        await forwarding.start([Self.dns])
        listening.send(Data("query".utf8), to: Self.dns.hostPort, from: Self.mac)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            events.values.contains(
                .forwardRefused(forward: "15353/udp", reason: "nothing listens on localhost:53 (udp) in the guest"))
        }
    }

    // MARK: - Forwards

    @Test func replacingAForwardKeepsItsSockets() async throws {
        guest.tunnels.serve(.echo, on: 81)
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        try await forwarding.add(PortForward(hostPort: Self.web.hostPort, guestPort: 81))
        #expect(listening.listens.count == 1)
        let client = try connect()
        client.finish()
        _ = try await client.readAll()
        #expect(guest.tunnels.opened.map(\.port) == [81])
        #expect(await forwarding.statuses().map(\.forward.guestPort) == [81])
    }

    @Test func removeResetsItsConnections() async throws {
        guest.tunnels.serve(.sink(capacity: 1 << 20), on: 80)
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        let client = try connect()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { guest.tunnels.openTunnels == 1 }
        await forwarding.remove(Self.web.key)
        #expect(client.wasReset)
        #expect(!listening.isListening(Self.web.hostPort))
        #expect(await forwarding.statuses().isEmpty)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            guest.tunnels.closed.map(\.reset) == [true]
        }
    }

    // `vm set --unforward P --forward P:…` in one request: the removal returns once its sockets are closed, so the
    // addition binds the port again.
    @Test func aRemovalReturnsOnceItsSocketsAreClosed() async throws {
        let forwarding = forwarding()
        await forwarding.start([Self.web, Self.dns])
        listening.holdStops()
        let removals = Task {
            await forwarding.remove(Self.web.key)
            await forwarding.remove(Self.dns.key)
            return listening.isListening(Self.web.hostPort) || listening.isListening(Self.dns.hostPort, .udp)
        }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { listening.heldStops == 1 }
        listening.releaseStops()

        #expect(await removals.value == false, "each removal returned after its close")
        try await forwarding.add(Self.web)
        try await forwarding.add(Self.dns)
        #expect(listening.isListening(Self.web.hostPort) && listening.isListening(Self.dns.hostPort, .udp))
        #expect(await forwarding.statuses().map(\.state) == [.listening, .listening])
    }

    @Test func stopResetsEverything() async throws {
        guest.tunnels.serve(.sink(capacity: 1 << 20), on: 80)
        let forwarding = forwarding()
        await forwarding.start([Self.web, Self.dns])
        let client = try connect()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { guest.tunnels.openTunnels == 1 }
        await forwarding.stop()
        #expect(client.wasReset)
        #expect(!listening.isListening(Self.web.hostPort) && !listening.isListening(Self.dns.hostPort, .udp))
    }

    @Test func aPortInUseIsNotAdded() async throws {
        listening.refuse(Self.web.hostPort, with: .inUse(address: "127.0.0.1:18080"))
        let forwarding = forwarding()
        await #expect(
            throws: ServiceError.forwardUnavailable(
                "127.0.0.1:18080 (tcp) is in use on the Mac; `lsof -nP -iTCP:18080` shows by what.")
        ) { try await forwarding.add(Self.web) }
        #expect(await forwarding.statuses().isEmpty)
    }

    @Test func retriesAnUnavailableForwardWithBackoff() async throws {
        listening.refuse(Self.dns.hostPort, with: .inUse(address: "[::1]:15353"))
        let forwarding = forwarding()
        await forwarding.start([Self.dns])
        let reason = "[::1]:15353 (udp) is in use on the Mac; `lsof -nP -iUDP:15353` shows by what"
        #expect(await forwarding.statuses().map(\.state) == [.unavailable(reason)])
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            events.values == [.forwardUnavailable(forward: "15353/udp", reason: reason)]
        }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { listening.listens.count >= 4 }
        listening.refuse(Self.dns.hostPort, with: nil)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            await forwarding.statuses().map(\.state) == [.listening]
        }
        #expect(listening.isListening(Self.dns.hostPort, .udp))
    }

    @Test func probesOnlyTheFirstBind() async throws {
        listening.refuse(Self.web.hostPort, with: .inUse(address: "127.0.0.1:18080"))
        let forwarding = forwarding()
        await forwarding.start([Self.web])
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { listening.listens.count >= 3 }
        #expect(listening.listens.map(\.probing).prefix(3) == [true, false, false])
    }

    // MARK: - ssh

    @Test func streamToGuestPortCarriesAnSSHStream() async throws {
        guest.tunnels.serve(.echo, on: 22)
        let forwarding = forwarding()
        let connection = FakeConnectionPair()
        try await forwarding.connect(toGuestPort: 22, over: connection.forward)
        try connection.client.write(Data("SSH-2.0-test\r\n".utf8))
        connection.client.finish()
        #expect(try await connection.client.readAll() == Data("SSH-2.0-test\r\n".utf8))
    }

    @Test func aStreamToAClosedPortThrowsTheRefusal() async throws {
        let forwarding = forwarding()
        let connection = FakeConnectionPair()
        await #expect(
            throws: ServiceError.guestConnectFailed(.refused, "nothing listens on localhost:22 in the guest")
        ) { try await forwarding.connect(toGuestPort: 22, over: connection.forward) }
        #expect(connection.client.wasReset)
    }
}

// Values a closure records, in order.
final class Recorded<Value: Sendable>: Sendable {
    private let state = Mutex<[Value]>([])

    func append(_ value: Value) {
        state.withLock { $0.append(value) }
    }

    var values: [Value] {
        state.withLock { $0 }
    }
}
