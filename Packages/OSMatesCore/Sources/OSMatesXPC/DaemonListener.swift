import Dispatch
import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Synchronization
import XPC
import os

// The phases of an agent's input in osmatesd and the worker (ADR-0074 point 16).
let inputPathSignposter = OSSignposter(subsystem: "com.osmates.OSMates", category: "input-path")

public final class DaemonListener: Sendable {
    public typealias NetworkObjectProvider = @Sendable (NetworkLease) -> xpc_object_t?
    // Opens an agent's session for `osmates mcp` or `osmates agent`, or finds the one open, whose requests then go to
    // the services it returns (ADR-0077, ADR-0143).
    public typealias AgentSessionOpener = @Sendable (AgentSessionHello) async throws -> Services
    // Gives what ends agents' sessions the listener's handler, before the listener takes a connection.
    public typealias AgentSessionEnds = (@escaping @Sendable (AgentSession) async -> Void) -> Void

    // What one kind of caller reaches.
    public struct Services: Sendable {
        public var service: any VirtualMachineService
        public var jobs: any JobService
        public var access: any AgentAccessService
        // Input names the session's caller, so that what it holds goes up when the session ends (ADR-0074).
        public var sessions: any ClientSessions
        // An agent's session, which the audit trail names (ADR-0098).
        public var session: AgentSession?

        public init(
            service: any VirtualMachineService, jobs: any JobService, access: any AgentAccessService,
            sessions: any ClientSessions, session: AgentSession? = nil
        ) {
            self.service = service
            self.jobs = jobs
            self.access = access
            self.sessions = sessions
            self.session = session
        }
    }

    // The client above a command's process, for the audit trail only (ADR-0098 point 3).
    public typealias CommandLineClient = @Sendable (Int32) async -> AuditActor?
    // osmatesd's own entries since a date, at most `limit` bytes (ADR-0100 point 17).
    public typealias DaemonLogReader = @Sendable (Date, Int) throws -> String
    // Takes the login job's request and returns before the machines start (ADR-0123 point 6).
    public typealias LoginStart = @Sendable () async -> Void

    // One XPC session per agent session; `detached` runs when it ends (ADR-0150).
    public struct Remote: Sendable {
        public typealias Opener =
            @Sendable (RemoteAgentHello) async throws -> (
                services: Services, session: RemoteAgentSession, detached: @Sendable () async -> Void
            )

        // A socket to a paired Mac, and the program above the command that asks for MCP (ADR-0151 point 5).
        public typealias Connector =
            @Sendable (RemoteMacRequest, _ client: AgentClient?) async throws -> (
                connection: RemoteMacConnection, socket: FileHandle
            )

        public var service: any RemoteService
        public var helper: any RemoteHelperService
        public var devices: any RemoteDeviceService
        public var deviceHelper: any RemoteDeviceHelperService
        public var pairedReference: @Sendable (RemoteDeviceID) async throws -> DeviceReference
        public var connect: Connector
        public var clientAbove: @Sendable (Int32) -> AgentClient?
        public var open: Opener
        public var helperConnected: @Sendable () async -> Void
        public var helperEnded: @Sendable () async -> Void
        // The browser at the tailnet name (ADR-0174).
        public var passkeys: (any RemotePasskeyService)?
        public var passkeyHelper: (any RemotePasskeyHelperService)?
        // A device's views of this Mac's machines (ADR-0174).
        public var views: (any RemoteViewHosting)?
        // Cloud clients at the Funnel name (ADR-0194).
        public var cloud: (any CloudClientService)?
        public var cloudHelper: (any CloudClientHelperService)?

        public init(
            service: any RemoteService, helper: any RemoteHelperService, devices: any RemoteDeviceService,
            deviceHelper: any RemoteDeviceHelperService,
            pairedReference: @escaping @Sendable (RemoteDeviceID) async throws -> DeviceReference,
            connect: @escaping Connector, clientAbove: @escaping @Sendable (Int32) -> AgentClient?,
            open: @escaping Opener, helperConnected: @escaping @Sendable () async -> Void,
            helperEnded: @escaping @Sendable () async -> Void, passkeys: (any RemotePasskeyService)? = nil,
            passkeyHelper: (any RemotePasskeyHelperService)? = nil, views: (any RemoteViewHosting)? = nil,
            cloud: (any CloudClientService)? = nil, cloudHelper: (any CloudClientHelperService)? = nil
        ) {
            self.service = service
            self.helper = helper
            self.devices = devices
            self.deviceHelper = deviceHelper
            self.pairedReference = pairedReference
            self.connect = connect
            self.clientAbove = clientAbove
            self.open = open
            self.helperConnected = helperConnected
            self.helperEnded = helperEnded
            self.passkeys = passkeys
            self.passkeyHelper = passkeyHelper
            self.views = views
            self.cloud = cloud
            self.cloudHelper = cloudHelper
        }
    }

    private let restart: Restart
    // Why a service is not served, when osmatesd runs under a job definition from before it (ADR-0123 point 6).
    public let unserved: [PeerRole: String]

    // A session's role is the listener that took it, held to that program's running process (ADR-0077, ADR-0093).
    public init(
        person: Services,
        coordinator: any WorkerCoordinator,
        openAgentSession: @escaping AgentSessionOpener,
        whenAgentSessionsEnd: AgentSessionEnds,
        networkObject: @escaping NetworkObjectProvider,
        build: String,
        host: any UpdateHost,
        audit: any AuditRecorder,
        auditing: any AuditService,
        recording: (any SessionRecording)? = nil,
        recordings: (any RecordingService)? = nil,
        notices: (any NoticeService)? = nil,
        daemonLog: @escaping DaemonLogReader,
        commandLineClient: @escaping CommandLineClient,
        startAtLogin: LoginStart? = nil,
        remote: Remote? = nil,
        credentials: (any CredentialService)? = nil,
        editions: (any EditionSource)? = nil,
        account: any AccountService = UnavailableAccount(),
        teamReports: (any TeamMacReportReading)? = nil,
        policy: (any ManagedPolicySource)? = nil,
        ciRunners: (any CIRunnerService)? = nil,
        auditExports: (any AuditExportService)? = nil,
        images: (any OrganizationImageService)? = nil,
        launchers: (any LauncherCatalog)? = nil,
        exit: @escaping @Sendable () -> Void
    ) throws {
        let restart = Restart(exit: exit)
        self.restart = restart
        let router = Router(
            person: person, coordinator: coordinator, openAgentSession: openAgentSession, networkObject: networkObject,
            build: build, host: host, restart: restart, audit: audit, auditing: auditing,
            commandLineClient: commandLineClient, recording: recording, recordings: recordings, notices: notices,
            daemonLog: daemonLog, startAtLogin: startAtLogin, remote: remote, credentials: credentials,
            editions: editions, account: account, teamReports: teamReports, policy: policy, ciRunners: ciRunners,
            auditExports: auditExports, images: images, launchers: launchers)
        // A session ends with its process, not with a connection (ADR-0143).
        whenAgentSessionsEnd { await router.agentSessionEnded($0) }
        func listen(_ role: PeerRole) throws -> XPCListener {
            try XPCListener(
                service: role.machServiceName,
                requirement: PeerRequirements.process(signingIdentifier: role.signingIdentifier)
            ) { request in
                let peer = Peer(role: role, sessions: person.sessions)
                let (decision, session) = request.accept(
                    incomingMessageHandler: { (message: XPCDictionary) -> XPCDictionary? in
                        router.handle(PendingReply(message: message), from: peer)
                        return nil
                    },
                    cancellationHandler: { _ in
                        peer.end()
                        Task {
                            await peer.connectionEnded()
                            await peer.runEndings()
                        }
                    }
                )
                peer.session.withLock { $0 = session }
                return decision
            }
        }
        do {
            var listeners: [XPCListener] = []
            var unserved: [PeerRole: String] = [:]
            for role in PeerRole.allCases {
                do {
                    listeners.append(try listen(role))
                } catch  where role.mayBeUnserved {
                    unserved[role] = String(describing: error)
                }
            }
            self.unserved = unserved
            restart.hold(listeners)
        } catch {
            throw XPCTransportError.connectionFailed(String(describing: error))
        }
    }
}

