import Foundation

// What every failure a client shows says: what failed, what to do, and up to two steps OSMates can take for the reader,
// which each surface runs its own way (ADR-0104).
public struct Explanation: Codable, Hashable, Sendable, CustomStringConvertible, HostTextConvertible {
    // The service error's case, as the audit trail records it; nil for an error of no case.
    public var code: String?
    // No OSMates command, flag, tool or argument in the words: running one is an action. The Mac's and the guest's
    // commands are content. What the guest said stays a guest piece, which each surface marks its way (ADR-0102).
    public var problem: HostText
    public var suggestion: String?
    public var actions: [RecoveryAction]
    public var kind: ProblemKind

    public static let maximumActions = 2

    public init(
        code: String? = nil, problem: HostText, suggestion: String? = nil, actions: [RecoveryAction] = [],
        kind: ProblemKind = .failed
    ) {
        self.code = code
        self.problem = problem
        self.suggestion = suggestion
        self.actions = Array(actions.prefix(Self.maximumActions))
        self.kind = kind
    }

    public init(
        code: String? = nil, problem: String, suggestion: String? = nil, actions: [RecoveryAction] = [],
        kind: ProblemKind = .failed
    ) {
        self.init(code: code, problem: HostText(host: problem), suggestion: suggestion, actions: actions, kind: kind)
    }

    public var text: HostText {
        guard let suggestion, !suggestion.isEmpty else { return problem }
        return problem.isEmpty ? HostText(host: suggestion) : problem + " \(host: suggestion)"
    }

    public var description: String {
        text.description
    }

    public static let formKey: CodingUserInfoKey = {
        guard let key = CodingUserInfoKey(rawValue: "com.osmates.explanation") else {
            preconditionFailure("CodingUserInfoKey takes any string")
        }
        return key
    }()

    private enum CodingKeys: String, CodingKey {
        case code, problem, suggestion, actions, kind
    }

    private struct ErrorObject: Decodable {
        var code: String?
        var kind: ProblemKind
        var message: String
    }

    public init(from decoder: any Decoder) throws {
        if PublishedJSON.reads(decoder) {
            let object = try ErrorObject(from: decoder)
            self.init(code: object.code, problem: HostText(host: object.message), kind: object.kind)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            code: try container.decodeIfPresent(String.self, forKey: .code),
            problem: try container.decode(HostText.self, forKey: .problem),
            suggestion: try container.decodeIfPresent(String.self, forKey: .suggestion),
            actions: try container.decode([RecoveryAction].self, forKey: .actions),
            kind: try container.decode(ProblemKind.self, forKey: .kind))
    }

