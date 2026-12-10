import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesXPC

// Each program reaches osmatesd on a Mach service of its own, and osmatesd serves each request by who sent it
// (ADR-0077 point 1).
@Suite(.timeLimit(.minutes(1))) struct PeerRoleTests {
    let store = FakeMachineStore()
    let processes = FakeProcessMonitor()
    let identities = FakeCodeIdentity()
    let files = FakeHostFileSystem()
    let library: MachineLibrary
    let access: AgentAccess
    let supervisor: VirtualMachineSupervisor
    let queue: JobQueue

    init() {
        library = .fake(store: store)
        access = AgentAccess(
            store: FakePermissionStore(), identities: identities, processes: processes,
            presenter: FakeApprovalPresenter(), files: files, library: library,
            commandLineIdentifier: FakeCodeIdentity.commandLineIdentifier)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: processes,
            access: access, processIdentifier: 1, version: "1")
        queue = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: files)
    }

    let host = FakeUpdateHost()

    var router: Router {
        let (access, supervisor, queue, files, host) = (access, supervisor, queue, files, host)
        return Router(
            person: DaemonListener.Services(
                service: supervisor, jobs: queue, access: PersonAccess(access, machines: supervisor),
                sessions: supervisor),
            coordinator: supervisor,
            openAgentSession: { hello in
                let session = try await access.openSession(hello).session
                let gate = AgentGate(
                    session: session, supervisor: supervisor, queue: queue, access: access, files: files)
                return DaemonListener.Services(service: gate, jobs: gate, access: gate, sessions: gate)
            },
            networkObject: { _ in nil }, build: MessageEnvelope.testBuild, host: host, restart: Restart(exit: {}))
    }

    func peer(_ role: PeerRole) -> Peer {
        Peer(role: role, sessions: supervisor)
    }

    func send(_ request: DaemonRequest, from peer: Peer) async -> DaemonReply {
        await router.respond(to: .success((request, nil)), from: peer, isFirst: peer.receive()).0
    }

    static let claude = FakeCodeIdentity.team(
        "/usr/local/bin/claude", identifier: "com.anthropic.claude-code", team: "Q6L2SF6YDW",
        organization: "Anthropic PBC")

    // `osmates mcp` as process 500, which Claude Code (300) started.
    func agentPeer(profile: AgentProfile = .full) async -> Peer {
        processes.run(300, startedAt: Date(timeIntervalSince1970: 300), parent: 1)
        processes.run(500, startedAt: Date(timeIntervalSince1970: 500), parent: 300)
        if let client = processes.owner(300), let command = processes.owner(500) {
            identities.sign(client, as: Self.claude)
            identities.sign(command, as: FakeCodeIdentity.commandLine)
        }
        let peer = self.peer(.commandLine)
        _ = await send(
            .openAgentSession(
                AgentSessionHello(processIdentifier: 500, kind: .mcp(profile: profile, reportedName: nil))), from: peer)
        return peer
    }

    static func refusal(_ reply: DaemonReply) -> ServiceError? {
        if case .failure(let error) = reply { error } else { nil }
    }

    @Test func workersCheckInReportAndActForThePersonButNeverAnswer() async throws {
        for request: DaemonRequest in [
            .checkIn(VirtualMachineID(), worker: 7),
            .report(WorkerReport(.running, worker: 7), machine: VirtualMachineID()),
            .record(.personTookControl, machine: VirtualMachineID()), .reportProgress(0.5, machine: VirtualMachineID()),
            .reportStep(.installingGuestAgent, worker: 7, machine: VirtualMachineID()),
            .reportSetUp(MacOSLocale.NotSet(timeZone: "Europe/London"), worker: 7, machine: VirtualMachineID()),
            .credentialRoutes(gateway: try #require(IPAddress("fd00::1")), worker: 7, machine: VirtualMachineID()),
            .admitCredentialFlow(
                sourcePort: 1, host: CredentialHost(name: "api.github.com"), worker: 7, machine: VirtualMachineID()),
            .launcherApps(machine: VirtualMachineID(), apps: [], digest: "d"),
            .launcherIcon(machine: VirtualMachineID(), icon: "i", pixels: Data()),
            .openLauncher(machine: VirtualMachineID(), app: "a"),
        ] {
            #expect(request.allowedCallers == [.worker], "\(request)")
        }
        #expect(DaemonRequest.restartMachine(named: "dev").allowedCallers == [.app, .person, .worker])
        #expect(
            DaemonRequest.trustCredentialAuthority(machine: "dev", remove: false).allowedCallers == [.app, .person])
        #expect(DaemonRequest.personControl(.pause, machine: "dev").allowedCallers.contains(.worker))
        #expect(DaemonRequest.undoAgentSession(machine: "dev", expecting: UUID()).allowedCallers.contains(.worker))
        #expect(!DaemonRequest.answerApproval(ApprovalID(), .deny).allowedCallers.contains(.worker))

        let reply = await send(.checkIn(VirtualMachineID(), worker: 7), from: peer(.commandLine))
        #expect(Self.refusal(reply) == .invalidInput("osmatesd does not take checkIn from the person."))
    }

    @Test func onlyTheAppListsAndAnswers() async throws {
        // A paired Mac lists and answers them too, through the helper's asDevice (ADR-0151 point 7).
        #expect(DaemonRequest.approvals(after: nil, wait: .zero).allowedCallers == [.app, .device])
        #expect(DaemonRequest.answerApproval(ApprovalID(), .deny).allowedCallers == [.app, .device])

        let fromApp = await send(.approvals(after: nil, wait: .zero), from: peer(.app))
        guard case .approvals = fromApp else {
            Issue.record("The app lists the questions.")
            return
        }
        let fromCommandLine = await send(.approvals(after: nil, wait: .zero), from: peer(.commandLine))
        #expect(Self.refusal(fromCommandLine) != nil)
    }

    // ADR-0151 point 7, ADR-0174.
    @Test func aDevicesSetIsItsWindowsAndWhoViewsIsTheApps() {
        let devices = Set(
            DaemonRequestAuditTests.everything.filter { $0.allowedCallers.contains(.device) }.map(\.caseName))
        #expect(
            devices == [
                "library", "approvals", "answerApproval", "openRemoteView", "signIn", "personControl", "sessionUndo",
                "undoAgentSession", "startMachine", "stop", "suspendMachine",
            ])
        #expect(DaemonRequest.sessionUndo(machine: "dev").allowedCallers == [.device])
        let viewers = DaemonRequest.remoteViewers(after: nil, wait: .zero)
        #expect(viewers.allowedCallers == [.app] && viewers.isReadOnly)
    }

    // The approval of a cloud client is the person's on this Mac: the app's alone, never a device's (ADR-0194).
    @Test func onlyTheAppAnswersACloudClient() {
        let consents = DaemonRequest.cloudConsents(after: nil, wait: .zero)
        #expect(consents.allowedCallers == [.app] && consents.isReadOnly)
        let answer = DaemonRequest.answerCloudConsent(CloudConsentID(), allow: true)
        #expect(answer.allowedCallers == [.app] && !answer.isReadOnly)
    }

    // The person's notices are the app's alone, safe to send again, and reach no agent (ADR-0110 point 2).
    @Test func onlyTheAppFollowsNotices() async throws {
        let requests: [DaemonRequest] = [
            .notices(after: nil, wait: .zero, delivering: true), .handleNotice(.room, sequence: 1),
        ]
        for request in requests {
            #expect(request.allowedCallers == [.app], "\(request)")
            #expect(request.isReadOnly, "\(request)")
        }
        var router = router
        router.notices = Notices(source: FakeNoticeSource(), presenter: FakeNoticePresenter())

        let app = peer(.app)
        let fromApp = await router.respond(to: .success((requests[0], nil)), from: app, isFirst: app.receive()).0
        guard case .notices(let page) = fromApp else {
            Issue.record("The app follows the notices: \(fromApp)")
            return
        }
        #expect(page.notices.isEmpty)
        let handled = await router.respond(to: .success((requests[1], nil)), from: app, isFirst: app.receive()).0
        guard case .done = handled else {
            Issue.record("The app handles a notice: \(handled)")
            return
        }
        for request in requests {
            let commandLine = peer(.commandLine)
            let reply = await router.respond(
                to: .success((request, nil)), from: commandLine, isFirst: commandLine.receive()
            ).0
            #expect(Self.refusal(reply) != nil, "\(request)")
            let agent = await agentPeer()
            let refused = await router.respond(to: .success((request, nil)), from: agent, isFirst: agent.receive()).0
            #expect(Self.refusal(refused) != nil, "\(request)")
        }
    }

    // The app, the command line and an agent's session read the edition osmatesd decided, safe to send again; a worker
    // never asks, and an osmatesd that decides none says so (ADR-0164 point 3).
    @Test func theAppThePersonAndAgentsReadTheEdition() async throws {
        #expect(DaemonRequest.edition.allowedCallers == [.app, .person, .agent])
        #expect(DaemonRequest.edition.isReadOnly)
        let undecided = await send(.edition, from: peer(.app))
        #expect(Self.refusal(undecided) == .invalidInput("This osmatesd decides no edition."))

        var router = router
        let source = FakeEditionSource(
            Entitlement(edition: .pro, basis: .account, features: Set(EditionFeature.allCases)))
        router.editions = Editions(source: source, build: EditionBuild(version: "1.0.0", channel: nil, released: nil))
        let agent = await agentPeer()
        for caller in [peer(.app), peer(.commandLine), agent] {
            let reply = await router.respond(to: .success((.edition, nil)), from: caller, isFirst: caller.receive()).0
            guard case .edition(let entitlement) = reply else {
                Issue.record("\(caller.caller) reads no edition: \(reply)")
                continue
            }
            #expect(entitlement.edition == .pro && entitlement.features == EditionFeature.allCases.sorted())
        }
        #expect(source.reads == 3)
        let worker = peer(.worker)
        let refused = await router.respond(to: .success((.edition, nil)), from: worker, isFirst: worker.receive()).0
        #expect(Self.refusal(refused) == .invalidInput("osmatesd does not take edition from the worker."))

        let encoded = try MessageEnvelope.encode(DaemonReply.edition(.free(.account, lapse: .unreadable)))
        guard case .edition(let decoded) = try MessageEnvelope.decode(DaemonReply.self, from: encoded).body else {
            Issue.record("The reply did not cross whole.")
            return
        }
        #expect(decoded == .free(.account, lapse: .unreadable))
    }

    static let accountRequests: [DaemonRequest] = DaemonRequestAuditTests.samples.filter {
        [
            "account", "beginBrowserSignIn", "finishBrowserSignIn", "beginDeviceCode", "deviceCodeOutcome",
            "cancelSignIn", "signOutAccount", "accountMacs", "removeAccountMac", "refreshAccount", "importAccountFile",
            "teamReport",
        ].contains($0.caseName)
    }

    // A wait for a device code only watches, so it is sent again like a read.
    @Test func onlyTheAppAndThePersonReachTheAccount() async throws {
        #expect(Self.accountRequests.count == 12)
        for request in Self.accountRequests {
            let browser = ["beginBrowserSignIn", "finishBrowserSignIn"].contains(request.caseName)
            #expect(request.allowedCallers == (browser ? [.app] : [.app, .person]), "\(request.caseName)")
        }
        #expect(
            Set(Self.accountRequests.filter(\.isReadOnly).map(\.caseName)) == [
                "account", "deviceCodeOutcome", "accountMacs", "teamReport",
            ])

        var router = router
        let account = FakeAccountService()
        router.account = account
        let agent = await agentPeer()
        for request in Self.accountRequests {
            let refused = await router.respond(to: .success((request, nil)), from: agent, isFirst: agent.receive()).0
            guard case .notPermitted(let denial)? = Self.refusal(refused) else {
                Issue.record("An agent's session sent \(request.caseName).")
                continue
            }
            #expect(denial.reason == .personOnly)
            for role in [PeerRole.worker, .remote] {
                let other = peer(role)
                let reply = await router.respond(to: .success((request, nil)), from: other, isFirst: other.receive()).0
                #expect(Self.refusal(reply) != nil, "\(request.caseName) from the \(role)")
            }
        }
        let person = peer(.commandLine)
        let browser = await router.respond(
            to: .success((.beginBrowserSignIn, nil)), from: person, isFirst: person.receive()
        ).0
        #expect(Self.refusal(browser) == .invalidInput("osmatesd does not take beginBrowserSignIn from the person."))
        #expect(account.calls.isEmpty, "no refused request reached the account")
    }

    // An osmatesd without the official app's account says it has none and refuses the rest.
    @Test func aBuildWithoutTheAccountSaysSoAndRefusesTheRest() async throws {
        guard case .account(let status) = await send(.account, from: peer(.app)) else {
            Issue.record("The app reads no account.")
            return
        }
        #expect(status == .notInThisBuild)
        guard case .account(let signedOut) = await send(.signOutAccount(removeThisMac: true), from: peer(.commandLine))
        else {
            Issue.record("A sign-out without an account answers no status.")
            return
        }
        #expect(signedOut == .notInThisBuild)
        for request in [DaemonRequest.accountMacs, .beginDeviceCode, .refreshAccount] {
            #expect(Self.refusal(await send(request, from: peer(.commandLine))) == .accountUnavailable, "\(request)")
        }
    }

    // The report to the team comes from the reporter osmatesd composes; without one, no team shows (ADR-0239).
    @Test func theRouterServesTheReportToTheTeam() async throws {
        guard case .teamReport(let none) = await send(.teamReport, from: peer(.app)) else {
            Issue.record("The app reads no report to the team.")
            return
        }
        #expect(none == .none)
        let reporter = TeamMacReporter(store: FakeTeamMacReportStore())
        try await reporter.answered(TeamMacAnswer(status: .waiting), for: TeamMacReportSamples.team, named: "Acme")
        var router = router
        router.teamReports = reporter
        let person = peer(.commandLine)
        let reply = await router.respond(to: .success((.teamReport, nil)), from: person, isFirst: person.receive()).0
        guard case .teamReport(let view) = reply else {
            Issue.record("The person reads no report to the team.")
            return
        }
        #expect(view.state?.teamName == "Acme" && view.state?.status == .waiting)
    }

    // A code's sign-in is recorded once, by the first wait that sees it.
    @Test func theRouterServesTheAccountAndRecordsItByItsID() async throws {
        let account = FakeAccountService()
        let recorder = FakeAuditRecorder()
        var router = router
        router.account = account
        router.audit = recorder
        func send(_ request: DaemonRequest, from peer: Peer) async -> DaemonReply {
            await router.respond(to: .success((request, nil)), from: peer, isFirst: peer.receive()).0
        }
        let app = peer(.app)
        guard case .accountBrowserSignIn(let browser) = await send(.beginBrowserSignIn, from: app) else {
            Issue.record("The app begins no sign-in.")
            return
        }
        let callback = try #require(URL(string: "com.osmates:/oauth/callback?code=c0d3-7f3a9e&state=s&iss=x"))
        guard
            case .account(let signedIn) = await send(
                .finishBrowserSignIn(flow: browser.flow, callback: callback), from: app)
        else {
            Issue.record("The browser's answer signs in no account.")
            return
        }
        #expect(signedIn == FakeAccountService.signedIn)
        #expect(account.calls.contains(.finishBrowserSignIn(browser.flow, callback: callback)))

        let person = peer(.commandLine)
        guard case .accountDeviceCode(let code) = await send(.beginDeviceCode, from: person) else {
            Issue.record("The person gets no code.")
            return
        }
        guard
            case .accountDeviceCodeOutcome(.waiting) = await send(
                .deviceCodeOutcome(flow: code.flow, wait: .milliseconds(20)), from: person)
        else {
            Issue.record("A code nobody entered signs in.")
            return
        }
        account.settle(code.flow, as: .signedIn(FakeAccountService.signedIn))
        for _ in 0..<2 {
            guard
                case .accountDeviceCodeOutcome(.signedIn) = await send(
                    .deviceCodeOutcome(flow: code.flow, wait: .seconds(5)), from: person)
            else {
                Issue.record("The code's sign-in did not end.")
                return
            }
        }
        guard case .accountMacs(let macs) = await send(.accountMacs, from: person) else {
            Issue.record("The person lists no Macs.")
            return
        }
        #expect(macs == [FakeAccountService.thisMac, FakeAccountService.otherMac])
        guard case .done = await send(.removeAccountMac(FakeAccountService.otherMac.id), from: person) else {
            Issue.record("The person removes no Mac.")
            return
        }
        guard case .account(let signedOut) = await send(.signOutAccount(removeThisMac: false), from: app) else {
            Issue.record("The app signs out of no account.")
            return
        }
        #expect(signedOut.availability == .signedOut)

        let id = AuditValue("acct_01jbvh7pn9e3sv4bzq4rqk4kzh")
        #expect(
            recorder.calls.map(\.call.op) == [
                "finishBrowserSignIn", "beginDeviceCode", "deviceCodeOutcome", "removeAccountMac", "signOutAccount",
            ])
        #expect(
            recorder.calls.map(\.call.detail) == [
                [:], [:], [:], ["mac": AuditValue(FakeAccountService.otherMac.id.rawValue), "account": id],
                ["removeThisMac": false, "account": id],
            ])
        let results = recorder.entries.compactMap { if case .result(_, _, let detail) = $0 { detail } else { nil } }
        #expect(results == [["account": id], [:], ["account": id], [:], [:]])
        let trail = "\(recorder.entries)"
        for secret in ["c0d3-7f3a9e", "ada@example.com", code.userCode] {
            #expect(!trail.contains(secret), "\(secret)")
        }

        let replies: [DaemonReply] = [
            .account(signedIn), .accountBrowserSignIn(browser), .accountDeviceCode(code),
            .accountDeviceCodeOutcome(.failed(.refused(code: "access_denied"))), .accountMacs(macs),
            .teamReport(
                TeamMacReportView(
                    team: TeamMacReportSamples.team,
                    state: TeamMacReportState(team: TeamMacReportSamples.team, teamName: "Acme", status: .active),
                    report: TeamMacReportSamples.full, kind: .sent)),
        ]
        let crossed = try replies.map {
            try MessageEnvelope.decode(DaemonReply.self, from: try MessageEnvelope.encode($0)).body
        }
        #expect(crossed.map { "\($0)" } == replies.map { "\($0)" }, "each reply crosses XPC whole")
    }

    @Test func anAgentSessionCannotReachPersonOnlyRequests() async throws {
        let peer = await agentPeer()
        #expect(peer.caller == .agent)
        for request: DaemonRequest in [
            .setPassword("x", machine: "dev"), .permissions, .changeSetting(.clipboard(.off), machine: "dev"),
            .personControl(.end, machine: "dev"), .sshEndpoint(machine: "dev", user: nil, renewHostKey: false),
            .openGuestStream(machine: "dev", port: 22),
            .editSnapshot(machine: "dev", snapshot: "x", SnapshotEdit(isKept: true)),
            .setClientProfile(ClientProfileRequest(client: "claude-code", profile: .full)),
            .start(
                VirtualMachineSpec(
                    name: "x", cpuCount: 1, memorySize: 512 << 20,
                    boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/k"), commandLine: "")))),
        ] {
            guard case .notPermitted(let denial)? = Self.refusal(await send(request, from: peer)) else {
                Issue.record("\(request) reached an agent's session.")
                continue
            }
            #expect(denial.reason == .personOnly)
        }
    }

    // vm_egress goes as changeSetting, which an agent's session sends to its gate: the gate checks the narrowing and
    // refuses every other setting (ADR-0086 decision 13).
    @Test func anAgentSessionSendsAnEgressChangeToItsGate() async throws {
        let peer = await agentPeer()
        #expect(DaemonRequest.changeSetting(.egress(.mode(.blocked)), machine: "dev").allowedCallers.contains(.agent))
        let egress = Self.refusal(await send(.changeSetting(.egress(.mode(.blocked)), machine: "dev"), from: peer))
        #expect(egress == .noSuchMachine("dev"), "the gate looked the machine up")
        guard
            case .notPermitted(let denial)? = Self.refusal(
                await send(.changeSetting(.clipboard(.off), machine: "dev"), from: peer))
        else {
            Issue.record("An agent changed the clipboard setting.")
            return
        }
        #expect(denial.reason == .personOnly)
    }

    // Only the app and the person's command line make templates and turn them back (ADR-0161).
    @Test func anAgentCannotMakeOrRemoveATemplate() async throws {
        for request in [DaemonRequest.makeTemplate(machine: "dev"), .removeTemplate(machine: "dev")] {
            #expect(request.allowedCallers == [.app, .person] && !request.isReadOnly)
            guard case .notPermitted(let denial)? = Self.refusal(await send(request, from: await agentPeer())) else {
                Issue.record("An agent's session sent \(request.caseName).")
                continue
            }
            #expect(denial.reason == .personOnly)
        }
    }

    // Only the person's command line takes a coding session's snapshot (ADR-0163).
    @Test func onlyThePersonsCommandLineSnapshotsACodingSession() async throws {
        let request = DaemonRequest.snapshotCodeSession(machine: "dev", agent: .claude)
        #expect(request.allowedCallers == [.person] && !request.isReadOnly)
        guard case .notPermitted(let denial)? = Self.refusal(await send(request, from: await agentPeer())) else {
            Issue.record("An agent's session took a coding session's snapshot.")
            return
        }
        #expect(denial.reason == .personOnly)
    }

    // Only the app and the person's command line change backups (ADR-0124 point 7).
    @Test func anAgentCannotChangeBackups() async throws {
        let request = DaemonRequest.setMachineBackups(included: true)
        #expect(request.allowedCallers == [.app, .person] && !request.isReadOnly)

        guard case .notPermitted(let denial)? = Self.refusal(await send(request, from: await agentPeer())) else {
            Issue.record("An agent's session changed backups.")
            return
        }
        #expect(denial.reason == .personOnly)
    }

    // What diagnostics ask that agents never reach (ADR-0100 point 16).
    @Test func osmatesdsOwnLogIsAReadForTheAppAndThePerson() {
        let request = DaemonRequest.daemonLog(since: .now, limit: 1024)
        #expect(request.isReadOnly && request.allowedCallers == [.app, .person])
    }

    @Test func aCommandLineSessionIsThePersonUntilItOpensASession() async throws {
        let person = peer(.commandLine)
        #expect(person.caller == .person)
        _ = await send(.status, from: person)
        let late = await send(
            .openAgentSession(AgentSessionHello(processIdentifier: 500, kind: .mcp(profile: .full, reportedName: nil))),
            from: person)
        #expect(Self.refusal(late) == .invalidInput("An agent's session opens with the connection's first message."))
        #expect(person.caller == .person)

        let agent = await agentPeer()
        #expect(agent.caller == .agent)
    }

    @Test func aReadOnlyAgentSessionsExecIsRefusedAtTheRouter() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let peer = await agentPeer(profile: .readOnly)

        let reply = await send(
            .guest(
                .startProcess(GuestProcessRequest(["id"]), id: "0123456789abcdef", again: false), machine: machine.id),
            from: peer)

        #expect(
            Self.refusal(reply)
                == .notPermitted(PermissionDenial(operation: "running programs in dev", reason: .profile(.readOnly))))
    }

    // The input goes on as the session's own only once the gate passed it (ADR-0074, ADR-0077 point 3).
    @Test func anAgentSessionsInputPassesItsGate() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let peer = await agentPeer(profile: .readOnly)

        let reply = await send(.perform([.keyDown(.shift)], machine: machine.id, frame: nil), from: peer)

        #expect(
            Self.refusal(reply)
                == .notPermitted(PermissionDenial(operation: "typing into dev", reason: .profile(.readOnly))))
    }

    // Each session's input reaches the worker as its own caller with the frame it names, and its end lets go of what
    // that caller left down, also while an agent's process runs and its lease holds (ADR-0074, ADR-0108).
    @Test func aSessionsInputAndEndReachTheWorkerAsItsCaller() async throws {
        let control = FakeMachineControl()
        let machine = try await supervisor.createMachine(
            MachineRequest(
                name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                display: DisplaySpec(width: 1280, height: 800)))
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        identities.sign(file: Self.claude.executable, as: Self.claude)
        _ = try await PersonAccess(access, machines: supervisor).grant(
            GrantRequest(client: Self.claude.executable, target: .machine("dev"), scopes: [.input], duration: .day))
        let agent = await agentPeer(profile: .operator)
        let person = peer(.commandLine)
        let frame = control.frame

        for peer in [agent, person] {
            let reply = await send(.perform([.keyDown(.shift)], machine: machine.id, frame: frame), from: peer)
            #expect(Self.refusal(reply) == nil, "\(reply)")
        }
        #expect(control.performers == [agent.input.caller, person.input.caller])
        #expect(control.inputOrigins == [.agent, .person])
        #expect(control.performedFrames == [frame, frame])
        #expect(
            try await supervisor.info(of: "dev").control?.holder.session == processes.owner(500).map { .process($0) })

        await agent.input.ended()
        #expect(control.endedCallers == [agent.input.caller])
        await person.input.ended()
        #expect(control.endedCallers == [agent.input.caller, person.input.caller])
    }

    // The listing reads what deleting each snapshot frees only when the request asks (ADR-0079 point 9).
    @Test func aSnapshotListingSaysWhatDeletingFreesOnlyWhenAsked() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let snapshot = try await supervisor.takeSnapshot(of: machine, origin: .manual, includingMemory: false)
        await store.setReclaimable(3 << 30, of: snapshot.id)

        for (asked, bytes, reads): (Bool, UInt64?, Int) in [(false, nil, 0), (true, 3 << 30, 1)] {
            let reply = await send(.listSnapshots(machine: "dev", includingReclaimableBytes: asked), from: peer(.app))
            guard case .snapshots(let snapshots) = reply else {
                Issue.record("\(reply)")
                continue
            }
            #expect(snapshots.map(\.reclaimableBytes) == [bytes], "asked \(asked)")
            #expect(await store.reclaimableReads == reads, "asked \(asked)")
        }
    }

    // The app's and the command line's snapshots are the person's; an agent's session's carry its client (ADR-0079).
    @Test func onlyAnAgentsSessionTakesAgentSnapshots() async throws {
        _ = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        identities.sign(file: Self.claude.executable, as: Self.claude)
        _ = try await PersonAccess(access, machines: supervisor).grant(
            GrantRequest(client: Self.claude.executable, target: .machine("dev"), scopes: [.snapshots], duration: .day))
        let agent = await agentPeer()

        for (peer, name, origin): (Peer, String, SnapshotOrigin) in [
            (self.peer(.app), "app", .manual), (self.peer(.commandLine), "cli", .manual),
            (agent, "agent", .agent(client: "claude-code")),
        ] {
            let reply = await send(.createSnapshot(machine: "dev", name: name, includingMemory: false), from: peer)
            guard case .snapshot(let snapshot) = reply else {
                Issue.record("\(name): \(reply)")
                continue
            }
            #expect(snapshot.origin == origin, "\(name)")
        }
    }

    // A Windows machine's apps alone are the person's, its window's and an agent's within its gate (ADR-0249 point 2).
    @Test func appsAloneAreEveryonesButADevicesAndChangeSomething() {
        let request = DaemonRequest.setSeamless(machine: "win", on: true)
        #expect(request.allowedCallers == [.app, .person, .worker, .agent])
        #expect(!request.isReadOnly)
        #expect(request.auditCall(by: .person)?.detail["on"] == AuditValue(true))
    }

    // An agent changes forwards through its gate; only the person's ssh opens a stream to a guest (ADR-0084).
    @Test func forwardsAreEveryonesAndGuestStreamsThePersons() {
        let change = DaemonRequest.changeForwards(machine: "dev", add: [], remove: [])
        #expect(change.allowedCallers == [.app, .person, .worker, .agent])
        #expect(DaemonRequest.openGuestStream(machine: "dev", port: 22).allowedCallers == [.app, .person])
    }

    // A window shown for the person takes their keys, so neither an agent nor the command line asks for it
    // (ADR-0074 point 8).
    @Test func onlyTheLibraryAndTheWindowShowAWindow() async throws {
        let request = DaemonRequest.showWindow(machine: VirtualMachineID())
        #expect(request.allowedCallers == [.app, .worker])

        guard case .notPermitted(let denial)? = Self.refusal(await send(request, from: await agentPeer())) else {
            Issue.record("An agent's session asked for a machine's window.")
            return
        }
        #expect(denial.reason == .personOnly)
        #expect(Self.refusal(await send(request, from: peer(.commandLine))) != nil)
    }

    // ADR-0123 point 6: the login job's service takes osmatesd's own signature, and its one request no other caller
    // may send; it reaches nothing else.
    @Test func theLoginServiceTakesOnlyOsmatesdAndOneRequest() async throws {
        #expect(PeerRole.login.machServiceName == "com.osmates.OSMates.Daemon.login")
        #expect(PeerRole.login.signingIdentifier == DaemonContract.daemonIdentifier)
        #expect(DaemonCaller(.login) == .login && peer(.login).caller == .login)
        #expect(DaemonRequest.startAtLogin.allowedCallers == [.login])
        #expect(!DaemonRequest.startAtLogin.isReadOnly)
        for request in DaemonRequestAuditTests.everything {
            let isStartAtLogin = if case .startAtLogin = request { true } else { false }
            #expect(request.allowedCallers.contains(.login) == isStartAtLogin, "\(request)")
        }

        let asked = Locked(0)
        var router = router
        router.startAtLogin = { asked.withLock { $0 += 1 } }
        let login = peer(.login)
        let reply = await router.respond(to: .success((.startAtLogin, nil)), from: login, isFirst: login.receive()).0
        guard case .done = reply else {
            Issue.record("The login job's request is answered: \(reply)")
            return
        }
        #expect(asked.withLock { $0 } == 1)
        let status = await router.respond(to: .success((.status, nil)), from: login, isFirst: login.receive()).0
        #expect(Self.refusal(status) == .invalidInput("osmatesd does not take status from the login."))
        for role in [PeerRole.app, .commandLine, .worker] {
            let other = peer(role)
            let refused = await router.respond(
                to: .success((.startAtLogin, nil)), from: other, isFirst: other.receive()
            ).0
            #expect(Self.refusal(refused) != nil, "\(role)")
        }
        #expect(asked.withLock { $0 } == 1)
    }

    // ADR-0150 point 3, ADR-0098 point 2.
    @Test func remoteTakesOnlyTheHelpersOwnRequests() async throws {
        #expect(PeerRole.remote.machServiceName == "com.osmates.OSMates.Daemon.remote")
        #expect(PeerRole.remote.signingIdentifier == "com.osmates.OSMates.Remote")
        #expect(DaemonCaller(.remote) == .remote && peer(.remote).caller == .remote)
        let fingerprint = DeviceFingerprint(spki: Data("laptop".utf8))
        let helpers: [DaemonRequest] = [
            .remoteHello(RemoteHelperHello(fingerprint: nil)), .remoteHelperState(after: nil, wait: .zero),
            .endRemoteSession(RemoteSessionID()), .checkRemoteToken(RemoteTokenDigest(of: "osm_x")),
            .openRemoteAgentSession(
                RemoteAgentHello(credential: .token(RemoteTokenDigest(of: "osm_x")), era: .modern, address: "")),
            // This Network's, and a paired Mac's requests the helper carries (ADR-0151).
            .reportRemoteNetwork(.listening),
            .askPairing(PairingAsk(name: "Laptop", fingerprint: fingerprint, code: "042917")),
            .pairingAskEnded(fingerprint), .forgetPairedMac(fingerprint),
            .rememberRemoteMac(
                RemoteMac(name: "Studio", fingerprint: fingerprint, address: "studio.local", pairedAt: .now)),
            .remoteDialed(RemoteDialID(), .connected(session: nil)),
            .deviceConnection(RemoteDeviceID(), route: .events, address: "192.168.1.20:52160", opened: true),
            .asDevice(RemoteDeviceID(), .library(includingSpace: false)),
            .deviceKeyDone(DeviceKeyRequest(number: 1, action: .allow), .refused(.denied)),
            .reportTailnet(.serving(DaemonRequestAuditTests.site)),
            .registerPasskey(
                PasskeyRegistration(
                    code: "AAAAAAAAAAAAAAAAAAAAAA", name: "iPhone", site: DaemonRequestAuditTests.site,
                    credential: Data([1]), publicKey: Data("key".utf8), signCount: 0)),
            .passkeySignedIn(.passkey(), signCount: 1),
            .addPushSubscription(.passkey(), DaemonRequestAuditTests.subscription),
            .removePushSubscription(.passkey(), endpoint: "https://web.push.apple.com/a"),
            // Cloud clients' authorization server (ADR-0194).
            .reportCloud(.off), .recordFunnel(nil),
            .registerCloudClient(
                CloudRegistration(name: "C", redirectURIs: ["https://c.example/cb"], authMethod: .none)),
            .cloudClient("x"), .requestCloudConsent(DaemonRequestAuditTests.cloudConsent),
            .cloudToken(CloudTokenRequest(clientID: "c", grant: .refresh(token: "osr_x", scope: nil))),
            .checkCloudToken(RemoteTokenDigest(of: "osa_x")),
        ]
        for request in helpers {
            #expect(request.allowedCallers == [.remote], "\(request)")
        }
        let everything = (DaemonRequestAuditTests.everything + [.startAtLogin]).filter {
            !$0.allowedCallers.contains(.remote)
        }
        #expect(everything.count == DaemonRequestAuditTests.everything.count + 1 - helpers.count)
        let persons: [DaemonRequest] = [
            .remoteStatus, .changeRemoteSettings(RemoteSettingsChange(local: true)), .remoteTokens,
            .createRemoteToken(RemoteTokenRequest(name: "ci")), .revokeRemoteToken("ci"), .remoteConnections,
            .remoteDevices, .unpairDevice("Laptop"), .openPairingWindow, .pairingStatus(after: nil, wait: .zero),
            .typePairingCode("042917"), .closePairingWindow,
            .connectRemoteMac(RemoteMacRequest(mac: "Studio", route: .events)), .allowDeviceKey, .renewDeviceKey,
            .invitePasskey, .cloudGrants, .revokeCloudGrant(CloudGrantID()),
        ]
        for request in persons {
            #expect(request.allowedCallers == [.app, .person], "\(request)")
        }

        let recorder = FakeAuditRecorder()
        var router = router
        router.audit = recorder
        router.startAtLogin = { Issue.record("Remote's service started the login round.") }
        let remote = peer(.remote)
        for request in everything {
            let reply = await router.respond(to: .success((request, nil)), from: remote, isFirst: remote.receive()).0
            #expect(
                Self.refusal(reply) == .invalidInput("osmatesd does not take \(request.caseName) from the remote."),
                "\(request)")
        }
        #expect(recorder.calls.map(\.call.op) == everything.map(\.auditSummary.op))
        #expect(recorder.calls.allSatisfy { $0.by == AuditActor(kind: .remote) && $0.tool == nil })
        #expect(recorder.results.allSatisfy { $0.result == .failed && $0.error == "invalidInput" })
        #expect(remote.caller == .remote, "no agent's session opened")
        #expect(try await supervisor.library(includingSpace: false).machines.isEmpty)

        // An osmatesd composed without Remote says so to the helper.
        let hello = await router.respond(
            to: .success((.remoteHello(RemoteHelperHello(fingerprint: nil)), nil)), from: peer(.remote), isFirst: true
        ).0
        #expect(Self.refusal(hello) == .remoteUnavailable("this osmatesd serves no Remote"))
    }

    // A job definition registered before the login job's or Remote's service lacks it, and osmatesd serves the other
    // programs without it; one without the app's, the command line's or the worker's fails (ADR-0123 point 6, ADR-0093
    // point 4).
    @Test func onlyTheLoginAndRemoteServicesMayBeUnserved() {
        #expect(PeerRole.allCases.filter(\.mayBeUnserved) == [.login, .remote])
    }

    // ADR-0093 points 7 and 14: only the app drains, and only a worker announces a machine of another build.
    @Test func theBootstrapTakesADrainOnlyFromTheAppAndAnAnnouncementOnlyFromAWorker() async {
        let drain = BootstrapMessages.drain(
            ["job-0123456789ab": .cancel], application: "/Applications/OSMates.app", build: "bbbb2222")
        let worker = ForeignWorker(
            machine: VirtualMachineID(), name: "windows", pid: 900, version: "0.1.0", signature: "cccc3333",
            engineRevision: "e1", state: .running, engine: true, memory: 8 << 30, refusal: nil)
        let announcement = BootstrapMessages.foreignWorker(worker)
        let refused = UpdateBootstrap.Message.refused.rawValue

        for role in [PeerRole.commandLine, .worker, .remote] {
            let reply = await router.reply(to: BootstrapRequest(name: "drain", message: drain), from: peer(role))
            #expect(BootstrapMessages.name(of: reply) == refused, "a drain from the \(role)")
        }
        for role in [PeerRole.commandLine, .app, .remote] {
            let reply = await router.reply(
                to: BootstrapRequest(name: "foreignWorker", message: announcement), from: peer(role))
            #expect(BootstrapMessages.name(of: reply) == refused, "an announcement from the \(role)")
        }
        #expect(host.drains.isEmpty && host.announcements.isEmpty)
        // Any program reads osmatesd's identity, Remote's helper among them.
        let identity = await router.reply(
            to: BootstrapRequest(name: "identity", message: BootstrapMessages.message(.identity, build: "bbbb2222")),
            from: peer(.remote))
        #expect(BootstrapMessages.name(of: identity) == UpdateBootstrap.Message.identity.rawValue)

        let reply = await router.reply(to: BootstrapRequest(name: "drain", message: drain), from: peer(.app))
        #expect(BootstrapMessages.name(of: reply) == UpdateBootstrap.Message.plan.rawValue)
        #expect(host.drains.map(\.caller) == ["bbbb2222"])
    }
}