// osmatesd that answered restarting exits once that session ends, or 2 seconds after (ADR-0093 point 5).
final class Restart: Sendable {
    static let sessionWait = Duration.seconds(2)

    private let listeners = Mutex<[XPCListener]>([])
    private let began = Mutex(false)
    private let exit: @Sendable () -> Void

    init(exit: @escaping @Sendable () -> Void) {
        self.exit = exit
    }

    func hold(_ listeners: [XPCListener]) {
        self.listeners.withLock { $0 = listeners }
    }

    func cancelListeners() {
        for listener in listeners.withLock({ $0 }) {
            listener.cancel()
        }
    }

    func begin(after peer: Peer) {
        guard
            began.withLock({ began in
                defer { began = true }
                return !began
            })
        else { return }
        cancelListeners()
        let exit = exit
        Task {
            let deadline = ContinuousClock.now + Self.sessionWait
            while !peer.hasEnded, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            exit()
        }
    }
}

final class Peer: Sendable {
    let role: PeerRole
    let session = Mutex<XPCSession?>(nil)
    private let received = Mutex(false)
    private let ended = Mutex(false)
    // Set by the session's first message when it opens an agent's session, and kept for the session's life.
    let agent = Mutex<DaemonListener.Services?>(nil)
    // The connection's own caller, and its input requests in flight (ADR-0074); an agent's session's connections share
    // the session's instead (ADR-0143).
    private let own: SessionInput
    private let shared = Mutex<SessionInput?>(nil)
    // The MCP calls of an agent's session that reached osmatesd, the newest 1,024, and the client above a command,
    // found at its first recorded request (ADR-0098).
    private let calls = Mutex<(seen: Set<String>, order: [String])>(([], []))
    let commandLine = Mutex<AuditActor?>(nil)
    // What runs once the XPC session ended: a remote session's detach, the helper's end (ADR-0150). Nil once they ran.
    private let endings = Mutex<[@Sendable () async -> Void]?>([])
    static let keptCalls = 1024

    init(role: PeerRole, sessions: any ClientSessions) {
        self.role = role
        own = SessionInput(sessions: sessions)
    }

    var input: SessionInput {
        shared.withLock { $0 } ?? own
    }

    func share(_ input: SessionInput) {
        shared.withLock { $0 = input }
    }

    // A person's connection's caller ends with it; an agent's session's ends with the session.
    func connectionEnded() async {
        guard shared.withLock({ $0 }) == nil else { return }
        await own.ended()
    }

    // True the first time: the XPC session is osmates-remoted's own, not an agent session's.
    private let helper = Mutex(false)

    func becomeHelper() -> Bool {
        helper.withLock { helper in
            defer { helper = true }
            return !helper && agent.withLock { $0 } == nil
        }
    }

    // True for the session's first message.
    func receive() -> Bool {
        received.withLock { received in
            defer { received = true }
            return !received
        }
    }

    var caller: DaemonCaller {
        agent.withLock { $0 } == nil ? DaemonCaller(role) : .agent
    }

    func end() {
        ended.withLock { $0 = true }
    }

    // One registered after the endings ran, by a request that awaited while the session ended, runs at once.
    func onEnd(_ ending: @escaping @Sendable () async -> Void) async {
        let ended = endings.withLock { endings in
            endings?.append(ending)
            return endings == nil
        }
        if ended {
            await ending()
        }
    }

    func runEndings() async {
        for ending in endings.withLock({ endings in
            defer { endings = nil }
            return endings ?? []
        }) {
            await ending()
        }
    }

    var hasEnded: Bool { ended.withLock { $0 } }

    // True for the first request of an MCP call.
    func see(_ call: String) -> Bool {
        calls.withLock { calls in
            guard calls.seen.insert(call).inserted else { return false }
            calls.order.append(call)
            if calls.order.count > Self.keptCalls {
                calls.seen.remove(calls.order.removeFirst())
            }
            return true
        }
    }

    func control(build: String, networkObject: @escaping DaemonListener.NetworkObjectProvider)
        -> (any MachineControl)?
    {
        session.withLock { $0 }.map { XPCMachineControl(session: $0, build: build, networkObject: networkObject) }
    }
}

// The input caller of each open agent's session, by its process, which every connection of it shares (ADR-0143).
// Hellos of one session can get here in any order: the first has the trail record its opening, and every hello and the
// session's end wait for that record, so that it comes before the session's calls and its close.
final class AgentInputs: Sendable {
    private struct Entry {
        let input: SessionInput
        let opened: Task<Void, Never>
    }

    private struct State {
        var open: [AgentSessionID: Entry] = [:]
        // Sessions that ended while a hello was answered, which that hello must not open again. None is kept once no
        // hello is: a later hello cannot find a session that ended.
        var ended: Set<AgentSessionID> = []
        var hellos = 0
    }

    private let state = Mutex(State())

    // Around each hello, from before its session is looked up until it has its caller.
    func helloBegan() {
        state.withLock { $0.hellos += 1 }
    }

    func helloAnswered() {
        state.withLock { state in
            state.hellos -= 1
            if state.hellos == 0 {
                state.ended.removeAll()
            }
        }
    }

    // The session's caller, once `record` wrote its opening; nil once the session ended.
    func join(
        _ session: AgentSession, sessions: any ClientSessions, record: @escaping @Sendable () async -> Void
    ) async -> SessionInput? {
        let entry = state.withLock { state -> Entry? in
            guard !state.ended.contains(session.id) else { return nil }
            if let entry = state.open[session.id] { return entry }
            let entry = Entry(
                input: SessionInput(caller: .agent(session.id), sessions: sessions),
                opened: Task { await record() })
            state.open[session.id] = entry
            return entry
        }
        await entry?.opened.value
        return entry?.input
    }

    // The caller to end, once the trail recorded the session's opening; nil when no hello got one.
    func end(_ session: AgentSession) async -> SessionInput? {
        let entry = state.withLock { state in
            if state.hellos > 0 {
                state.ended.insert(session.id)
            }
            return state.open.removeValue(forKey: session.id)
        }
        await entry?.opened.value
        return entry?.input
    }

    var isEmpty: Bool {
        state.withLock { $0.open.isEmpty && $0.ended.isEmpty }
    }
}

// The device codes whose sign-in the trail holds, so another wait that sees it records nothing.
final class DeviceSignIns: Sendable {
    private let flows = Mutex<Set<AccountFlowID>>([])

    // True for the flow's first sign-in only.
    func first(_ flow: AccountFlowID) -> Bool {
        flows.withLock { $0.insert(flow).inserted }
    }
}

