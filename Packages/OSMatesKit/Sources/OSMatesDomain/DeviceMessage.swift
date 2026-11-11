import Foundation

// Why a Mac refused the other: a ServiceError's code, its words, and the device protocol's version it speaks.
public struct DeviceRefusal: Codable, Hashable, Sendable {
    public var code: String
    public var message: String
    public var version: Int?
    // A view refused for this reason, with the machine's name as the message, so the viewing Mac words it (ADR-0174).
    public var viewReason: RemoteViewReason?

    public init(code: String, message: String, version: Int? = nil, viewReason: RemoteViewReason? = nil) {
        self.code = code
        self.message = message
        self.version = version
        self.viewReason = viewReason
    }

    var isWithinBounds: Bool {
        code.utf8.count <= 64 && message.utf8.count <= 2048 && version.map { (1...1000).contains($0) } ?? true
    }
}

// The client commits to its nonce before it sees the host's (ADR-0151 point 4).
public enum PairingMessage: Codable, Hashable, Sendable {
    // Client to host.
    case hello(name: String, commitment: PairingCommitment)
    case reveal(PairingNonce)
    case kept(Bool)
    // Host to client.
    case nonce(PairingNonce, host: String)
    // The person typed the client's code on the host, which pinned the client's key as `as`.
    case paired(as: String)
    case refused(DeviceRefusal)

    public var isWithinBounds: Bool {
        switch self {
        case .hello(let name, _): DeviceName.checked(name) != nil
        case .nonce(_, let host): DeviceName.checked(host) != nil
        case .paired(let name): DeviceName.checked(name) != nil
        case .refused(let refusal): refusal.isWithinBounds
        case .reveal, .kept: true
        }
    }
}

// A machine of a paired Mac, read only: its state and who drives it.
public struct RemoteMachine: Codable, Hashable, Sendable, Identifiable {
    public var id: VirtualMachineID
    public var name: String
    public var state: VirtualMachineState
    public var system: GuestOperatingSystem?
    public var control: ControlSummary?
    // Which keys Send Keys offers (ADR-0048, ADR-0175); nil for a machine started from a spec file.
    public var engine: VirtualMachineEngineKind?
    public var acceleratedGraphics: Bool?

    public init(
        id: VirtualMachineID, name: String, state: VirtualMachineState, system: GuestOperatingSystem? = nil,
        control: ControlSummary? = nil, engine: VirtualMachineEngineKind? = nil, acceleratedGraphics: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.system = system
        self.control = control
        self.engine = engine
        self.acceleratedGraphics = acceleratedGraphics
    }

    public init(_ listed: ListedMachine) {
        self.init(
            id: listed.id, name: listed.status.name, state: listed.status.state,
            system: listed.configuration?.operatingSystem, control: listed.status.control,
            engine: listed.configuration?.engine, acceleratedGraphics: listed.configuration?.acceleratedGraphics)
    }

    var isWithinBounds: Bool {
        name.utf8.count <= 1024 && (control.map { $0.holder.utf8.count <= 1024 && $0.name.utf8.count <= 1024 } ?? true)
    }
}

// From a paired Mac's window (ADR-0151 point 1).
public enum RemoteMachinePower: String, Codable, Hashable, Sendable, CaseIterable {
    case start
    case shutDown
    case suspend
}

// For the question the paired Mac asks as the machine's window does (ADR-0079).
public struct RemoteSessionUndo: Codable, Hashable, Sendable {
    public var snapshot: UUID
    public var createdAt: Date
    public var agent: String?
    public var savedFirst: SavedBeforeRevert?

    public init(snapshot: UUID, createdAt: Date, agent: String?, savedFirst: SavedBeforeRevert?) {
        self.snapshot = snapshot
        self.createdAt = createdAt
        self.agent = agent
        self.savedFirst = savedFirst
    }

    public init(_ record: SnapshotRecord, savedFirst: SavedBeforeRevert?) {
        self.init(
            snapshot: record.id, createdAt: record.createdAt, agent: record.session?.clientName,
            savedFirst: savedFirst)
    }