    // In the API's JSON, its surface's error object (ADR-0169).
    public func encode(to encoder: any Encoder) throws {
        if let form = encoder.userInfo[Self.formKey] as? any ExplanationForm {
            try form.encode(self, to: encoder)
            return
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(code, forKey: .code)
        try container.encode(problem, forKey: .problem)
        try container.encodeIfPresent(suggestion, forKey: .suggestion)
        try container.encode(actions, forKey: .actions)
        try container.encode(kind, forKey: .kind)
    }
}

// How a surface writes an explanation in the API's JSON: the command line's error object or MCP's.
public protocol ExplanationForm: Sendable {
    func encode(_ explanation: Explanation, to encoder: any Encoder) throws
}

public enum ProblemKind: String, CaseIterable, Codable, Hashable, Sendable {
    case failed
    // The same request can work later with nothing changed.
    case temporary
    // What was given is wrong: a file, an image, a request's value or a frame the display has left (ADR-0108); the
    // same request fails until it changes.
    case wrongInput
}

// A step OSMates can take for the reader of a failure (ADR-0104).
public enum RecoveryAction: Codable, Hashable, Sendable {
    case start(machine: String, withoutNetwork: Bool, queue: Bool)
    // Discards the saved memory, then starts the machine from its disk: in macOS Recovery when `inRecovery` (ADR-0237).
    case startFromDisk(machine: String, inRecovery: Bool = false)
    case shutDown(machine: String)
    // With the kind of file to hand over, when the creation needs one.
    case resumeCreation(name: String, file: InstallationFileKind?)
    case delete(name: String)
    // `locked` when the guest said its screen is locked, which a macOS guest cannot tell by itself (ADR-0034).
    case signIn(machine: String, locked: Bool)
    case setPassword(machine: String)
    case renewHostKey(machine: String)
    case snapshotWithoutMemory(machine: String)
    case pushWorkspace(machine: String)
    case listImages
    case openPage(OSMatesLink)
    // System Settings > General > Login Items & Extensions, where osmatesd waits for the person (ADR-0106).
    case openLoginItems
    case captureScreen(machine: String)
    // The same disc change, forced past a guest that holds its disc (ADR-0152).
    case changeDiscAnyway(machine: String, DiscChange)
    // An ISO the reader chooses, into drive 1 of a machine that has nothing else to start from (ADR-0204).
    case insertDisc(machine: String)
    // What this Mac runs and its account, in Settings > Account and `osmates account` (ADR-0164).
    case accountSettings
    // The firmware update again, without asking Windows to suspend BitLocker first (ADR-0172).
    case updateFirmwareWithoutAgent(machine: String)
    // Back to a snapshot, as before a change that went wrong (ADR-0172).
    case revert(machine: String, snapshot: SnapshotReference)
    // A shut-down and then a compaction of the machine's disk, which the person runs (ADR-0053).
    case compactDisk(machine: String)
    // The same step on a running Windows machine whose disk may stall it, forced (ADR-0053).
    case goAheadWhileRunning(machine: String, FragmentedDiskStep)

    enum OpenPageCodingKeys: String, CodingKey { case _0 = "link" }
    enum ChangeDiscAnywayCodingKeys: String, CodingKey {
        case machine
        case _1 = "change"
    }
    enum GoAheadWhileRunningCodingKeys: String, CodingKey {
        case machine
        case _1 = "step"
    }

    public enum Kind: String, CaseIterable, Codable, Hashable, Sendable {
        case start, startFromDisk, shutDown, resumeCreation, delete, signIn, setPassword, renewHostKey
        case snapshotWithoutMemory, pushWorkspace, listImages, openPage, openLoginItems, captureScreen
        case changeDiscAnyway, insertDisc, accountSettings, updateFirmwareWithoutAgent, revert
        case compactDisk, goAheadWhileRunning
    }

    public var kind: Kind {
        switch self {
        case .start: .start
        case .startFromDisk: .startFromDisk
        case .shutDown: .shutDown
        case .resumeCreation: .resumeCreation
        case .delete: .delete
        case .signIn: .signIn
        case .setPassword: .setPassword
        case .renewHostKey: .renewHostKey
        case .snapshotWithoutMemory: .snapshotWithoutMemory
        case .pushWorkspace: .pushWorkspace
        case .listImages: .listImages
        case .openPage: .openPage
        case .openLoginItems: .openLoginItems
        case .captureScreen: .captureScreen
        case .changeDiscAnyway: .changeDiscAnyway
        case .insertDisc: .insertDisc
        case .accountSettings: .accountSettings
        case .updateFirmwareWithoutAgent: .updateFirmwareWithoutAgent
        case .revert: .revert
        case .compactDisk: .compactDisk
        case .goAheadWhileRunning: .goAheadWhileRunning
        }
    }

    public var machineName: String? {
        switch self {
        case .start(let name, _, _), .startFromDisk(let name, _), .shutDown(let name), .signIn(let name, _),
            .setPassword(let name), .renewHostKey(let name), .snapshotWithoutMemory(let name),
            .pushWorkspace(let name), .resumeCreation(let name, _), .delete(let name), .captureScreen(let name),
            .changeDiscAnyway(let name, _), .insertDisc(let name), .updateFirmwareWithoutAgent(let name),
            .revert(let name, _), .compactDisk(let name), .goAheadWhileRunning(let name, _):
            name
        case .listImages, .openPage, .openLoginItems, .accountSettings:
            nil
        }
    }