struct Router: Sendable {
    let person: DaemonListener.Services
    let coordinator: any WorkerCoordinator
    let openAgentSession: DaemonListener.AgentSessionOpener
    let networkObject: DaemonListener.NetworkObjectProvider
    let build: String
    let host: any UpdateHost
    let restart: Restart
    var audit: (any AuditRecorder)? = nil
    var auditing: (any AuditService)? = nil
    var commandLineClient: DaemonListener.CommandLineClient? = nil
    // Agents' sessions on recorded machines, and the recordings' pages (ADR-0101).
    var recording: (any SessionRecording)? = nil
    var recordings: (any RecordingService)? = nil
    // The person's notices, which only the app follows (ADR-0110).
    var notices: (any NoticeService)? = nil
    var daemonLog: DaemonListener.DaemonLogReader? = nil
    var startAtLogin: DaemonListener.LoginStart? = nil
    var remote: DaemonListener.Remote? = nil
    // The person's credentials, which only the app and the command line reach (ADR-0160).
    var credentials: (any CredentialService)? = nil
    // What this Mac may run, which osmatesd decides (ADR-0164).
    var editions: (any EditionSource)? = nil
    // This Mac's account; a build without the official app's client has none.
    var account: any AccountService = UnavailableAccount()
    // The report to the organization's team, which MIT code builds and the account carries (ADR-0239).
    var teamReports: (any TeamMacReportReading)? = nil
    // What the organization set through its MDM (ADR-0195).
    var policy: (any ManagedPolicySource)? = nil
    // The person's GitHub Actions runner pools (ADR-0184).
    var ciRunners: (any CIRunnerService)? = nil
    // The daily export of the trail (ADR-0196).
    var auditExports: (any AuditExportService)? = nil
    // The organization's images (ADR-0197).
    var images: (any OrganizationImageService)? = nil
    // The launchers of the guests' apps, which workers report and open (ADR-0249 point 12).
    var launchers: (any LauncherCatalog)? = nil
    let agentInputs = AgentInputs()
    let deviceSignIns = DeviceSignIns()

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "xpc")

    // The bootstrap and messages of another build are told apart before any body is read (ADR-0093 point 3).
    func handle(_ pending: PendingReply, from peer: Peer) {
        switch MessageEnvelope.peek(pending.message, build: build) {
        case .ours:
            handleOurs(pending, from: peer)
        case .bootstrap(let name):
            handleBootstrap(name, pending, from: peer)
        case .otherBuild(let sender):
            let (host, build, restart) = (host, build, restart)
            Task {
                let identity = await host.noteOtherBuild(sender)
                pending.message.reply(BootstrapMessages.identity(identity, build: build, as: .otherBuild))
                if identity.phase == .restarting {
                    restart.begin(after: peer)
                }
            }
        }
    }

    private func handleOurs(_ pending: PendingReply, from peer: Peer) {
        let isFirst = peer.receive()
        let request: Result<(DaemonRequest, HandedSource?), any Error> = Result {
            let (body, attachment) = try MessageEnvelope.decode(DaemonRequest.self, from: pending.message)
            return (body, try Self.handed(for: body, attachment: attachment))
        }
        // Counted here, before the task: nothing orders the task against the session's end.
        let isInput = if case .success((.perform, _)) = request { true } else { false }
        if isInput {
            peer.input.began()
        }
        let name = (try? request.get().0.caseName) ?? "undecodable"
        let interval = inputPathSignposter.beginInterval(
            "request", id: inputPathSignposter.makeSignpostID(),
            "\(name, privacy: .public) \(peer.caller.rawValue, privacy: .public)")
        let build = build
        let (tool, process) = (MessageEnvelope.tool(of: pending.message), MessageEnvelope.process(of: pending.message))
        let origin = MessageEnvelope.origin(of: pending.message)
        Task {
            defer { inputPathSignposter.endInterval("request", interval) }
            let (reply, attachment) = await respond(
                to: request, from: peer, isFirst: isFirst, tool: tool, process: process, origin: origin)
            do {
                pending.message.reply(try MessageEnvelope.encode(reply, attachment: attachment, build: build))
            } catch {
                Self.logger.error("Cannot encode a reply: \(String(describing: error), privacy: .public)")
            }
            if isInput {
                await peer.input.replied()
            }
        }
    }

    // Only a request that names files carries them, as descriptors (ADR-0047, ADR-0117).
    private static func handed(for request: DaemonRequest, attachment: xpc_object_t?) throws -> HandedSource? {
        switch request {
        case .startJob(_, let shape?), .surveyImport(let shape):
            return try MessageEnvelope.handedSource(from: attachment, shape: shape)
        case .inspectInstallationFile(_, let name), .inspectDiskImage(let name):
            return HandedSource(try MessageEnvelope.handedFile(from: attachment, name: name))
        case .writePreparationDisc:
            return HandedSource(
                try MessageEnvelope.handedFile(from: attachment, name: AgentDisc.defaultSaveName))
        // Only a socket, which osmatesd hands on to the app or the command line (ADR-0084 point 10).
        case .remoteDialed(_, .connected):
            return HandedSource(HandedFile(handle: try MessageEnvelope.socket(from: attachment), name: "socket"))
        default:
            guard attachment == nil else {
                throw XPCTransportError.malformedMessage("the request carries an attachment it does not take")
            }
            return nil
        }
    }

    // A recorded request's call is written before it is served and its result after; an agent's call that cannot be
    // written is refused before anything acts on it (ADR-0098 points 6 and 7).
    func respond(
        to request: Result<(DaemonRequest, HandedSource?), any Error>,
        from peer: Peer, isFirst: Bool, tool: AuditToolCall? = nil, process: Int32? = nil, origin: AuditOrigin? = nil
    ) async -> (DaemonReply, xpc_object_t?) {
        if case .success((.asDevice(let device, let inner), _)) = request {
            return await serveAsDevice(device, inner, from: peer)
        }
        guard let audit, case .success((let body, _)) = request else {
            return await serve(request, from: peer, isFirst: isFirst, process: process)
        }
        let caller = peer.caller
        let tool = caller == .agent ? tool : nil
        guard body.allowedCallers.contains(caller) else {
            let ticket = try? await audit.begin(
                body.auditSummary, by: await actor(of: peer, caller, process: process, origin: origin), tool: tool)
            let reply = await serve(request, from: peer, isFirst: isFirst, process: process)
            await audit.end(ticket, reply.0.auditOutcome(keepingText: body.keepsErrorText).0, detail: [:])
            return reply
        }
        let firstOfCall = tool.map { peer.see($0.call) } ?? false
        guard var call = body.auditCall(by: caller) ?? (firstOfCall ? body.auditSummary : nil) else {
            let reply = await serve(request, from: peer, isFirst: isFirst, process: process)
            if let flow = body.deviceCodeSignIn(answered: reply.0), deviceSignIns.first(flow) {
                let actor = await actor(of: peer, caller, process: process, origin: origin)
                let ticket = try? await audit.begin(AuditCall(op: body.caseName), by: actor, tool: nil)
                let (outcome, detail) = reply.0.auditOutcome(keepingText: true)
                await audit.end(ticket, outcome, detail: detail)
            }
            return reply
        }
        if body.actsOnTheAccount, let id = try? await account.accountStatus().accountID {
            call.detail["account"] = AuditValue(id.rawValue)
        }
        let ticket: AuditTicket?
        let interval = inputPathSignposter.beginInterval("audit", id: inputPathSignposter.makeSignpostID())
        do {
            defer { inputPathSignposter.endInterval("audit", interval) }
            let actor = await actor(of: peer, caller, process: process, origin: origin)
            ticket = try await audit.begin(call, by: actor, tool: tool)
        } catch let error as ServiceError {
            return (.failure(error), nil)
        } catch {
            return (.failure(.auditUnavailable(String(describing: error))), nil)
        }
        let recorded = recordedCall(body, call, ticket: ticket, from: peer, tool: tool)
        if let recorded {
            await recording?.willServe(recorded)
        }
        let reply = await AuditContext.$ticket.withValue(ticket) {
            await serve(request, from: peer, isFirst: isFirst, process: process)
        }
        if let recorded {
            await recording?.served(recorded.seq, reply.0.recorded)
        }
        let (outcome, detail) = reply.0.auditOutcome(keepingText: call.keepsErrorText)
        await audit.end(ticket, outcome, detail: detail)
        return reply
    }

    // An agent's request that names a machine, whose call the trail wrote (ADR-0101 point 3).
    private func recordedCall(
        _ request: DaemonRequest, _ call: AuditCall, ticket: AuditTicket?, from peer: Peer, tool: AuditToolCall?
    ) -> RecordedCall? {
        guard recording != nil, let machine = call.machine, let seq = ticket?.seq,
            let session = peer.agent.withLock({ $0 })?.session
        else { return nil }
        let pointer = request.recordedPointer
        return RecordedCall(
            session: session.id, actor: AuditActor(agent: session), machine: machine, seq: seq, tool: tool,
            op: call.op, changesScreen: request.changesScreen, startsJob: call.startsJob,
            program: request.recordedProgram, pointer: pointer.actions, morePointer: pointer.more)
    }

    // An agent's session ends with its process, and its input, recordings and trail records with it.
    func agentSessionEnded(_ session: AgentSession) async {
        guard let input = await agentInputs.end(session) else { return }
        await input.ended()
        await recording?.sessionEnded(session.id)
        await audit?.session(AuditActor(agent: session), opened: false, detail: [:])
    }

    // Who asks: a command's process names the client above it, found once a connection and recorded as its session.
    private func actor(of peer: Peer, _ caller: DaemonCaller, process: Int32?, origin: AuditOrigin?) async -> AuditActor
    {
        switch caller {
        // Only the app's origin counts, as only the login job's service gives the session `login` (ADR-0180).
        case .app: return AuditActor(kind: .app, session: origin?.rawValue)
        case .worker: return AuditActor(kind: .window)
        case .login: return AuditActor(kind: .osmatesd, session: "login")
        case .remote: return AuditActor(kind: .remote)
        case .device: return AuditActor(kind: .device)
        case .agent:
            return peer.agent.withLock { $0 }?.session.map(AuditActor.init(agent:)) ?? AuditActor(kind: .agent)
        case .person:
            if let known = peer.commandLine.withLock({ $0 }) {
                return known
            }
            let found =
                if let process {
                    await commandLineClient?(process) ?? AuditActor(kind: .cli, session: "\(process)")
                } else { AuditActor(kind: .cli) }
            let isFirst = peer.commandLine.withLock { known in
                defer { known = known ?? found }
                return known == nil
            }
            if isFirst {
                await audit?.session(found, opened: true, detail: [:])
            }
            return peer.commandLine.withLock { $0 } ?? found
        }
    }

    private static func detail(of session: AgentSession) -> [String: AuditValue] {
        let client = session.client
        var detail: [String: AuditValue] = [
            "key": AuditValue(client.key), "kind": AuditValue(client.kind.rawValue), "name": AuditValue(client.name),
            "profile": AuditValue(session.profile.rawValue), "transport": AuditValue(session.transport.rawValue),
        ]
        if let process = session.id.process {
            detail["process"] = AuditValue(process.processIdentifier)
        }
        if let remote = session.remote {
            detail["listener"] = AuditValue(remote.listener.rawValue)
            detail["address"] = AuditValue(remote.address)
            detail["era"] = AuditValue(remote.era.rawValue)
            if let device = remote.device {
                detail["mac"] = AuditValue(device.id.rawValue)
                detail["macName"] = AuditValue(device.name)
                detail["fingerprint"] = AuditValue(device.fingerprint.hex)
            }
        }
        for (key, value) in [
            ("organization", client.organization), ("signer", client.signer), ("executable", client.executable),
            ("reportedName", client.reportedName),
        ] {
            if let value {
                detail[key] = AuditValue(value)
            }
        }
        return detail
    }

    private func serve(
        _ request: Result<(DaemonRequest, HandedSource?), any Error>,
        from peer: Peer, isFirst: Bool, process: Int32? = nil
    ) async -> (DaemonReply, xpc_object_t?) {
        do {
            let (request, source) = try request.get()
            let file = source?.file
            let caller = peer.caller
            guard request.allowedCallers.contains(caller) else { throw Self.refusal(of: request, by: caller) }
            if case .openAgentSession(let hello) = request {
                guard isFirst else {
                    throw ServiceError.invalidInput("An agent's session opens with the connection's first message.")
                }
                agentInputs.helloBegan()
                defer { agentInputs.helloAnswered() }
                let services = try await openAgentSession(hello)
                if let session = services.session {
                    let audit = audit
                    let record: @Sendable () async -> Void = {
                        await audit?.session(AuditActor(agent: session), opened: true, detail: Self.detail(of: session))
                    }
                    guard let input = await agentInputs.join(session, sessions: services.sessions, record: record)
                    else {
                        throw ServiceError.notPermitted(
                            PermissionDenial(operation: "an agent's session", reason: .sessionEnded))
                    }
                    peer.share(input)
                }
                peer.agent.withLock { $0 = services }
                return (.done, nil)
            }
            if case .openRemoteAgentSession(let hello) = request {
                return (.remoteAgentSession(try await openRemote(hello, from: peer, isFirst: isFirst)), nil)
            }
            let services = peer.agent.withLock { $0 } ?? person
            let (service, jobs, access) = (services.service, services.jobs, services.access)
            switch request {
            case .status:
                return (.status(try await service.status()), nil)
            case .start(let spec):
                return (.virtualMachine(try await service.start(spec)), nil)
            case .stop(let id, let force, let workspace, let discardingMemory):
                let diff = try await service.stop(
                    id, force: force, workspace: workspace, discardingMemory: discardingMemory)
                return (.stopped(workspaceDiff: diff), nil)
            case .suspendMachine(let name):
                return (.virtualMachine(try await service.suspendMachine(named: name)), nil)
            case .pause(let id):
                try await service.pause(id)
                return (.done, nil)
            case .resume(let id):
                try await service.resume(id)
                return (.done, nil)
            case .listVirtualMachines:
                return (.virtualMachines(try await service.virtualMachines()), nil)
            case .info(let machine, let includingSpace):
                return (.info(try await service.info(of: machine, includingSpace: includingSpace)), nil)
            case .changeSetting(let change, let machine):
                return (.info(try await service.change(change, of: machine)), nil)
            case .remountShares(let machine):
                return (.shareMount(try await service.remountShares(of: machine)), nil)
            case .isolate(let machine, let network):
                return (.isolation(try await service.isolate(machine, network: network)), nil)
            case .usbDevices(let machine):
                return (.usbDevices(try await service.usbDevices(of: machine)), nil)
            case .attachUSB(let device, let machine):
                return (.usbDeviceChange(try await service.attachUSB(device, to: machine)), nil)
            case .detachUSB(let device, let machine):
                return (.usbDeviceChange(try await service.detachUSB(device, from: machine)), nil)
            case .screenshot(let id, let display):
                return (.screenshot(try await service.screenshot(of: id, display: display)), nil)
            case .displayState(let id, let display):
                return (.displayState(try await service.displayState(of: id, display: display)), nil)
            case .waitForDisplay(let id, let display, let condition, let timeout):
                let wait = try await service.waitForDisplay(
                    of: id, display: display, until: condition, timeout: timeout)
                return (.displayWait(wait), nil)
            case .perform(let actions, let id, let frame):
                try await services.sessions.perform(actions, on: id, by: peer.input.caller, frame: frame)
                return (.done, nil)
            case .showWindow(let id):
                try await service.showWindow(of: id)
                return (.done, nil)
            case .resizeDisplay(let machine, let display, let width, let height, let scale):
                let result = try await service.resizeDisplay(
                    of: machine, display: display, width: width, height: height, scale: scale)
                return (.displayResize(result), nil)
            case .setSeamless(let machine, let on):
                return (.seamless(try await service.setSeamless(machine: machine, on: on)), nil)
            case .guest(let request, let id):
                return (.guest(try await service.guest(request, in: id)), nil)
            case .waitForGuestAgent(let id, let wait):
                return (.guestAgentWait(try await service.waitForGuestAgent(of: id, upTo: wait)), nil)
            case .signIn(let machine, let assumingLocked):
                return (.verification(try await service.signIn(machine, assumingLocked: assumingLocked)), nil)
            case .setPassword(let password, let machine):
                try await service.setPassword(password, of: machine)
                return (.done, nil)
            case .sshEndpoint(let machine, let user, let renewHostKey):
                let endpoint = try await service.sshEndpoint(of: machine, user: user, renewHostKey: renewHostKey)
                return (.sshEndpoint(endpoint), nil)
            case .openGuestStream(let machine, let port):
                // XPC sends a duplicate; osmatesd's copy closes with the handle once the reply is made.
                let socket = try await service.openGuestStream(of: machine, port: port)
                return (.guestStream, try MessageEnvelope.attachment(for: socket))
            case .changeForwards(let machine, let add, let remove):
                return (.forwards(try await service.changeForwards(of: machine, adding: add, removing: remove)), nil)
            case .listTemplates:
                return (.templates(try await service.templates()), nil)
            case .latestRestoreImage:
                return (.restoreImage(try await service.latestRestoreImage()), nil)
            case .library(let includingSpace):
                return (.library(try await service.library(includingSpace: includingSpace)), nil)
            case .thumbnail(let id):
                return (.thumbnail(try await service.thumbnail(of: id)), nil)
            case .inspectInstallationFile(let template, _):
                guard let file else { throw XPCTransportError.malformedMessage("the request carries no file") }
                return (.installationFile(try await service.inspectInstallationFile(file, for: template)), nil)
            case .inspectDiskImage:
                guard let file else { throw XPCTransportError.malformedMessage("the request carries no file") }
                return (.diskImage(try await service.inspectDiskImage(file)), nil)
            case .offeredChecksum(let url):
                return (.offeredChecksum(try await service.offeredChecksum(for: url)), nil)
            case .storageEstimate(let template, let diskSize, let info, let imageURL, let image, let volume):
                let estimate = try await service.storageEstimate(
                    template: template, diskSize: diskSize, file: info, imageURL: imageURL, image: image,
                    volume: volume)
                return (.estimate(estimate), nil)
            case .cloneMachine(let request):
                return (.machine(try await service.cloneMachine(request)), nil)
            case .makeTemplate(let machine):
                return (.machine(try await service.makeTemplate(of: machine)), nil)
            case .removeTemplate(let machine):
                return (.machine(try await service.removeTemplate(of: machine)), nil)
            case .startMachine(let name, let options):
                return (.virtualMachine(try await service.startMachine(named: name, options: options)), nil)
            case .restartMachine(let name):
                return (.virtualMachine(try await service.restartMachine(named: name)), nil)
            case .deleteMachine(let name):
                try await service.deleteMachine(named: name)
                return (.done, nil)
            case .setMachineBackups(let included):
                try await service.setMachineBackups(included: included)
                return (.done, nil)
            case .createSnapshot(let machine, let name, let includingMemory, let force):
                let snapshot = try await service.createSnapshot(
                    of: machine, named: name, includingMemory: includingMemory, force: force)
                return (.snapshot(snapshot), nil)
            case .snapshotCodeSession(let machine, let agent):
                return (.snapshot(try await service.snapshotCodeSession(of: machine, agent: agent)), nil)
            case .listSnapshots(let machine, let includingReclaimableBytes):
                let snapshots = try await service.snapshots(
                    of: machine, includingReclaimableBytes: includingReclaimableBytes)
                return (.snapshots(snapshots), nil)
            case .revertSnapshot(let machine, let snapshot):
                return (.reverted(try await service.revert(machine, to: snapshot)), nil)
            case .deleteSnapshot(let machine, let snapshot, let force):
                try await service.deleteSnapshot(snapshot, of: machine, force: force)
                return (.done, nil)
            case .editSnapshot(let machine, let snapshot, let edit):
                return (.snapshot(try await service.editSnapshot(snapshot, of: machine, edit)), nil)
            case .snapshotScreen(let machine, let snapshot):
                return (.screen(try await service.snapshotScreen(snapshot, of: machine)), nil)
            case .resourceLimits(let machine):
                return (.resourceLimits(try await service.resourceLimits(of: machine)), nil)
            case .log(let source, let machine, let limit):
                return (.log(try await service.log(source, of: machine, limit: limit)), nil)
            case .events(let sequence, let machine, let wait):
                return (.events(try await service.events(after: sequence, of: machine, waiting: wait)), nil)
            case .startJob(let request, _):
                return (.job(try await jobs.startJob(request, media: source)), nil)
            case .surveyImport:
                guard let source else { throw XPCTransportError.malformedMessage("the request carries no files") }
                return (.importSurvey(try await service.surveyImport(source)), nil)
            case .writePreparationDisc:
                guard let file else { throw XPCTransportError.malformedMessage("the request carries no file") }
                try await service.writePreparationDisc(into: file.handle)
                return (.done, nil)
            case .job(let id, let wait):
                return (.job(try await jobs.job(id, waiting: wait)), nil)
            case .jobOutput(let id, let stream, let offset, let length, let wait):
                let chunk = try await jobs.jobOutput(id, stream: stream, at: offset, length: length, waiting: wait)
                return (.output(chunk), nil)
            case .cancelJob(let id):
                try await jobs.cancelJob(id)
                return (.done, nil)
            case .listJobs:
                return (.jobs(try await jobs.jobs()), nil)
            case .checkIn(let id, let worker):
                let assignment = try await coordinator.checkIn(id, worker: worker, control: try control(of: peer))
                return (.assignment(assignment), assignment.sharedNetwork.flatMap(networkObject))
            case .rejoin(let assignment, let state, let worker):
                let renewed = try await coordinator.rejoin(
                    assignment, state: state, worker: worker, control: try control(of: peer))
                return (.assignment(renewed), renewed.sharedNetwork.flatMap(networkObject))
            case .report(let report, let id):
                try await coordinator.report(report, for: id)
                return (.done, nil)
            case .reportProgress(let fraction, let id):
                try await coordinator.reportProgress(fraction, for: id)
                return (.done, nil)
            case .reportStep(let step, let worker, let id):
                try await coordinator.reportStep(step, worker: worker, for: id)
                return (.done, nil)
            case .reportSetUp(let notSet, let worker, let id):
                try await coordinator.reportSetUp(notSet, worker: worker, for: id)
                return (.done, nil)
            case .record(let event, let id):
                try await coordinator.record(event, for: id)
                return (.done, nil)
            case .guestAsks(let call, let worker, let id):
                return (.guestAnswer(try await coordinator.guestAsks(call, worker: worker, for: id)), nil)
            case .credentialRoutes(let gateway, let worker, let id):
                let routes = try await coordinator.credentialRoutes(gateway: gateway, worker: worker, for: id)
                return (.credentialRoutes(routes), nil)
            case .admitCredentialFlow(let sourcePort, let host, let worker, let id):
                try await coordinator.admitCredentialFlow(sourcePort: sourcePort, host: host, worker: worker, for: id)
                return (.done, nil)
            case .remoteViewEnded(let view, let end, let worker, let id):
                try await coordinator.remoteViewEnded(view, end, worker: worker, for: id)
                return (.done, nil)
            case .launcherApps(let id, let apps, let digest):
                return (.launcherIconsWanted(try await launched().launcherApps(apps, digest: digest, of: id)), nil)
            case .launcherIcon(let id, let icon, let pixels):
                try await launched().launcherIcon(icon, pixels: pixels, of: id)
                return (.done, nil)
            case .openLauncher(let id, let app):
                try await launched().openLauncher(of: app, on: id)
                return (.done, nil)
            // Only through `asDevice`, which serves it as the device it names.
            case .openRemoteView, .sessionUndo:
                throw Self.refusal(of: request, by: caller)
            case .remoteViewers(let sequence, let wait):
                return (.remoteViewers(try await viewHosting().viewers(after: sequence, waiting: wait)), nil)
            case .openAgentSession, .openRemoteAgentSession:
                return (.done, nil)
            case .remoteHello(let hello):
                let remote = try remoted()
                // Counted before its state is taken, so a machine network made meanwhile waits for it to follow.
                if peer.becomeHelper() {
                    await remote.helperConnected()
                    await peer.onEnd(remote.helperEnded)
                }
                return (.remoteHelper(try await remote.helper.helperHello(hello)), nil)
            case .remoteHelperState(let sequence, let wait):
                let remote = try remoted()
                // A helper that met a restarted osmatesd goes on with its wait.
                if peer.becomeHelper() {
                    await remote.helperConnected()
                    await peer.onEnd(remote.helperEnded)
                }
                return (.remoteHelper(try await remote.helper.helperState(after: sequence, waiting: wait)), nil)
            case .endRemoteSession(let id):
                try await remoted().helper.endRemoteSession(id)
                return (.done, nil)
            case .checkRemoteToken(let token):
                try await remoted().helper.checkRemoteToken(token)
                return (.done, nil)
            case .remoteStatus:
                return (.remoteStatus(try await remoted().service.remoteStatus()), nil)
            case .changeRemoteSettings(let change):
                return (.remoteStatus(try await remoted().service.changeRemoteSettings(change)), nil)
            case .remoteTokens:
                return (.remoteTokens(try await remoted().service.remoteTokens()), nil)
            case .createRemoteToken(let request):
                return (.remoteTokenCreated(try await remoted().service.createRemoteToken(request)), nil)
            case .revokeRemoteToken(let name):
                try await remoted().service.revokeRemoteToken(name)
                return (.done, nil)
            case .remoteConnections:
                return (.remoteConnections(try await remoted().service.remoteConnections()), nil)
            case .remoteDevices:
                return (.remoteDevices(try await remoted().devices.remoteDevices()), nil)
            case .unpairDevice(let name):
                return (.deviceReference(try await remoted().devices.unpairDevice(name)), nil)
            case .openPairingWindow:
                return (.pairingStatus(try await remoted().devices.openPairingWindow()), nil)
            case .pairingStatus(let sequence, let wait):
                return (.pairingStatus(try await remoted().devices.pairingStatus(after: sequence, waiting: wait)), nil)
            case .typePairingCode(let code):
                return (.pairingTyped(try await remoted().devices.typePairingCode(code)), nil)
            case .closePairingWindow:
                try await remoted().devices.closePairingWindow()
                return (.done, nil)
            case .connectRemoteMac(let request):
                let remote = try remoted()
                var client: AgentClient?
                if case .mcp = request.route {
                    client = process.flatMap(remote.clientAbove)
                }
                let (connection, socket) = try await remote.connect(request, client)
                // XPC sends a duplicate; osmatesd's copy closes with the handle once the reply is made.
                return (.remoteMacConnection(connection), try MessageEnvelope.attachment(for: socket))
            case .allowDeviceKey:
                return (.remoteStatus(try await remoted().devices.allowDeviceKey()), nil)
            case .renewDeviceKey:
                return (.deviceKeyRenewed(try await remoted().devices.renewDeviceKey()), nil)
            case .reportRemoteNetwork(let state):
                try await remoted().deviceHelper.reportNetwork(state)
                return (.done, nil)
            case .deviceKeyDone(let request, let outcome):
                try await remoted().deviceHelper.deviceKeyDone(request, outcome)
                return (.done, nil)
            case .askPairing(let ask):
                return (.pairingAnswer(try await remoted().deviceHelper.askPairing(ask)), nil)
            case .pairingAskEnded(let fingerprint):
                try await remoted().deviceHelper.pairingAskEnded(fingerprint)
                return (.done, nil)
            case .forgetPairedMac(let fingerprint):
                try await remoted().deviceHelper.forgetPairedMac(fingerprint)
                return (.done, nil)
            case .rememberRemoteMac(let mac):
                return (.remoteMac(try await remoted().deviceHelper.rememberRemoteMac(mac)), nil)
            case .remoteDialed(let dial, let outcome):
                try await remoted().deviceHelper.dialed(dial, outcome, socket: file?.handle)
                return (.done, nil)
            case .deviceConnection(let device, let route, let address, let opened):
                let remote = try remoted()
                let reference = try await remote.deviceHelper.deviceConnection(
                    device, route: route, address: address, opened: opened)
                await audit?.session(
                    AuditActor(device: reference), opened: opened,
                    detail: ["route": AuditValue(route.rawValue), "address": AuditValue(address)])
                return (.deviceReference(reference), nil)
            case .asDevice:
                return (.done, nil)
            case .invitePasskey:
                return (.passkeyInvite(try await passkeyService().invitePasskey()), nil)
            case .reportTailnet(let state):
                try await passkeyHelper().reportTailnet(state)
                return (.done, nil)
            case .registerPasskey(let registration):
                return (.deviceReference(try await passkeyHelper().registerPasskey(registration)), nil)
            // A sign-in starts the passkey's session in the trail, as a paired Mac's connection does.
            case .passkeySignedIn(let passkey, let count):
                let reference = try await passkeyHelper().passkeySignedIn(passkey, signCount: count)
                await audit?.session(AuditActor(device: reference), opened: true, detail: ["route": AuditValue("web")])
                return (.deviceReference(reference), nil)
            case .addPushSubscription(let passkey, let subscription):
                try await passkeyHelper().addPushSubscription(subscription, for: passkey)
                return (.done, nil)
            case .removePushSubscription(let passkey, let endpoint):
                try await passkeyHelper().removePushSubscription(endpoint, for: passkey)
                return (.done, nil)
            case .reportCloud(let state):
                try await cloudHelper().reportCloud(state)
                return (.done, nil)
            case .recordFunnel(let record):
                try await cloudHelper().recordFunnel(record)
                return (.done, nil)
            case .registerCloudClient(let registration):
                return (.cloudRegistered(try await cloudHelper().registerCloudClient(registration)), nil)
            case .cloudClient(let id):
                return (.cloudClient(try await cloudHelper().cloudClient(id)), nil)
            case .requestCloudConsent(let request):
                return (.cloudCode(try await cloudHelper().requestCloudConsent(request)), nil)
            case .cloudToken(let request):
                return (.cloudToken(try await cloudHelper().cloudToken(request)), nil)
            case .checkCloudToken(let token):
                return (.cloudAccess(try await cloudHelper().checkCloudToken(token)), nil)
            case .cloudGrants:
                return (.cloudGrants(try await cloudService().cloudGrants()), nil)
            case .revokeCloudGrant(let id):
                try await cloudService().revokeCloudGrant(id)
                return (.done, nil)
            case .cloudConsents(let sequence, let wait):
                return (.cloudConsents(try await cloudService().cloudConsents(after: sequence, waiting: wait)), nil)
            case .answerCloudConsent(let id, let allow):
                try await cloudService().answerCloudConsent(id, allow: allow)
                return (.done, nil)
            case .machineAccess:
                return (.access(try await access.machineAccess()), nil)
            case .acquireControl(let machine, let minutes, let wait):
                return (.lease(try await service.acquireControl(of: machine, minutes: minutes, waiting: wait)), nil)
            case .releaseControl(let machine):
                try await service.releaseControl(of: machine)
                return (.done, nil)
            case .personControl(let change, let machine):
                return (.lease(try await service.control(change, of: machine)), nil)
            case .undoAgentSession(let machine, let snapshot):
                return (.reverted(try await service.undoAgentSession(of: machine, expecting: snapshot)), nil)
            case .approvals(let sequence, let wait):
                return (.approvals(try await access.approvals(after: sequence, waiting: wait)), nil)
            case .answerApproval(let id, let answer):
                try await access.answer(id, with: answer)
                return (.done, nil)
            case .waitForApproval(let id, let wait):
                return (.approvalOutcome(try await access.waitForApproval(id, waiting: wait)), nil)
            case .permissions:
                return (.permissions(try await access.permissions()), nil)
            case .grant(let request):
                return (.grant(try await access.grant(request)), nil)
            case .revoke(let request):
                return (.count(try await access.revoke(request)), nil)
            case .setClientProfile(let request):
                return (.permissions(try await access.setClientProfile(request)), nil)
            case .bringBackStatus:
                return (.bringBack(await host.bringBackStatus()), nil)
            case .auditRecords(let query):
                return (.auditPage(try await reading().auditRecords(query)), nil)
            case .auditMachines:
                return (.auditMachines(try await reading().auditMachines()), nil)
            case .verifyAudit:
                return (.auditVerification(try await reading().verifyAudit()), nil)
            case .auditExportSchedule:
                return (.auditExportSchedule(try await exporting().auditExportSchedule()), nil)
            case .changeAuditExportSchedule(let change):
                return (.auditExportSchedule(try await exporting().changeAuditExportSchedule(change)), nil)
            case .recordings(let machine):
                return (.recordings(try await recorded().recordings(machine: machine)), nil)
            case .recordingIndex(let query):
                return (.recordingIndex(try await recorded().recordingIndex(query)), nil)
            case .notices(let sequence, let wait, let delivering):
                return (
                    .notices(try await noticed().notices(after: sequence, waiting: wait, delivering: delivering)), nil
                )
            case .handleNotice(let id, let sequence):
                try await noticed().handleNotice(id, sequence: sequence)
                return (.done, nil)
            case .daemonLog(let since, let limit):
                guard (1...Self.maximumDaemonLog).contains(limit) else {
                    throw ServiceError.invalidInput("osmatesd's log is read in 1 to \(Self.maximumDaemonLog) bytes.")
                }
                guard let daemonLog else { throw ServiceError.invalidInput("This osmatesd serves no log of its own.") }
                return (.log(try daemonLog(since, limit)), nil)
            case .credentials:
                return (.credentials(try await credentialed().credentials()), nil)
            case .addCredential(let request, let value):
                return (.credential(try await credentialed().addCredential(request, value: value)), nil)
            case .changeCredential(let name, let change, let value):
                return (.credential(try await credentialed().changeCredential(named: name, change, value: value)), nil)
            case .removeCredential(let name):
                return (.credential(try await credentialed().removeCredential(named: name)), nil)
            case .grantCredential(let request):
                return (.credential(try await credentialed().grantCredential(request)), nil)
            case .revokeCredential(let name, let machines):
                return (.credential(try await credentialed().revokeCredential(named: name, from: machines)), nil)
            case .trustCredentialAuthority(let machine, let remove):
                return (
                    .credentialTrust(try await credentialed().trustCredentialAuthority(on: machine, remove: remove)),
                    nil
                )
            case .edition:
                guard let editions else { throw ServiceError.invalidInput("This osmatesd decides no edition.") }
                return (.edition(try await editions.entitlement()), nil)
            case .managedPolicy:
                return (.managedPolicy(try await policy?.managedPolicy() ?? .unmanaged), nil)
            case .account:
                return (.account(try await account.accountStatus()), nil)
            case .beginBrowserSignIn:
                return (.accountBrowserSignIn(try await account.beginBrowserSignIn()), nil)
            case .finishBrowserSignIn(let flow, let callback):
                return (.account(try await account.finishBrowserSignIn(flow, callback: callback)), nil)
            case .beginDeviceCode:
                return (.accountDeviceCode(try await account.beginDeviceCode()), nil)
            case .deviceCodeOutcome(let flow, let wait):
                return (.accountDeviceCodeOutcome(try await account.deviceCodeOutcome(flow, waitingUpTo: wait)), nil)
            case .cancelSignIn(let flow):
                try await account.cancelSignIn(flow)
                return (.done, nil)
            case .signOutAccount(let removeThisMac):
                return (.account(try await account.signOut(removingThisMac: removeThisMac)), nil)
            case .accountMacs:
                return (.accountMacs(try await account.macs()), nil)
            case .teamReport:
                return (.teamReport(try await teamReports?.teamReport() ?? .none), nil)
            case .removeAccountMac(let id):
                try await account.removeMac(id)
                return (.done, nil)
            case .refreshAccount:
                return (.account(try await account.refresh()), nil)
            case .importAccountFile(let file):
                return (.account(try await account.importFile(file)), nil)
            case .ciRunners:
                return (.ciRunners(try await runners().ciRunners()), nil)
            case .addCIRunner(let pool):
                return (.ciRunner(try await runners().addCIRunner(pool)), nil)
            case .removeCIRunner(let name):
                return (.ciRunner(try await runners().removeCIRunner(named: name)), nil)
            case .imageRepositories:
                return (.imageRepositories(try await organizationImages().imageRepositories()), nil)
            case .setImageRepositories(let repositories):
                return (.imageRepositories(try await organizationImages().setImageRepositories(repositories)), nil)
            case .organizationImages(let credentials):
                let listing = try await organizationImages().organizationImages(credentials: credentials)
                return (.organizationImages(listing), nil)
            case .startAtLogin:
                guard let startAtLogin else {
                    throw ServiceError.invalidInput("This osmatesd starts no machine at login.")
                }
                await startAtLogin()
                return (.done, nil)
            }
        } catch let error as ServiceError {
            return (.failure(error), nil)
        } catch {
            Self.logger.error("Rejected a request: \(String(describing: error), privacy: .public)")
            return (.rejected(String(describing: error)), nil)
        }
    }
}