    var isWithinBounds: Bool {
        guard (agent?.utf8.count ?? 0) <= 1024 else { return false }
        guard case .nothing(let reason) = savedFirst else { return true }
        switch reason {
        case .person, .hostAsleep: return true
        case .volumeFull(let path), .volumeLow(let path, _): return path.utf8.count <= 4096
        case .tpmStateUnsaved(let path, let why): return path.utf8.count <= 4096 && why.utf8.count <= 2048
        }
    }
}

// `/v1/events`, host to client: the machines, the person's questions and what came of an answer.
public enum DeviceEvent: Codable, Hashable, Sendable {
    case opened(host: String)
    case machines([RemoteMachine])
    case questions([ApprovalRequest])
    // Every question the host knew came before; an open one shown earlier and not among them is gone.
    case caughtUp
    case answered(ApprovalID, failure: String?)
    // What came of a Sign In the device asked for (ADR-0174).
    case signedIn(machine: String, status: Verification.Status?, failure: String?)
    // What came of Take Control, Resume Agent or End Agent Session the device asked for (ADR-0174).
    case controlled(machine: String, change: PersonControl, failure: String?)
    case sessionUndo(machine: String, undo: RemoteSessionUndo?, failure: String?)
    // A refusal keeps its code, so a newer snapshot asks the person again.
    case undone(machine: String, snapshot: UUID, failure: DeviceRefusal?)
    case powered(machine: String, action: RemoteMachinePower, failure: String?)
    case refused(DeviceRefusal)

    public var isWithinBounds: Bool {
        switch self {
        case .opened(let host): DeviceName.checked(host) != nil
        case .signedIn(let machine, _, let failure), .controlled(let machine, _, let failure),
            .powered(let machine, _, let failure):
            machine.utf8.count <= DeviceProtocol.maximumMachineName && (failure?.utf8.count ?? 0) <= 2048
        case .sessionUndo(let machine, let undo, let failure):
            machine.utf8.count <= DeviceProtocol.maximumMachineName && (failure?.utf8.count ?? 0) <= 2048
                && (undo?.isWithinBounds ?? true) && !(undo != nil && failure != nil)
        case .undone(let machine, _, let failure):
            machine.utf8.count <= DeviceProtocol.maximumMachineName && (failure?.isWithinBounds ?? true)
        case .machines(let machines):
            machines.count <= DeviceProtocol.maximumMachines && machines.allSatisfy(\.isWithinBounds)
        case .questions(let questions): questions.count <= DeviceProtocol.maximumQuestions
        case .answered(_, let failure): (failure?.utf8.count ?? 0) <= 2048
        case .refused(let refusal): refusal.isWithinBounds
        case .caughtUp: true
        }
    }
}

// `/v1/events`, client to host: an answer, recorded on the host by the device (ADR-0151 point 7).
public enum DeviceEventRequest: Codable, Hashable, Sendable {
    case answer(ApprovalID, ApprovalAnswer)
    // Sign In a macOS or Windows machine from the password the host keeps, typed by osmatesd (ADR-0034, ADR-0174).
    case signIn(machine: String, assumingLocked: Bool)
    // Take Control, Resume Agent or End Agent Session, as the machine's window does them (ADR-0085, ADR-0174).
    case control(machine: String, change: PersonControl)
    // What Undo Agent Session returns to, then the revert to that snapshot alone (ADR-0079).
    case sessionUndo(machine: String)
    case undoAgentSession(machine: String, expecting: UUID)
    case power(machine: String, action: RemoteMachinePower)

    public var isWithinBounds: Bool {
        switch self {
        case .signIn(let machine, _), .control(let machine, _), .sessionUndo(let machine),
            .undoAgentSession(let machine, _), .power(let machine, _):
            (1...DeviceProtocol.maximumMachineName).contains(machine.utf8.count)
        case .answer(_, .deny): true
        case .answer(_, .allow(_, let scopes, let folder, _)):
            scopes.count <= AgentScope.allCases.count && (folder?.utf8.count ?? 0) <= 4096
        }
    }
}