// ADR-0093 point 5: osmatesd that answered restarting exits once that session ends, or 2 seconds after.
@Suite(.timeLimit(.minutes(1))) struct RestartTests {
    @Test func exitsOnceTheSessionEnds() async throws {
        let exits = Locked(0)
        let restart = Restart(exit: { exits.withLock { $0 += 1 } })
        let peer = Peer(role: .commandLine, sessions: FakeClientSessions())

        restart.begin(after: peer)
        restart.begin(after: peer)
        try await Task.sleep(for: .milliseconds(300))
        #expect(exits.withLock { $0 } == 0, "the session still runs")
        peer.end()

        try await eventually(timeout: .seconds(1), every: .milliseconds(10)) { exits.withLock({ $0 }) != 0 }
        #expect(exits.withLock { $0 } == 1)
    }

    @Test func exitsAfterTwoSecondsWithoutTheSessionsEnd() async throws {
        let exits = Locked<ContinuousClock.Instant?>(nil)
        let restart = Restart(exit: { exits.withLock { $0 = .now } })
        let began = ContinuousClock.now

        restart.begin(after: Peer(role: .commandLine, sessions: FakeClientSessions()))

        try await eventually(timeout: .seconds(10), every: .milliseconds(50)) { exits.withLock({ $0 }) != nil }
        let exited = try #require(exits.withLock { $0 })
        #expect(exited - began >= Restart.sessionWait)
    }
}