extension Router {
    static let maximumDaemonLog = 1 << 20

    // An agent's session is told what it may not do; anything else is a program that should not have asked.
    static func refusal(of request: DaemonRequest, by caller: DaemonCaller) -> ServiceError {
        let name = request.caseName
        guard caller == .agent else {
            return .invalidInput("osmatesd does not take \(name) from the \(caller.rawValue).")
        }
        return .notPermitted(PermissionDenial(operation: name, reason: .personOnly))
    }

    private func launched() throws -> any LauncherCatalog {
        guard let launchers else { throw ServiceError.guestFeatureUnavailable("This osmatesd writes no launchers.") }
        return launchers
    }

    private func remoted() throws -> DaemonListener.Remote {
        guard let remote else { throw ServiceError.remoteUnavailable("this osmatesd serves no Remote") }
        return remote
    }

    private func viewHosting() throws -> any RemoteViewHosting {
        guard let views = try remoted().views else {
            throw ServiceError.remoteUnavailable("this osmatesd serves no views to paired Macs")
        }
        return views
    }

    private func passkeyService() throws -> any RemotePasskeyService {
        guard let passkeys = try remoted().passkeys else {
            throw ServiceError.remoteUnavailable("this osmatesd serves no browser at the tailnet name")
        }
        return passkeys
    }