    // It throws away what cannot come back: saved memory, or a creation or machine. A forced eject throws nothing away,
    // and a revert saves the machine first as its policy says.
    public var isDestructive: Bool {
        switch self {
        case .startFromDisk, .delete: true
        default: false
        }
    }

    // What the action is for, as "To <purpose>" on the command line and in MCP's sentences.
    public var purpose: String {
        switch self {
        case .start(let machine, true, _): "start \(machine) once without its network"
        case .start(let machine, _, true): "start \(machine) once a machine that runs stops"
        case .start(let machine, _, _): "start \(machine)"
        case .startFromDisk(let machine, false): "start \(machine) from its disk, discarding its saved memory"
        case .startFromDisk(let machine, true): "start \(machine) in macOS Recovery, discarding its saved memory"
        case .shutDown(let machine): "shut down \(machine)"
        case .resumeCreation(let name, nil): "resume creating \(name)"
        case .resumeCreation(let name, let file?): "resume creating \(name) with \(file.article)"
        case .delete(let name): "delete \(name)"
        case .signIn(let machine, _): "sign in to \(machine)"
        case .setPassword(let machine): "give OSMates the password of \(machine)'s account"
        case .renewHostKey(let machine): "accept the new host key of \(machine)"
        case .snapshotWithoutMemory(let machine): "take a snapshot of \(machine) without its memory"
        case .pushWorkspace(let machine): "copy a workspace into \(machine)"
        case .listImages: "see the images OSMates has"
        case .openPage(let link): link.purpose
        case .openLoginItems: "let OSMates' background service run"
        case .captureScreen(let machine): "see what \(machine)'s display shows now"
        case .changeDiscAnyway(let machine, .eject): "eject the disc from \(machine) anyway"
        case .changeDiscAnyway(let machine, .insert): "change the disc in \(machine) anyway"
        case .insertDisc(let machine): "insert an ISO into \(machine)'s disc drive"
        case .accountSettings: "see this Mac's edition and account"
        case .updateFirmwareWithoutAgent(let machine):
            "update \(machine)'s firmware without asking Windows to suspend BitLocker"
        case .revert(let machine, let snapshot): "revert \(machine) to \"\(snapshot.name)\""
        case .compactDisk(let machine): "shut down \(machine) and compact its disk"
        case .goAheadWhileRunning(let machine, .snapshot): "take the snapshot of \(machine) anyway"
        case .goAheadWhileRunning(let machine, .clone): "clone \(machine) anyway"
        case .goAheadWhileRunning(let machine, .deleteSnapshot(let snapshot)):
            "delete \(machine)'s snapshot \"\(snapshot)\" anyway"
        }
    }

    public var discards: String? {
        switch self {
        case .startFromDisk(let machine, _): "\(machine)'s saved memory"
        case .delete(let name): "\(name) and everything it has"
        default: nil
        }
    }
}

public enum InstallationFileKind: String, Codable, Hashable, Sendable, CaseIterable {
    case iso, ipsw, diskImage
    // Another app's machine (ADR-0117).
    case machine

    var article: String {
        switch self {
        case .iso: "an ISO image"
        case .ipsw: "an IPSW file"
        case .diskImage: "a disk image"
        case .machine: "a machine's folder or disk"
        }
    }
}

// A page OSMates sends the reader to.
public enum OSMatesLink: String, Codable, Hashable, Sendable, CaseIterable {
    case windowsArm64Download
    // What each edition holds, which a refusal for the edition offers (ADR-0164).
    case plans

    public var url: URL {
        switch self {
        case .windowsArm64Download:
            URL(string: "https://www.microsoft.com/software-download/windows11arm64") ?? URL(filePath: "/")
        case .plans:
            URL(string: "https://osmates.com/pricing") ?? URL(filePath: "/")
        }
    }

    public var purpose: String {
        switch self {
        case .windowsArm64Download: "download Windows 11 for Arm from Microsoft"
        case .plans: "see what OSMates Pro and Team add"
        }
    }
}

extension RecoveryAction: EncodedCases {
    public var encodedCase: Kind { kind }
}