// `/v1/mcp`: the client opens, the host answers with its session, then each frame is one MCP line.
public enum DeviceMCPControl: Codable, Hashable, Sendable {
    case open(DeviceMCPHello)
    case opened(session: RemoteSessionID, host: String)
    case refused(DeviceRefusal)

    public var isWithinBounds: Bool {
        switch self {
        case .open(let hello): hello.checked != nil
        case .opened(_, let host): DeviceName.checked(host) != nil
        case .refused(let refusal): refusal.isWithinBounds
        }
    }
}

// `/v1/view`: the host's first frame, as text, then binary view messages both ways (ADR-0174).
public enum DeviceViewControl: Codable, Hashable, Sendable {
    case opened(host: String)
    case refused(DeviceRefusal)

    public var isWithinBounds: Bool {
        switch self {
        case .opened(let host): DeviceName.checked(host) != nil
        case .refused(let refusal): refusal.isWithinBounds
        }
    }
}

// On the socket between osmates-remoted and the app or `osmates remote pair --to`, one JSON object a line.
public enum PairingProgress: Codable, Hashable, Sendable {
    // Helper to app: both Macs show `code`; the host's person types it there.
    case code(String, host: String, fingerprint: DeviceFingerprint)
    // The host said it paired with this Mac as `as`; the person confirms it here.
    case hostPaired(host: String, as: String)
    case kept(RemoteMac)
    // This Mac's own words for why it ended.
    case failed(String)
    // The host refused, or speaks another version: a ServiceError's code, which the app and the command line explain.
    case refused(DeviceRefusal)
    // App to helper.
    case keep(Bool)
}

// Fuzzed as `device-message` and `pairing-message` (ADR-0103).
public enum DeviceFrames {
    public enum Problem: Error, Hashable, Sendable {
        case tooLarge
        case malformed
        case outOfBounds
    }

    public static func encode(_ value: some Encodable) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        // Every value here encodes.
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from data: Data, limit: Int) throws(Problem)
        -> Value
    {
        guard data.count <= limit else { throw .tooLarge }
        guard String(data: data, encoding: .utf8) != nil, data.first == UInt8(ascii: "{") else { throw .malformed }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(Value.self, from: data)
        } catch {
            throw .malformed
        }
    }

    public static func pairing(_ data: Data) throws(Problem) -> PairingMessage {
        let message = try decode(PairingMessage.self, from: data, limit: DeviceProtocol.maximumFrame)
        guard message.isWithinBounds else { throw .outOfBounds }
        return message
    }

    public static func event(_ data: Data) throws(Problem) -> DeviceEvent {
        let event = try decode(DeviceEvent.self, from: data, limit: DeviceProtocol.maximumFrame)
        guard event.isWithinBounds else { throw .outOfBounds }
        return event
    }

    public static func eventRequest(_ data: Data) throws(Problem) -> DeviceEventRequest {
        let request = try decode(DeviceEventRequest.self, from: data, limit: DeviceProtocol.maximumFrame)
        guard request.isWithinBounds else { throw .outOfBounds }
        return request
    }

    public static func mcpControl(_ data: Data) throws(Problem) -> DeviceMCPControl {
        let control = try decode(DeviceMCPControl.self, from: data, limit: DeviceProtocol.maximumFrame)
        guard control.isWithinBounds else { throw .outOfBounds }
        return control
    }

    public static func viewControl(_ data: Data) throws(Problem) -> DeviceViewControl {
        let control = try decode(DeviceViewControl.self, from: data, limit: DeviceProtocol.maximumFrame)
        guard control.isWithinBounds else { throw .outOfBounds }
        return control
    }

    public static func progress(_ data: Data) throws(Problem) -> PairingProgress {
        try decode(PairingProgress.self, from: data, limit: DeviceProtocol.maximumFrame)
    }

    // An MCP frame passes on only as one line of UTF-8 JSON within the cap; the helper reads nothing else of it.
    public static func isMCPLine(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= DeviceProtocol.maximumLine,
            !data.contains(UInt8(ascii: "\n")), !data.contains(UInt8(ascii: "\r")),
            String(data: data, encoding: .utf8) != nil
        else { return false }
        return (try? JSONSerialization.jsonObject(with: data, options: [])) != nil
    }
}
