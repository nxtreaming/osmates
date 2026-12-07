import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesMCP
import OSMatesPlatform
import OSMatesTesting
import Testing

@testable import OSMatesRemote

// Both Macs' helpers on one connection in memory: pairing, events and MCP, as the routes run after TLS (ADR-0151).
@Suite(.timeLimit(.minutes(1))) struct DeviceProtocolTests {
    static func spki() -> Data {
        DeviceFingerprint.p256SPKI(P256.Signing.PrivateKey().publicKey.x963Representation)!
    }

    let hostSPKI = spki()
    let clientSPKI: Data
    let laptop: PairedMac
    // osmatesd on the host, which has the other Mac paired; only the helper's trust says whether it is now.
    let host: FakeRemoteDeviceHelper
    let client = FakeRemoteDeviceHelper()
    let trust = DeviceTrust()
    let opener = FakeRemoteSessionOpener(profile: .full)
    // Each time the host declared the person's network activity.
    let acted = Locked(0)

    init() {
        clientSPKI = Self.spki()
        laptop = PairedMac(
            id: RemoteDeviceID("mac-0123456789ab")!, name: "Laptop", fingerprint: DeviceFingerprint(spki: clientSPKI),
            pairedAt: .now)
        host = FakeRemoteDeviceHelper(paired: [laptop])
    }

    func sessions() -> DeviceMCPSessions {
        DeviceMCPSessions(
            opener: opener, makeServer: MCPEndpoint.sessionServer(version: "1.0", recognizer: FakeTextRecognizer()))
    }

    // The host's and the other Mac's ends, each served as its helper serves it.
    func connect(
        _ route: DeviceProtocol.Route, version: Int = DeviceProtocol.version,
        hostVersion: Int = DeviceProtocol.version, sessions: (any DeviceSessionEndpoint)? = nil,
        host: FakeRemoteDeviceHelper? = nil
    ) -> (dialing: DeviceDialing, served: Task<Void, Never>, cut: @Sendable () -> Void) {
        let (hostEnd, clientEnd) = MemoryDeviceChannel.pair()
        let acted = acted
        let side = DeviceHost(
            name: "Studio", spki: hostSPKI, service: host ?? self.host, requests: host ?? self.host,
            sessions: sessions ?? self.sessions(),
            trust: trust, machinesEvery: .milliseconds(20), questionsWait: .milliseconds(50),
            confirmation: .seconds(5), version: hostVersion, activity: { acted.withLock { $0 += 1 } })
        let peer = DevicePeerIdentity(spki: clientSPKI, address: "192.168.1.20:52160")
        let served = Task { await side.serve(route, version: version, channel: hostEnd, peer: peer) }
        let hostSPKI = hostSPKI
        let dialing = DeviceDialing(
            name: "Laptop", spki: clientSPKI, service: client,
            connect: { _ in DeviceConnection(channel: clientEnd, hostSPKI: hostSPKI) },
            lines: { LineSocket($0, limit: $1) })
        return (dialing, served, { clientEnd.cut() })
    }

    // A host whose WebSocket opened and which then says nothing; its end is kept for the test's length.
    func silentHost(_ timing: DeviceDialing.Timing) -> (DeviceDialing, MemoryDeviceChannel) {
        let (hostEnd, clientEnd) = MemoryDeviceChannel.pair()
        let hostSPKI = hostSPKI
        let dialing = DeviceDialing(
            name: "Laptop", spki: clientSPKI, service: client,
            connect: { _ in DeviceConnection(channel: clientEnd, hostSPKI: hostSPKI) },
            lines: { LineSocket($0, limit: $1) }, timing: timing)
        return (dialing, hostEnd)
    }

    // The app's end of the socket the helper handed over, read through one reader.
    func handed(_ number: Int = 1) async throws -> (App, RemoteDialOutcome) {
        try await eventually(timeout: .seconds(10)) { client.dialed.count >= number }
        let dialed = try #require(client.dialed.dropFirst(number - 1).first)
        let socket = try #require(dialed.socket)
        let lines = LineSocket(socket, limit: DeviceProtocol.maximumLine + 1)
        return (App(socket: lines, reader: StreamReader(lines.lines)), dialed.outcome)
    }

    struct App {
        let socket: LineSocket
        let reader: StreamReader

        func send(_ line: Data) async -> Bool { await socket.send(line) }
        func finishWriting() { socket.finishWriting() }
        func close() { socket.close() }
    }

    static func next<Value>(_ app: App, _ parse: (Data) throws -> Value) async throws -> Value {
        guard let line = await app.reader.next() else { throw TestFailure(description: "the socket ended") }
        return try parse(line)
    }

    // MARK: - /v1/pair

    @Test func matchingCodesPairBothMacsOnceBothPeopleSaySo() async throws {
        trust.update(paired: [], pairingUntil: .now.addingTimeInterval(300))
        let (dialing, served, _) = connect(.pair)
        let dial = RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .pair)
        let dialed = Task { await dialing.dial(dial) }
        let (app, outcome) = try await handed()
        #expect(outcome == .connected(session: nil))
        guard case .code(let code, let name, let fingerprint) = try await Self.next(app, DeviceFrames.progress) else {
            Issue.record("no code")
            return
        }
        #expect(name == "Studio" && fingerprint == DeviceFingerprint(spki: hostSPKI))
        try await eventually(timeout: .seconds(10)) { !host.asks.isEmpty }
        let ask = try #require(host.asks.first)
        #expect(ask.code == code, "both Macs show the same 6 digits")
        #expect(ask.name == "Laptop" && ask.fingerprint == DeviceFingerprint(spki: clientSPKI))

        host.answerPairing(.paired(laptop))
        #expect(try await Self.next(app, DeviceFrames.progress) == .hostPaired(host: "Studio", as: "Laptop"))
        _ = await app.send(DeviceFrames.encode(PairingProgress.keep(true)))
        guard case .kept(let kept) = try await Self.next(app, DeviceFrames.progress) else {
            Issue.record("not kept")
            return
        }
        #expect(kept.name == "Studio" && kept.fingerprint == DeviceFingerprint(spki: hostSPKI))
        #expect(client.remembered.map(\.address) == ["studio.local"] && host.forgotten.isEmpty)
        await dialed.value
        await served.value
        #expect(acted.value == 3, "the hello, the reveal and the confirmation are the person's")
    }

    // A party in between that failed at the host can still tell the other Mac it paired: its person says no.
    @Test func theOtherMacsNoTakesTheKeyOffTheHost() async throws {
        trust.update(paired: [], pairingUntil: .now.addingTimeInterval(300))
        let (dialing, served, _) = connect(.pair)
        let dialed = Task { await dialing.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .pair)) }
        let (app, _) = try await handed()
        _ = try await Self.next(app, DeviceFrames.progress)
        try await eventually(timeout: .seconds(10)) { !host.asks.isEmpty }
        host.answerPairing(.paired(laptop))
        _ = try await Self.next(app, DeviceFrames.progress)
        _ = await app.send(DeviceFrames.encode(PairingProgress.keep(false)))
        await served.value
        await dialed.value
        #expect(host.forgotten == [DeviceFingerprint(spki: clientSPKI)] && client.remembered.isEmpty)
    }

    @Test func aMacThatLeavesBeforeTheCodeEndsItsAsk() async throws {
        trust.update(paired: [], pairingUntil: .now.addingTimeInterval(300))
        let (dialing, served, cut) = connect(.pair)
        let dialed = Task { await dialing.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .pair)) }
        let (app, _) = try await handed()
        _ = try await Self.next(app, DeviceFrames.progress)
        try await eventually(timeout: .seconds(10)) { !host.asks.isEmpty }
        cut()
        await served.value
        #expect(host.askEnded == [DeviceFingerprint(spki: clientSPKI)])
        app.close()
        await dialed.value
    }

    @Test func outsideAWindowAndOnAnotherVersionNothingPairs() async throws {
        let (dialing, served, _) = connect(.pair)
        let dialed = Task { await dialing.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .pair)) }
        let (app, _) = try await handed()
        guard case .refused(let closed) = try await Self.next(app, DeviceFrames.progress) else {
            Issue.record("paired outside a window")
            return
        }
        #expect(closed.code == "deviceNotAllowed" && closed.message.contains("no pairing window"))
        await served.value
        await dialed.value
        #expect(host.asks.isEmpty && acted.value == 0)

        trust.update(paired: [laptop], pairingUntil: nil)
        let (events, older, _) = connect(.events, version: DeviceProtocol.version + 1)
        await events.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, name: "Studio", route: .events))
        await older.value
        guard case .failed(let refusal) = client.dialed.last?.outcome else {
            Issue.record("another version connected")
            return
        }
        #expect(refusal.code == "deviceProtocolMismatch" && refusal.version == DeviceProtocol.version)
        #expect(refusal.message == "Studio", "the Mac on the older version is the one to update")
    }

    // The code of a refusal reaches the app and the command line, which explain it: which Mac to update.
    @Test func aPairingWithAnotherVersionSaysWhichMacToUpdate() async throws {
        trust.update(paired: [], pairingUntil: .now.addingTimeInterval(300))
        for (number, (version, hostVersion, update)) in [
            (DeviceProtocol.version + 1, DeviceProtocol.version, "studio.local"),
            (DeviceProtocol.version, DeviceProtocol.version + 1, "this Mac (Laptop)"),
        ].enumerated() {
            let (dialing, served, _) = connect(.pair, version: version, hostVersion: hostVersion)
            let dialed = Task {
                await dialing.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .pair))
            }
            let (app, _) = try await handed(number + 1)
            guard case .refused(let refusal) = try await Self.next(app, DeviceFrames.progress) else {
                Issue.record("paired across versions")
                return
            }
            #expect(refusal.code == "deviceProtocolMismatch" && refusal.version == hostVersion)
            let error = ServiceError(refusal)
            #expect(error == .deviceProtocolMismatch(update: update))
            #expect(error.description.contains("Update OSMates on \(update)"))
            await served.value
            app.close()
            await dialed.value
        }
        #expect(host.asks.isEmpty)
    }

    // MARK: - Silent hosts

    @Test func aSilentHostEndsEachDialInTime() async throws {
        let clock = ManualClock()
        let quick = DeviceDialing.Timing(message: .milliseconds(100), confirmation: .milliseconds(200), clock: clock)
        let hello = DeviceMCPHello(client: AgentClient(key: "cdhash:ab", kind: .adHoc, name: "agent"), profile: .full)
        for route in [RemoteDialRoute.events, .mcp(hello)] {
            let (dialing, hostEnd) = silentHost(quick)
            let dialed = Task {
                await dialing.dial(
                    RemoteDial(address: "studio.local", pin: nil, mac: nil, name: "Studio", route: route))
            }
            try await eventually { clock.sleepers == 1 }
            clock.advance(by: .milliseconds(99))
            #expect(clock.sleepers == 1, "not before the message's limit")
            clock.advance(by: .milliseconds(1))
            try await value(of: dialed)
            guard case .failed(let refusal) = client.dialed.last?.outcome else {
                Issue.record("a silent host connected")
                return
            }
            #expect(refusal.code == "remoteUnavailable" && refusal.message.contains("didn't answer in time"))
            #expect(hostEnd.closedWith == nil, "the host never closed")
        }

        let (dialing, hostEnd) = silentHost(quick)
        let dialed = Task { await dialing.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .pair)) }
        let (app, outcome) = try await handed(3)
        #expect(outcome == .connected(session: nil))
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(100))
        guard case .failed(let message) = try await Self.next(app, DeviceFrames.progress) else {
            Issue.record("a silent host paired")
            return
        }
        #expect(message.contains("didn't answer in time"))
        await dialed.value
        #expect(hostEnd.closedWith == nil)
    }

    @Test func theSheetsCloseOrACancelEndsAPairingsWait() async throws {
        let (closing, _) = silentHost(DeviceDialing.Timing())
        let closed = Task { await closing.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .pair)) }
        let (sheet, _) = try await handed()
        sheet.close()
        await closed.value

        let (cancelling, _) = silentHost(DeviceDialing.Timing())
        let cancelled = Task {
            await cancelling.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .pair))
        }
        _ = try await handed(2)
        cancelled.cancel()
        await cancelled.value

        // The host showed its nonce and waits for the person there to type the code; the cancel ends it on both Macs.
        trust.update(paired: [], pairingUntil: .now.addingTimeInterval(300))
        let (dialing, served, _) = connect(.pair)
        let dialed = Task { await dialing.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .pair)) }
        let (app, _) = try await handed(3)
        guard case .code = try await Self.next(app, DeviceFrames.progress) else {
            Issue.record("no code")
            return
        }
        try await eventually(timeout: .seconds(10)) { !host.asks.isEmpty }
        dialed.cancel()
        await dialed.value
        guard case .failed = try await Self.next(app, DeviceFrames.progress) else {
            Issue.record("the pairing went on")
            return
        }
        await served.value
        #expect(host.askEnded == [DeviceFingerprint(spki: clientSPKI)] && client.remembered.isEmpty)
    }

    // A cancel ends a dial that waits for a silent host's first message, on a clock that never reaches the wait's end.
    @Test func aCancelEndsTheWaitForTheHostsFirstMessage() async throws {
        let clock = ManualClock()
        let (dialing, _) = silentHost(DeviceDialing.Timing(clock: clock))
        let dialed = Task {
            await dialing.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, name: "Studio", route: .events))
        }
        try await eventually { clock.sleepers == 1 }
        dialed.cancel()
        try await value(of: dialed)
        #expect(clock.now.offset == .zero, "the wait is 10 seconds")
    }

    // MARK: - /v1/events

    @Test func aPairedMacSeesMachinesAndQuestionsAndItsAnswersGoBackByTheMac() async throws {
        trust.update(paired: [laptop], pairingUntil: nil)
        let machine = RemoteMachine(id: VirtualMachineID(), name: "dev", state: .running, system: .linux)
        let requests = FakeRemoteDeviceHelper(paired: [laptop], machines: [machine])
        let (dialing, served, _) = connect(.events, host: requests)
        let dialed = Task {
            await dialing.dial(
                RemoteDial(address: "studio.local", pin: DeviceFingerprint(spki: hostSPKI), mac: nil, route: .events))
        }
        let (app, outcome) = try await handed()
        #expect(outcome == .connected(session: nil))
        func event() async throws -> DeviceEvent {
            try DeviceFrames.event(try #require(await app.reader.next()))
        }
        // The host has no question: it caught up before the first machines.
        #expect(try await event() == .opened(host: "Studio"))
        #expect(try await event() == .caughtUp)
        #expect(try await event() == .machines([machine]))
        #expect(requests.connections.map(\.2) == [true])

        // The host's reads of its machines and questions are no one's activity; the Mac's answer is the person's.
        try await Task.sleep(for: .milliseconds(150))
        #expect(acted.value == 0)
        let id = ApprovalID()
        _ = await app.send(DeviceFrames.encode(DeviceEventRequest.answer(id, .deny)))
        #expect(try await event() == .answered(id, failure: nil))
        #expect(requests.answers.map(\.0) == [id] && requests.answers.map(\.2) == [laptop.id])
        #expect(acted.value == 1)

        // Take Control from the Mac's window is the Mac's request, answered for that machine and change.
        _ = await app.send(DeviceFrames.encode(DeviceEventRequest.control(machine: "dev", change: .pause)))
        #expect(try await event() == .controlled(machine: "dev", change: .pause, failure: nil))
        #expect(requests.controls.map(\.0) == [.pause] && requests.controls.map(\.2) == [laptop.id])

        // Unpaired on the host: its events end.
        trust.update(paired: [], pairingUntil: nil)
        await served.value
        app.close()
        await dialed.value
        #expect(requests.connections.map(\.2) == [true, false])
    }

    // A Sign In waits up to 3 minutes for the login screen: the Mac's controls and answers go on meanwhile, and a
    // repeat of it runs no second one, since the Mac takes the one answer for both.
    @Test func aSignInUnderWayHoldsNoOtherRequestOfTheMac() async throws {
        trust.update(paired: [laptop], pairingUntil: nil)
        let requests = FakeRemoteDeviceHelper(paired: [laptop])
        requests.holdSignIns()
        let (dialing, served, _) = connect(.events, host: requests)
        let dialed = Task {
            await dialing.dial(
                RemoteDial(address: "studio.local", pin: DeviceFingerprint(spki: hostSPKI), mac: nil, route: .events))
        }
        let (app, _) = try await handed()
        func event() async throws -> DeviceEvent {
            while true {
                let event = try DeviceFrames.event(try #require(await app.reader.next()))
                if case .machines = event { continue }
                return event
            }
        }
        #expect(try await event() == .opened(host: "Studio"))
        #expect(try await event() == .caughtUp)

        let signIn = DeviceFrames.encode(DeviceEventRequest.signIn(machine: "win", assumingLocked: false))
        _ = await app.send(signIn)
        _ = await app.send(signIn)
        _ = await app.send(DeviceFrames.encode(DeviceEventRequest.control(machine: "win", change: .pause)))
        #expect(try await event() == .controlled(machine: "win", change: .pause, failure: nil))
        let id = ApprovalID()
        _ = await app.send(DeviceFrames.encode(DeviceEventRequest.answer(id, .deny)))
        #expect(try await event() == .answered(id, failure: nil))
        try await eventually(timeout: .seconds(10)) { requests.signIns.count == 1 }

        requests.releaseSignIns()
        #expect(try await event() == .signedIn(machine: "win", status: .verified, failure: nil))
        _ = await app.send(DeviceFrames.encode(DeviceEventRequest.control(machine: "win", change: .resume)))
        #expect(try await event() == .controlled(machine: "win", change: .resume, failure: nil))
        #expect(requests.signIns.count == 1 && requests.controls.map(\.0) == [.pause, .resume])

        trust.update(paired: [], pairingUntil: nil)
        await served.value
        app.close()
        await dialed.value
    }

    // ADR-0077 point 10, ADR-0151 point 1.
    @Test func aPairedMacsWindowEndsAndUndoesTheSessionAndChangesThePower() async throws {
        trust.update(paired: [laptop], pairingUntil: nil)
        let requests = FakeRemoteDeviceHelper(paired: [laptop])
        let confirmed = RemoteSessionUndo(
            snapshot: UUID(), createdAt: Date(timeIntervalSince1970: 2_000_000_000), agent: "claude-code",
            savedFirst: .disk(runningWorkIsLost: true))
        requests.setSessionUndo(confirmed, of: "win")
        let (dialing, served, _) = connect(.events, host: requests)
        let dialed = Task {
            await dialing.dial(
                RemoteDial(address: "studio.local", pin: DeviceFingerprint(spki: hostSPKI), mac: nil, route: .events))
        }
        let (app, _) = try await handed()
        func event() async throws -> DeviceEvent {
            while true {
                let event = try DeviceFrames.event(try #require(await app.reader.next()))
                if case .machines = event { continue }
                return event
            }
        }
        #expect(try await event() == .opened(host: "Studio"))
        #expect(try await event() == .caughtUp)

        _ = await app.send(DeviceFrames.encode(DeviceEventRequest.control(machine: "win", change: .end)))
        #expect(try await event() == .controlled(machine: "win", change: .end, failure: nil))
        #expect(requests.controls.map(\.0) == [.end] && requests.controls.map(\.2) == [laptop.id])

        _ = await app.send(DeviceFrames.encode(DeviceEventRequest.sessionUndo(machine: "win")))
        #expect(try await event() == .sessionUndo(machine: "win", undo: confirmed, failure: nil))
        let newer = RemoteSessionUndo(
            snapshot: UUID(), createdAt: Date(timeIntervalSince1970: 2_000_000_600), agent: "codex", savedFirst: nil)
        requests.setSessionUndo(newer, of: "win")
        _ = await app.send(
            DeviceFrames.encode(DeviceEventRequest.undoAgentSession(machine: "win", expecting: confirmed.snapshot)))
        guard case .undone("win", confirmed.snapshot, let refusal?) = try await event() else {
            Issue.record("an undo of a snapshot no longer the latest went through")
            return
        }
        #expect(refusal.code == ServiceError.EncodedCase.sessionSnapshotChanged.rawValue)
        _ = await app.send(
            DeviceFrames.encode(DeviceEventRequest.undoAgentSession(machine: "win", expecting: newer.snapshot)))
        #expect(try await event() == .undone(machine: "win", snapshot: newer.snapshot, failure: nil))
        #expect(requests.undos.map(\.1) == [confirmed.snapshot, newer.snapshot])
        #expect(requests.undos.allSatisfy { $0.0 == "win" && $0.2 == laptop.id })

        for action in RemoteMachinePower.allCases {
            _ = await app.send(DeviceFrames.encode(DeviceEventRequest.power(machine: "win", action: action)))
            #expect(try await event() == .powered(machine: "win", action: action, failure: nil))
        }
        #expect(requests.powers.map(\.0) == RemoteMachinePower.allCases)
        #expect(requests.powers.allSatisfy { $0.1 == "win" && $0.2 == laptop.id })

        trust.update(paired: [], pairingUntil: nil)
        await served.value
        app.close()
        await dialed.value
    }

    // One Sign In and one control a machine at a time, 16 in all; another change of a control under way is refused.
    @Test func aMacsRequestsUnderWayAreOneAMachineAndKind() {
        let underWay = EventRequestsUnderWay()
        #expect(underWay.admit(.signIn("win")) == .runs)
        #expect(underWay.admit(.signIn("win")) == .answeredWithTheOneUnderWay)
        #expect(underWay.admit(.control("win", .pause)) == .runs)
        #expect(underWay.admit(.control("win", .pause)) == .answeredWithTheOneUnderWay)
        guard case .refused = underWay.admit(.control("win", .resume)) else {
            Issue.record("two changes of one machine's control at once")
            return
        }
        underWay.end(.control("win", .pause))
        #expect(underWay.admit(.control("win", .resume)) == .runs)
        let snapshot = UUID()
        #expect(underWay.admit(.undo("win", snapshot)) == .runs)
        guard case .refused = underWay.admit(.undo("win", UUID())) else {
            Issue.record("two undos of one machine at once")
            return
        }
        underWay.end(.undo("win", snapshot))
        #expect(underWay.admit(.power("win", .shutDown)) == .runs)
        guard case .refused = underWay.admit(.power("win", .start)) else {
            Issue.record("a start while a shutdown runs")
            return
        }
        underWay.end(.power("win", .shutDown))

        for number in 0..<(EventRequestsUnderWay.most - 2) {
            #expect(underWay.admit(.signIn("dev-\(number)")) == .runs)
        }
        guard case .refused = underWay.admit(.signIn("one more")) else {
            Issue.record("more than \(EventRequestsUnderWay.most) under way")
            return
        }
    }

    @Test func everyChangeReachesThePairedMacInEventsOfBoundedSize() async throws {
        trust.update(paired: [laptop], pairingUntil: nil)
        let requests = FakeRemoteDeviceHelper(paired: [laptop])
        let count = DeviceProtocol.maximumQuestions * 2 + 10
        let changes = (1...count).map { sequence in
            ApprovalRequest(
                sequence: UInt64(sequence), client: AgentClient(key: "k", kind: .team, name: "claude-code"),
                session: .process(MachineOwner(processIdentifier: 5, startedAt: Date(timeIntervalSince1970: 1))),
                subject: .useAgain(machine: VirtualMachineID(), name: "dev"), createdAt: .now,
                state: sequence == 1 ? .pending : .denied)
        }
        requests.ask(changes.shuffled())
        let (dialing, served, _) = connect(.events, host: requests)
        let dialed = Task {
            await dialing.dial(
                RemoteDial(address: "studio.local", pin: DeviceFingerprint(spki: hostSPKI), mac: nil, route: .events))
        }
        let (app, _) = try await handed()
        var events: [[ApprovalRequest]] = []
        while events.joined().count < count {
            if case .questions(let batch) = try DeviceFrames.event(try #require(await app.reader.next())) {
                events.append(batch)
            }
        }
        #expect(try DeviceFrames.event(try #require(await app.reader.next())) == .caughtUp)
        #expect(events.count == 3 && events.allSatisfy { $0.count <= DeviceProtocol.maximumQuestions })
        #expect(events.joined().map(\.sequence) == (1...count).map(UInt64.init))
        #expect(events.first?.first?.id == changes[0].id && events.first?.first?.state == .pending)
        try await eventually(timeout: .seconds(10)) { requests.cursors.count >= 2 }
        #expect(requests.cursors.first == .some(nil))
        #expect(requests.cursors.dropFirst().allSatisfy { $0 == UInt64(count) })

        trust.update(paired: [], pairingUntil: nil)
        await served.value
        app.close()
        await dialed.value
    }

    @Test func anUnpairedMacGetsNoEvents() async throws {
        let (dialing, served, _) = connect(.events)
        await dialing.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, name: "Studio", route: .events))
        await served.value
        guard case .failed(let refusal) = client.dialed.first?.outcome else {
            Issue.record("an unpaired Mac connected")
            return
        }
        #expect(refusal.code == "deviceNotAllowed" && host.connections.isEmpty)
    }

    // MARK: - /v1/mcp

    static func line(_ id: Int, _ method: String) -> Data {
        Data(#"{"id":\#(id),"jsonrpc":"2.0","method":"\#(method)","params":{}}"#.utf8)
    }

    @Test func aCommandsLinesReachItsSessionOnTheHostAndItsAnswersComeBack() async throws {
        trust.update(paired: [laptop], pairingUntil: nil)
        try await opener.machine()
        let hosting = sessions()
        let (dialing, served, _) = connect(.mcp, sessions: hosting)
        let hello = DeviceMCPHello(
            client: AgentClient(key: "cdhash:ab", kind: .adHoc, name: "agent"), profile: .readOnly)
        let dialed = Task {
            await dialing.dial(
                RemoteDial(
                    address: "studio.local", pin: DeviceFingerprint(spki: hostSPKI), mac: nil, route: .mcp(hello)))
        }
        let (app, outcome) = try await handed()
        guard case .connected(let session?) = outcome else {
            Issue.record("no session")
            return
        }
        #expect(opener.opened.map(\.session.id) == [session])
        #expect(opener.opened.first?.hello.era == .stdio && opener.opened.first?.session.profile == .readOnly)

        let initialize = Data(
            #"{"id":1,"jsonrpc":"2.0","method":"initialize","params":{"capabilities":{},"clientInfo":{"name":"t","version":"1"},"protocolVersion":"2025-06-18"}}"#
                .utf8)
        _ = await app.send(initialize)
        let answered = try await Self.next(app) { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        #expect(answered?["id"] as? Int == 1 && answered?["result"] != nil)

        // The agent's input ends: the host's session ends with it, as an `osmates mcp` process's does.
        app.finishWriting()
        await served.value
        await dialed.value
        try await eventually(timeout: .seconds(10)) { opener.ended == [session] }
        #expect(await hosting.count == 0)
    }

    @Test func aCutConnectionLeavesTheSessionForTheCommandToTakeBack() async throws {
        trust.update(paired: [laptop], pairingUntil: nil)
        let hosting = sessions()
        let hello = DeviceMCPHello(client: AgentClient(key: "cdhash:ab", kind: .adHoc, name: "agent"), profile: .full)
        let (dialing, served, cut) = connect(.mcp, sessions: hosting)
        let dialed = Task {
            await dialing.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .mcp(hello)))
        }
        let (_, outcome) = try await handed()
        guard case .connected(let session?) = outcome else {
            Issue.record("no session")
            return
        }
        cut()
        await served.value
        await dialed.value
        #expect(await hosting.count == 1 && opener.ended.isEmpty, "kept 2 minutes")

        var again = hello
        again.resuming = session
        let (retry, back, _) = connect(.mcp, sessions: hosting)
        let redialed = Task {
            await retry.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .mcp(again)))
        }
        try await eventually(timeout: .seconds(10)) { client.dialed.count == 2 }
        #expect(client.dialed.last?.outcome == .connected(session: session))
        client.dialed.last?.socket.map { LineSocket($0, limit: 1024) }?.close()
        await back.value
        await redialed.value
        #expect(opener.opened.count == 1, "taken back, not opened again")
    }

    @Test func aDialingHelperThatGoesLeavesTheHostsSessionForTheCommand() async throws {
        trust.update(paired: [laptop], pairingUntil: nil)
        let hosting = sessions()
        let hello = DeviceMCPHello(client: AgentClient(key: "cdhash:ab", kind: .adHoc, name: "agent"), profile: .full)
        let (dialing, served, _) = connect(.mcp, sessions: hosting)
        let dialed = Task {
            await dialing.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .mcp(hello)))
        }
        let (app, outcome) = try await handed()
        guard case .connected(let session?) = outcome else {
            Issue.record("no session")
            return
        }
        _ = await app.send(DeviceListenerTests.initialize)
        let initialized = try await Self.next(app) { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        #expect(initialized?["id"] as? Int == 1 && initialized?["result"] != nil)

        dialed.cancel()
        await dialed.value
        await served.value
        #expect(await app.reader.next() == nil, "the command's socket ends with the helper")
        #expect(await hosting.count == 1 && opener.ended.isEmpty, "the session and its lease stay on the host")

        var again = hello
        again.resuming = session
        let (retry, back, _) = connect(.mcp, sessions: hosting)
        let redialed = Task {
            await retry.dial(RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .mcp(again)))
        }
        let (resumed, resumedOutcome) = try await handed(2)
        #expect(resumedOutcome == .connected(session: session))
        // Without its initialize the server would ask for a protocol version.
        _ = await resumed.send(Self.line(2, "tools/list"))
        let listed = try await Self.next(resumed) { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        #expect(listed?["id"] as? Int == 2 && listed?["result"] != nil, "\(String(describing: listed))")
        #expect(opener.opened.count == 1 && opener.ended.isEmpty, "taken back, not opened again")

        resumed.finishWriting()
        await back.value
        await redialed.value
        try await eventually(timeout: .seconds(10)) { opener.ended == [session] }
    }

    // The other Mac's helper passes on only whole lines of JSON; a frame that isn't ends the connection.
    @Test func framesThatAreNotOneLineOfJSONStopAtTheHelper() async throws {
        #expect(DeviceFrames.isMCPLine(Self.line(1, "tools/list")))
        for refused in [
            Data(), Data("{\"a\":1}\n{}".utf8), Data("not json".utf8), Data([0xC3, 0x28]),
            Data("{\"a\":1}\r".utf8),
        ] {
            #expect(!DeviceFrames.isMCPLine(refused), "\(String(decoding: refused, as: UTF8.self))")
        }
    }
}