    private func cloudService() throws -> any CloudClientService {
        guard let cloud = try remoted().cloud else {
            throw ServiceError.remoteUnavailable("this osmatesd serves no cloud clients")
        }
        return cloud
    }

    private func cloudHelper() throws -> any CloudClientHelperService {
        guard let helper = try remoted().cloudHelper else {
            throw ServiceError.remoteUnavailable("this osmatesd serves no cloud clients")
        }
        return helper
    }

    private func passkeyHelper() throws -> any RemotePasskeyHelperService {
        guard let helper = try remoted().passkeyHelper else {
            throw ServiceError.remoteUnavailable("this osmatesd serves no browser at the tailnet name")
        }
        return helper
    }

    // Recorded by the device, never by the helper (ADR-0151 points 1 and 7, ADR-0174).
    private func serveAsDevice(_ device: RemoteDeviceID, _ asked: DaemonRequest, from peer: Peer) async
        -> (DaemonReply, xpc_object_t?)
    {
        do {
            guard peer.caller == .remote else { throw Self.refusal(of: .asDevice(device, asked), by: peer.caller) }
            let reference = try await remoted().pairedReference(device)
            guard asked.allowedCallers.contains(.device) else {
                throw ServiceError.deviceNotAllowed("\(Self.asker(device)) may not ask for \(asked.caseName)")
            }
            let inner = try Self.deviceRequest(asked, of: device)
            let actor = AuditActor(device: reference)
            var ticket: AuditTicket?
            if let call = inner.auditCall(by: .device), let audit {
                ticket = try await audit.begin(call, by: actor, tool: nil)
            }
            let reply: DaemonReply
            var attachment: xpc_object_t?
            switch inner {
            // XPC sends a duplicate; osmatesd's copy closes with the handle once the reply is made (ADR-0084 point 10).
            case .openRemoteView(let machine):
                do {
                    let (opened, socket) = try await viewHosting().openRemoteView(of: machine, for: reference)
                    attachment = try MessageEnvelope.attachment(for: socket)
                    reply = .remoteView(opened)
                } catch let error as ServiceError {
                    reply = .failure(error)
                }
            // Typed from the password this Mac keeps (ADR-0034); a device never sends one.
            case .signIn(let machine, let assumingLocked):
                do {
                    reply = .verification(try await person.service.signIn(machine, assumingLocked: assumingLocked))
                } catch let error as ServiceError {
                    reply = .failure(error)
                }
            case .personControl(let change, let machine):
                do {
                    reply = .lease(try await person.service.control(change, of: machine))
                } catch let error as ServiceError {
                    reply = .failure(error)
                }
            case .sessionUndo(let machine):
                do {
                    let info = try await person.service.info(of: machine, includingSpace: false)
                    reply = .sessionUndo(
                        info.sessionSnapshot.map {
                            RemoteSessionUndo(
                                $0,
                                savedFirst: info.configuration?.savedBeforeRevert(
                                    state: info.status.state, pauseReason: info.status.pauseReason))
                        })
                } catch let error as ServiceError {
                    reply = .failure(error)
                }
            case .undoAgentSession(let machine, let snapshot):
                do {
                    reply = .reverted(try await person.service.undoAgentSession(of: machine, expecting: snapshot))
                } catch let error as ServiceError {
                    reply = .failure(error)
                }
            case .startMachine(let machine, let options):
                do {
                    reply = .virtualMachine(try await person.service.startMachine(named: machine, options: options))
                } catch let error as ServiceError {
                    reply = .failure(error)
                }
            case .stop(let id, _, let workspace, _):
                do {
                    reply = .stopped(
                        workspaceDiff: try await person.service.stop(
                            id, force: false, workspace: workspace, discardingMemory: false))
                } catch let error as ServiceError {
                    reply = .failure(error)
                }
            case .suspendMachine(let machine):
                do {
                    reply = .virtualMachine(try await person.service.suspendMachine(named: machine))
                } catch let error as ServiceError {
                    reply = .failure(error)
                }
            case .library(let includingSpace):
                reply = .library(try await person.service.library(includingSpace: includingSpace))
            case .approvals(let sequence, let wait):
                reply = .approvals(try await person.access.approvals(after: sequence, waiting: wait))
            case .answerApproval(let id, let answer):
                do {
                    try await person.access.answer(id, with: answer)
                    reply = .done
                } catch let error as ServiceError {
                    reply = .failure(error)
                }
            default:
                throw ServiceError.deviceNotAllowed("\(Self.asker(device)) may not ask for \(inner.caseName)")
            }
            if let ticket {
                let (outcome, detail) = reply.auditOutcome(keepingText: inner.keepsErrorText)
                await audit?.end(ticket, outcome, detail: detail)
            }
            return (reply, attachment)
        } catch let error as ServiceError {
            return (.failure(error), nil)
        } catch {
            return (.rejected(String(describing: error)), nil)
        }
    }

