import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesXPC

// Never a code or a nonce (ADR-0151 point 11, ADR-0098 points 2 and 3).
@Suite(.timeLimit(.minutes(1))) struct RemoteDeviceAuditTests {
    static let laptop = PairedMac(
        id: RemoteDeviceID("mac-0123456789ab")!, name: "Laptop",
        fingerprint: DeviceFingerprint(spki: Data("laptop".utf8)),
        pairedAt: Date(timeIntervalSince1970: 0))
    static let phone = Passkey(
        id: RemoteDeviceID("key-0123456789ab")!, name: "iPhone", site: TailnetName("studio.tail1234.ts.net")!,
        credential: Data(repeating: 7, count: 16), publicKey: Data("phone".utf8),
        addedAt: Date(timeIntervalSince1970: 0))
    let processes = FakeProcessMonitor()
    let files = FakeHostFileSystem()
    let recorder = FakeAuditRecorder()
    let access: AgentAccess
    let supervisor: VirtualMachineSupervisor
    let queue: JobQueue
    let remote: RemoteSessions
    let views = FakeRemoteViewHosting()

    init() {
        let library = MachineLibrary.fake(store: FakeMachineStore())
        access = AgentAccess(
            store: FakePermissionStore(), identities: FakeCodeIdentity(), processes: processes,
            presenter: FakeApprovalPresenter(), files: files, library: library,
            commandLineIdentifier: FakeCodeIdentity.commandLineIdentifier)
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: processes, access: access, processIdentifier: 1, version: "1")
        self.supervisor = supervisor
        queue = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: files)
        remote = RemoteSessions(
            store: FakeRemoteStore(
                settings: RemoteSettings(network: true, tailnet: true),
                devices: RemoteDeviceBook(paired: [Self.laptop], passkeys: [Self.phone])),
            access: access, launcher: FakeRemoteHelperLauncher(),
            sessionEnded: { await supervisor.agentSessionEnded($0) })
    }

    func router() -> Router {
        let (access, supervisor, queue, files, remote) = (access, supervisor, queue, files, remote)
        let router = Router(
            person: DaemonListener.Services(
                service: supervisor, jobs: queue, access: PersonAccess(access, machines: supervisor),
                sessions: supervisor),
            coordinator: supervisor,
            openAgentSession: { _ in throw ServiceError.invalidInput("no process opens a session here") },
            networkObject: { _ in nil }, build: MessageEnvelope.testBuild, host: FakeUpdateHost(),
            restart: Restart(exit: {}), audit: recorder,
            remote: DaemonListener.Remote(
                service: remote, helper: remote, devices: remote, deviceHelper: remote,
                pairedReference: { try await remote.pairedReference($0) },
                connect: { request, client in try await remote.connect(request, client: client) },
                clientAbove: { _ in nil },
                open: { hello in
                    let (session, info, attachment) = try await remote.open(hello)
                    let gate = AgentGate(
                        session: session, supervisor: supervisor, queue: queue, access: access, files: files)
                    return (
                        DaemonListener.Services(
                            service: gate, jobs: gate, access: gate, sessions: gate, session: session),
                        info, { await remote.attachmentEnded(attachment) }
                    )
                },
                helperConnected: { await remote.helperConnected() }, helperEnded: { await remote.helperEnded() },
                views: views))
        access.whenSessionEnds { await router.agentSessionEnded($0) }
        return router
    }

    func send(_ request: DaemonRequest, from peer: Peer, router: Router) async -> DaemonReply {
        await router.respond(to: .success((request, nil)), from: peer, isFirst: peer.receive()).0
    }

    var sessions: [(AuditActor, Bool, [String: AuditValue])] {
        recorder.entries.compactMap { entry in
            if case .session(let actor, let opened, let detail) = entry { (actor, opened, detail) } else { nil }
        }
    }

    @Test func sessionRecordsCarryTransportConnectionAndAddress() async throws {
        let router = router()
        let hello = RemoteAgentHello(
            credential: .device(
                Self.laptop.id,
                DeviceMCPHello(
                    client: AgentClient(key: "cdhash:ab", kind: .adHoc, name: "agent"), profile: .operator)),
            era: .stdio, address: "192.168.1.20:52160")
        let opened = await send(
            .openRemoteAgentSession(hello), from: Peer(role: .remote, sessions: supervisor), router: router)
        guard case .remoteAgentSession(let info) = opened else {
            Issue.record("\(opened)")
            return
        }
        let record = try #require(sessions.first)
        #expect(record.0.session == AgentSessionID.remote(info.id).description && record.0.client == "agent on Laptop")
        #expect(record.2["transport"] == "device" && record.2["listener"] == "device" && record.2["era"] == "stdio")
        #expect(record.2["mac"] == "mac-0123456789ab" && record.2["macName"] == "Laptop")
        #expect(record.2["fingerprint"] == AuditValue(Self.laptop.fingerprint.hex))
        #expect(record.2["address"] == "192.168.1.20:52160" && record.2["profile"] == "operator")
    }

    @Test func eachConnectionsStartAndEndAreTheMacs() async throws {
        let router = router()
        let helper = Peer(role: .remote, sessions: supervisor)
        for opened in [true, false] {
            _ = await send(
                .deviceConnection(Self.laptop.id, route: .events, address: "192.168.1.20:5", opened: opened),
                from: helper, router: router)
        }
        #expect(
            sessions.map(\.0) == [AuditActor(device: Self.laptop.reference), AuditActor(device: Self.laptop.reference)])
        #expect(sessions.map(\.1) == [true, false])
        #expect(sessions.first?.2 == ["route": "/v1/events", "address": "192.168.1.20:5"])
        #expect(sessions.first?.0.fingerprint == Self.laptop.fingerprint.hex)
    }

    // The person unpaired the Mac while it was connected: its connection's end is still recorded, once, by the Mac.
    @Test func aConnectionThatAnUnpairingClosedEndsInTheTrail() async throws {
        let router = router()
        let helper = Peer(role: .remote, sessions: supervisor)
        _ = await send(
            .deviceConnection(Self.laptop.id, route: .mcp, address: "192.168.1.20:5", opened: true), from: helper,
            router: router)
        _ = try await remote.unpairDevice("Laptop")
        for _ in 0..<2 {
            _ = await send(
                .deviceConnection(Self.laptop.id, route: .mcp, address: "192.168.1.20:5", opened: false), from: helper,
                router: router)
        }
        #expect(sessions.map(\.1) == [true, false])
        #expect(
            sessions.map(\.0) == [AuditActor(device: Self.laptop.reference), AuditActor(device: Self.laptop.reference)])
    }

    // A paired Mac answers as the person within limits; what it may not ask is refused, by the Mac.
    @Test func devicesChangesAreRecordedByDevice() async throws {
        let router = router()
        let helper = Peer(role: .remote, sessions: supervisor)
        let answered = await send(
            .asDevice(Self.laptop.id, .answerApproval(ApprovalID(), .deny)), from: helper, router: router)
        if case .failure(let error) = answered {
            #expect(error.encodedCase != .deviceNotAllowed)
        }
        let call = try #require(recorder.calls.last)
        #expect(call.call.op == "answerApproval" && call.by == AuditActor(device: Self.laptop.reference))

        let listed = await send(
            .asDevice(Self.laptop.id, .library(includingSpace: false)), from: helper, router: router)
        guard case .library = listed else {
            Issue.record("\(listed)")
            return
        }
        #expect(recorder.calls.count == 1, "a read of the library is not recorded")

        for refused in [
            DaemonRequest.deleteMachine(named: "dev"),
            .grant(GrantRequest(client: "c", target: .newMachines, scopes: [.observe], duration: .day)),
            .unpairDevice("Laptop"), .asDevice(Self.laptop.id, .library(includingSpace: false)),
            .stop(VirtualMachineID(), force: true, workspace: .take, discardingMemory: false),
            .stop(VirtualMachineID(), force: false, workspace: .take, discardingMemory: true),
            .stop(VirtualMachineID(), force: false, workspace: .discard, discardingMemory: false),
            .restartMachine(named: "dev"), .pause(VirtualMachineID()), .info(machine: "dev", includingSpace: false),
            .remoteViewers(after: nil, wait: .zero),
        ] {
            guard
                case .failure(.deviceNotAllowed) = await send(
                    .asDevice(Self.laptop.id, refused), from: helper, router: router)
            else {
                Issue.record("a paired Mac asked for \(refused.caseName)")
                continue
            }
        }
        let stranger = await send(
            .asDevice(RemoteDeviceID(), .library(includingSpace: false)), from: helper, router: router)
        guard case .failure(.deviceNotAllowed) = stranger else {
            Issue.record("\(stranger)")
            return
        }
        let app = await send(
            .asDevice(Self.laptop.id, .library(includingSpace: false)), from: Peer(role: .app, sessions: supervisor),
            router: router)
        guard case .failure = app else {
            Issue.record("the app spoke as a paired Mac")
            return
        }
    }

    // A view and a Sign In are the paired Mac's own in the trail; the view's socket rides as the reply's attachment, and
    // only the helper asks for a view, as the Mac it names (ADR-0174).
    @Test func aPairedMacsViewAndSignInAreRecordedByTheMac() async throws {
        let router = router()
        let helper = Peer(role: .remote, sessions: supervisor)
        let (opened, attachment) = await router.respond(
            to: .success((.asDevice(Self.laptop.id, .openRemoteView(machine: "dev")), nil)), from: helper,
            isFirst: helper.receive())
        guard case .remoteView(let view) = opened else {
            Issue.record("\(opened)")
            return
        }
        #expect(attachment != nil, "the worker's socket")
        #expect(views.opened.map(\.0) == ["dev"] && views.opened.map(\.1) == [Self.laptop.reference])
        let call = try #require(recorder.calls.last)
        #expect(call.call.op == "openRemoteView" && call.by == AuditActor(device: Self.laptop.reference))
        #expect(call.call.machine == AuditMachine(name: "dev"))
        #expect(
            recorder.entries.contains { entry in
                if case .result(_, _, let detail) = entry {
                    detail["view"] == AuditValue(view.view.uuidString)
                } else {
                    false
                }
            })

        views.refuse(with: .remoteViewUnavailable(machine: "dev", reason: .tooManyViews))
        let refused = await send(
            .asDevice(Self.laptop.id, .openRemoteView(machine: "dev")), from: helper, router: router)
        guard case .failure(.remoteViewUnavailable("dev", .tooManyViews)) = refused else {
            Issue.record("\(refused)")
            return
        }

        _ = await send(
            .asDevice(Self.laptop.id, .signIn(machine: "dev", assumingLocked: false)), from: helper, router: router)
        let signIn = try #require(recorder.calls.last)
        #expect(signIn.call.op == "signIn" && signIn.by == AuditActor(device: Self.laptop.reference))
        #expect(!signIn.call.keepsErrorText)

        _ = await send(.asDevice(Self.laptop.id, .personControl(.pause, machine: "dev")), from: helper, router: router)
        let control = try #require(recorder.calls.last)
        #expect(control.call.op == "personControl" && control.by == AuditActor(device: Self.laptop.reference))
        #expect(control.call.machine == AuditMachine(name: "dev"))

        for (request, peer) in [
            (DaemonRequest.openRemoteView(machine: "dev"), Peer(role: .app, sessions: supervisor)),
            (.openRemoteView(machine: "dev"), Peer(role: .remote, sessions: supervisor)),
            (
                .remoteViewEnded(UUID(), .closed, worker: 7, machine: VirtualMachineID()),
                Peer(role: .app, sessions: supervisor)
            ),
        ] {
            guard case .failure = await send(request, from: peer, router: router) else {
                Issue.record("\(request.caseName) from \(peer.role)")
                continue
            }
        }
    }

    // ADR-0151 point 1, ADR-0174.
    @Test func aDevicesSessionAndPowerAreRecordedByTheDevice() async throws {
        let router = router()
        let helper = Peer(role: .remote, sessions: supervisor)
        let id = VirtualMachineID()
        let asked: [(DaemonRequest, String)] = [
            (.personControl(.pause, machine: "dev"), "personControl"),
            (.personControl(.end, machine: "dev"), "personControl"),
            (.undoAgentSession(machine: "dev", expecting: UUID()), "undoAgentSession"),
            (.startMachine(named: "dev", options: StartOptions(opensWindow: true, queue: true)), "startMachine"),
            (.stop(id, force: false, workspace: .take, discardingMemory: false), "stop"),
            (.suspendMachine(named: "dev"), "suspendMachine"),
            (.signIn(machine: "dev", assumingLocked: false), "signIn"),
        ]
        for device in [Self.laptop.reference, Self.phone.reference] {
            for (request, op) in asked {
                let reply = await send(.asDevice(device.id, request), from: helper, router: router)
                if case .failure(let error) = reply {
                    #expect(error.encodedCase != .deviceNotAllowed, "\(device.name) \(op): \(error)")
                }
                let call = try #require(recorder.calls.last)
                #expect(call.call.op == op && call.by == AuditActor(device: device), "\(device.name) \(op)")
            }
            let start = try #require(
                recorder.calls.last { $0.call.op == "startMachine" && $0.by == AuditActor(device: device) })
            #expect(start.call.detail["window"] == AuditValue(false), "a device's Start opens no window here")
            #expect(start.call.detail["network"] == AuditValue(true))

            let recorded = recorder.calls.count
            let read = await send(.asDevice(device.id, .sessionUndo(machine: "dev")), from: helper, router: router)
            guard case .failure(.noSuchMachine) = read else {
                Issue.record("\(device.name): \(read)")
                return
            }
            #expect(recorder.calls.count == recorded, "a read of what Undo returns to is not recorded")
        }
        guard
            case .failure = await send(
                .sessionUndo(machine: "dev"), from: Peer(role: .app, sessions: supervisor), router: router)
        else {
            Issue.record("the app asked for a device's read")
            return
        }
    }

    // A forced or discarding stop, one leaving the workspace, a restart or a pause reaches no machine and no trail.
    @Test func aDeviceOnlyShutsAMachineDown() async throws {
        let router = router()
        let helper = Peer(role: .remote, sessions: supervisor)
        let id = VirtualMachineID()
        let refused: [DaemonRequest] = [
            .stop(id, force: true, workspace: .take, discardingMemory: false),
            .stop(id, force: false, workspace: .take, discardingMemory: true),
            .stop(id, force: false, workspace: .discard, discardingMemory: false),
            .restartMachine(named: "dev"), .pause(VirtualMachineID()), .deleteMachine(named: "dev"),
        ]
        for device in [Self.laptop.id, Self.phone.id] {
            for request in refused {
                guard
                    case .failure(.deviceNotAllowed(let reason)) = await send(
                        .asDevice(device, request), from: helper, router: router)
                else {
                    Issue.record("\(device) asked for \(request.caseName)")
                    continue
                }
                #expect(reason.hasPrefix(device.isPasskey ? "a browser " : "a paired Mac "), "\(reason)")
            }
        }
        #expect(recorder.calls.isEmpty, "a refused device's request reaches no machine")
    }

    // A browser's view is the same request as the passkey's, recorded by it.
    @Test func aPasskeysViewIsRecordedByThePasskey() async throws {
        let router = router()
        let helper = Peer(role: .remote, sessions: supervisor)
        let (opened, attachment) = await router.respond(
            to: .success((.asDevice(Self.phone.id, .openRemoteView(machine: "dev")), nil)), from: helper,
            isFirst: helper.receive())
        guard case .remoteView = opened else {
            Issue.record("\(opened)")
            return
        }
        #expect(attachment != nil, "the worker's socket")
        #expect(views.opened.map(\.1) == [Self.phone.reference])
        let call = try #require(recorder.calls.last)
        #expect(call.call.op == "openRemoteView" && call.by == AuditActor(device: Self.phone.reference))
    }

    @Test func noTokenNonceCodeCookieOrChallengeInTheTrail() async throws {
        let router = router()
        let person = Peer(role: .app, sessions: supervisor)
        _ = await send(.openPairingWindow, from: person, router: router)
        let fingerprint = DeviceFingerprint(spki: Data("desk".utf8))
        let helper = Peer(role: .remote, sessions: supervisor)
        let asking = Task {
            await send(
                .askPairing(PairingAsk(name: "Desk", fingerprint: fingerprint, code: "042917")), from: helper,
                router: router)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while (try? await remote.pairingStatus(after: nil, waiting: .zero).askingName) != "Desk",
            ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = await send(.typePairingCode("042918"), from: person, router: router)
        let paired = await send(.typePairingCode("042917"), from: person, router: router)
        guard case .pairingTyped(.paired(let mac)) = paired else {
            Issue.record("\(paired)")
            return
        }
        _ = await asking.value
        let text = String(describing: recorder.entries)
        #expect(!text.contains("042917") && !text.contains("042918"))
        #expect(recorder.calls.map(\.call.op) == ["openPairingWindow", "typePairingCode", "typePairingCode"])
        #expect(recorder.calls.allSatisfy { $0.call.detail.isEmpty })
        let results = recorder.entries.compactMap { entry in
            if case .result(_, _, let detail) = entry { detail } else { nil }
        }
        #expect(
            results.last == [
                "mac": AuditValue(mac.id.rawValue), "name": "Desk", "fingerprint": AuditValue(fingerprint.hex),
            ])
        #expect(results.dropLast().last == ["triesLeft": 4])

        _ = await send(.unpairDevice("Desk"), from: person, router: router)
        #expect(recorder.calls.last?.call.detail == ["mac": "Desk"])
        #expect(
            recorder.entries.compactMap { entry -> [String: AuditValue]? in
                if case .result(_, _, let detail) = entry { detail } else { nil }
            }.last?["fingerprint"] == AuditValue(fingerprint.hex))
    }
}