    // A device's start opens no window on this Mac, and its stop only shuts down (ADR-0174).
    static func deviceRequest(_ asked: DaemonRequest, of device: RemoteDeviceID) throws -> DaemonRequest {
        if case .stop(_, let force, let workspace, let discarding) = asked, force || discarding || workspace != .take {
            throw ServiceError.deviceNotAllowed("\(asker(device)) only shuts a machine down")
        }
        if case .startMachine(let machine, _) = asked {
            return .startMachine(named: machine, options: StartOptions(opensWindow: false))
        }
        return asked
    }

    static func asker(_ device: RemoteDeviceID) -> String {
        device.isPasskey ? "a browser" : "a paired Mac"
    }

    // The caller is shared with every XPC session that takes the session back (ADR-0150 point 9).
    private func openRemote(_ hello: RemoteAgentHello, from peer: Peer, isFirst: Bool) async throws
        -> RemoteAgentSession
    {
        guard isFirst else {
            throw ServiceError.invalidInput("An agent's session opens with the connection's first message.")
        }
        let remote = try remoted()
        agentInputs.helloBegan()
        defer { agentInputs.helloAnswered() }
        let (services, info, detached) = try await remote.open(hello)
        await peer.onEnd(detached)
        if let session = services.session {
            let audit = audit
            let record: @Sendable () async -> Void = {
                await audit?.session(AuditActor(agent: session), opened: true, detail: Self.detail(of: session))
            }
            guard let input = await agentInputs.join(session, sessions: services.sessions, record: record) else {
                throw ServiceError.notPermitted(
                    PermissionDenial(operation: "an agent's session", reason: .sessionEnded))
            }
            peer.share(input)
        }
        peer.agent.withLock { $0 = services }
        return info
    }

    private func credentialed() throws -> any CredentialService {
        guard let credentials else { throw ServiceError.invalidInput("This osmatesd keeps no credentials.") }
        return credentials
    }

    private func runners() throws -> any CIRunnerService {
        guard let ciRunners else { throw ServiceError.invalidInput("This osmatesd runs no CI runners.") }
        return ciRunners
    }

    private func organizationImages() throws -> any OrganizationImageService {
        guard let images else { throw ServiceError.invalidInput("This osmatesd lists no images.") }
        return images
    }

    private func exporting() throws -> any AuditExportService {
        guard let auditExports else { throw ServiceError.invalidInput("This osmatesd exports no audit trail.") }
        return auditExports
    }

    private func reading() throws -> any AuditService {
        guard let auditing else { throw ServiceError.auditUnavailable("this osmatesd keeps no audit trail") }
        return auditing
    }

    private func recorded() throws -> any RecordingService {
        guard let recordings else { throw ServiceError.invalidInput("This osmatesd keeps no recordings.") }
        return recordings
    }

    private func noticed() throws -> any NoticeService {
        guard let notices else { throw ServiceError.invalidInput("This osmatesd keeps no notices.") }
        return notices
    }

    private func control(of peer: Peer) throws -> any MachineControl {
        guard let control = peer.control(build: build, networkObject: networkObject) else {
            throw XPCTransportError.malformedMessage("the worker has no session")
        }
        return control
    }

    // The app drains, a worker of another build announces itself, any program reads (ADR-0093 point 4).
    private func handleBootstrap(_ name: String, _ pending: PendingReply, from peer: Peer) {
        let request = BootstrapRequest(name: name, message: pending.message)
        Task {
            pending.message.reply(await reply(to: request, from: peer))
        }
    }

    // Drains from the app, announcements from the worker, sessions from osmates-remoted (ADR-0093, ADR-0150).
    func reply(to request: BootstrapRequest, from peer: Peer) async -> XPCDictionary {
        let (host, build, role) = (host, build, peer.role)
        if role == .app {
            await host.noteAppRequest()
        }
        switch UpdateBootstrap.Message(rawValue: request.name) {
        case .identity:
            return BootstrapMessages.identity(await host.identity(), build: build)
        case .plan:
            return BootstrapMessages.plan(await host.plan(), build: build)
        case .drain where role == .app:
            guard let drain = request.drain else {
                return BootstrapMessages.refused("The drain names no application.", build: build)
            }
            // A finish with nobody at the Mac is Pro's, refused before anything drains (ADR-0164).
            if drain.unattended, let editions {
                do {
                    try await editions.require(.unattendedUpdate, .add)
                } catch {
                    let reason = (error as? ServiceError)?.description ?? String(describing: error)
                    return BootstrapMessages.refused("\(reason) Finish the update in OSMates.", build: build)
                }
            }
            let ticket = try? await audit?.begin(
                AuditCall(op: "updateDrain", detail: AuditDetail.drain(drain.choices)), by: AuditActor(kind: .app),
                tool: nil)
            do {
                let plan = try await host.drain(drain.choices, application: drain.application, caller: request.sender)
                await audit?.end(ticket, .ok, detail: [:])
                return BootstrapMessages.plan(plan, build: build)
            } catch {
                let reason = (error as? ServiceError)?.description ?? String(describing: error)
                await audit?.end(ticket, AuditOutcome(.failed, error: "drain", text: reason), detail: [:])
                return BootstrapMessages.refused(reason, build: build)
            }
        case .remoteHandoff where role == .remote:
            guard let remote else {
                return BootstrapMessages.refused("This osmatesd serves no Remote.", build: build)
            }
            try? await remote.helper.handOff(request.remoteSessions)
            return BootstrapMessages.identity(await host.identity(), build: build)
        case .foreignWorker where role == .worker:
            guard let worker = request.worker, let session = peer.session.withLock({ $0 }) else {
                return BootstrapMessages.refused("The announcement names no machine.", build: build)
            }
            await host.announce(worker, control: XPCForeignControl(session: session, build: build))
            return BootstrapMessages.identity(await host.identity(), build: build)
        default:
            return BootstrapMessages.refused(
                "osmatesd takes no \(request.name) from the \(role.rawValue).", build: build)
        }
    }
}

// What a bootstrap message asks, read before the task that answers it, since the message is not Sendable.
struct BootstrapRequest: Sendable {
    let name: String
    let sender: String
    let drain: BootstrapMessages.DrainRequest?
    let worker: ForeignWorker?
    let remoteSessions: [RemoteDetachedSession]

    init(name: String, message: XPCDictionary) {
        self.name = name
        sender = message[UpdateBootstrap.buildKey] ?? ""
        drain = BootstrapMessages.drainRequest(from: message)
        worker = BootstrapMessages.foreignWorker(from: message)
        remoteSessions = BootstrapMessages.remoteHandoff(from: message)
    }
}

// osmatesd's end of a worker of another build, which takes only the bootstrap's `end` (ADR-0093 point 14).
struct XPCForeignControl: ForeignControl {
    let session: XPCSession
    let build: String

    func end(_ way: QuitWay) async throws {
        let message = XPCDictionaryBox(dictionary: BootstrapMessages.end(way, build: build))
        do {
            try await session.bootstrap(message.dictionary) { reply in
                guard BootstrapMessages.name(of: reply) == UpdateBootstrap.Message.ending.rawValue else {
                    throw BootstrapMessages.failure(of: reply)
                }
            }
        } catch XPCTransportError.rejected(let reason) {
            throw ServiceError.controlFailed(reason)
        } catch let error as XPCTransportError {
            throw ServiceError.controlFailed(String(describing: error))
        }
    }
}
