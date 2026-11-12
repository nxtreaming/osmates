import Foundation

// What an agent's client may be given on a machine (ADR-0077).
public enum AgentScope: String, Codable, Hashable, Sendable, CaseIterable, Comparable {
    case observe
    case input
    case execUser = "exec_user"
    case execAdmin = "exec_admin"
    case guestFiles = "guest_files"
    case hostTransfer = "host_transfer"
    case snapshots
    case lifecycle
    // Forwards of the Mac's ports (ADR-0084), and narrowing the machine's egress policy (ADR-0086).
    case network
    // Attaching and detaching the USB devices macOS gives OSMates, in a profile that allows it (ADR-0191).
    case usb

    public static func < (lhs: AgentScope, rhs: AgentScope) -> Bool {
        allCases.firstIndex(of: lhs) ?? 0 < allCases.firstIndex(of: rhs) ?? 0
    }

    public static func parse(list text: String) throws -> Set<AgentScope> {
        var scopes = Set<AgentScope>()
        for name in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !name.isEmpty {
            guard let scope = AgentScope(rawValue: name) else { throw AgentAccessError.unknownScope(name) }
            scopes.insert(scope)
        }
        return scopes
    }
}

// The tools a client was registered with, or the person set for it, which osmatesd holds every session of it to,
// whatever the person granted. The narrower is the lesser.
public enum AgentProfile: String, Codable, Hashable, Sendable, CaseIterable, Comparable {
    // Looks without changing anything.
    case readOnly = "read-only"
    // Uses the machines there are.
    case `operator`
    // Also creates, clones, deletes and runs throwaway machines.
    case full

    public func allows(_ kind: AgentOperation.Kind) -> Bool {
        switch self {
        case .readOnly: Self.looking.contains(kind)
        case .operator: Self.looking.contains(kind) || Self.using.contains(kind)
        case .full: true
        }
    }

    public static func < (lhs: AgentProfile, rhs: AgentProfile) -> Bool {
        allCases.firstIndex(of: lhs) ?? 0 < allCases.firstIndex(of: rhs) ?? 0
    }

    // What a question may offer: a scope the profile can never use is not shown.
    public var scopes: Set<AgentScope> {
        switch self {
        case .readOnly: [.observe, .guestFiles]
        case .operator, .full: Set(AgentScope.allCases)
        }
    }

    private static let looking: Set<AgentOperation.Kind> = [.observe, .readFiles]
    private static let using: Set<AgentOperation.Kind> = [
        .input, .execute, .writeFiles, .snapshot, .revert, .start, .stop, .copy, .control, .cancel, .forward,
        .growDisk, .egress,
    ]
}

// A program that runs `osmates mcp` or `osmates agent`, known by its signature (ADR-0077 point 2).
public struct AgentClient: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        // Valid code of a team, or of Apple outside macOS itself, keyed by its designated requirement.
        case team
        case apple
        // Keyed by its code directory hash, or by its path when it has no signature.
        case adHoc = "ad-hoc"
        case unsigned
        // Nothing before launchd, or a process that changed while it was read: keyed by the session.
        case unidentified
        // The programs in one machine, which only the person allows, with `snapshots` on that machine alone
        // (ADR-0131).
        case guest
        // A client of osmates-remoted, keyed by the token the person made for it (ADR-0150 point 8). A paired Mac's
        // client keeps the kind that Mac found, keyed under the Mac (ADR-0151 point 6).
        case remote

        public var durations: [GrantDuration] {
            switch self {
            case .team, .apple, .remote: [.session, .day, .always]
            case .adHoc, .unsigned: [.session, .day]
            case .unidentified: [.session]
            case .guest: [.day, .always]
            }
        }

        // Why a duration is missing, for the sheet and `osmates agents allow`.
        public var limit: String? {
            switch self {
            case .team, .apple, .guest, .remote: nil
            case .adHoc, .unsigned:
                "Its signature does not name who made it, so it can be allowed for 24 hours at most."
            case .unidentified:
                "OSMates could not tell which program it is, so it can be allowed for this session only."
            }
        }
    }

    public var key: String
    public var kind: Kind
    // From the signature: an app's bundle name, a signing identifier's last part, or a file's name.
    public var name: String
    public var organization: String?
    // The leaf certificate's summary, such as Developer ID Application: Anthropic PBC (Q6L2SF6YDW).
    public var signer: String?
    public var executable: String?
    // What the client said over MCP, which is never its name or its key.
    public var reportedName: String?

    public init(
        key: String, kind: Kind, name: String, organization: String? = nil, signer: String? = nil,
        executable: String? = nil, reportedName: String? = nil
    ) {
        self.key = key
        self.kind = kind
        self.name = name
        self.organization = organization
        self.signer = signer
        self.executable = executable
        self.reportedName = reportedName
    }

    // Keys that start so are the guests', which no program's signature makes.
    public static let guestKeyPrefix = "guest:"
    // And so a token's, and a paired Mac's client's.
    public static let remoteKeyPrefix = "remote:"

    // `<client> on <Mac>`, with no longer durations than its kind has on the other Mac (ADR-0151 point 6).
    public static func onMac(_ client: AgentClient, mac: PairedMac) -> AgentClient {
        AgentClient(
            key: RemoteCredentialID.device(mac.id, client: client.key).clientKey, kind: client.kind,
            name: GuestText.printable("\(client.name) on \(mac.name)"), organization: client.organization,
            signer: client.signer, reportedName: client.reportedName)
    }

    public static func guest(of machine: VirtualMachineID, named name: String) -> AgentClient {
        AgentClient(key: guestKeyPrefix + machine.description, kind: .guest, name: "Programs in \(name)")
    }

    // The machine a guest client's key names.
    public var guestMachine: VirtualMachineID? {
        guard kind == .guest, key.hasPrefix(Self.guestKeyPrefix) else { return nil }
        return VirtualMachineID(String(key.dropFirst(Self.guestKeyPrefix.count)))
    }

    public static func unidentified(session: MachineOwner, reportedName: String?) -> AgentClient {
        AgentClient(
            key: "session:\(session.processIdentifier)@\(Int(session.startedAt.timeIntervalSince1970))",
            kind: .unidentified, name: "an unidentified program", reportedName: reportedName.map(GuestText.printable))
    }

    // “claude-code” by Anthropic PBC; one name everywhere the person sees the client.
    public var displayName: String {
        switch kind {
        case .unidentified, .guest: name
        case .adHoc, .unsigned: "“\(name)” (unverified)"
        case .team, .apple: organization.map { "“\(name)” by \($0)" } ?? "“\(name)”"
        case .remote: "token “\(name)”"
        }
    }

    public var reportedLine: String? {
        reportedName.map { "Reports itself as \(GuestText.quoted($0))." }
    }
}

// What a program's signature says, as Security reads it from the running process or its file.
public struct CodeSignature: Codable, Hashable, Sendable {
    public var executable: String
    // Without a signature, nothing but the path is known.
    public var isSigned: Bool
    public var identifier: String?
    public var teamIdentifier: String?
    // Part of macOS itself, such as a shell, env or Terminal.
    public var isPlatform: Bool
    // Anchored to Apple's own certificate rather than a developer's.
    public var isApple: Bool
    // Signed without a certificate.
    public var isAdHoc: Bool
    public var designatedRequirement: String?
    public var codeDirectoryHash: String?
    // The leaf certificate's organization and summary.
    public var organization: String?
    public var signer: String?
    // The bundle's name when the code is an app's main executable.
    public var bundleName: String?

    public init(
        executable: String, isSigned: Bool = true, identifier: String? = nil, teamIdentifier: String? = nil,
        isPlatform: Bool = false, isApple: Bool = false, isAdHoc: Bool = false, designatedRequirement: String? = nil,
        codeDirectoryHash: String? = nil, organization: String? = nil, signer: String? = nil, bundleName: String? = nil
    ) {
        self.executable = executable
        self.isSigned = isSigned
        self.identifier = identifier
        self.teamIdentifier = teamIdentifier
        self.isPlatform = isPlatform
        self.isApple = isApple
        self.isAdHoc = isAdHoc
        self.designatedRequirement = designatedRequirement
        self.codeDirectoryHash = codeDirectoryHash
        self.organization = organization
        self.signer = signer
        self.bundleName = bundleName
    }

    public var fileName: String {
        String(executable.split(separator: "/").last ?? Substring(executable))
    }
}

extension AgentClient {
    // Every name the person sees comes from here (ADR-0077 point 2).
    public init(signature: CodeSignature, reportedName: String? = nil) {
        let reported = reportedName.map { GuestText.printable($0) }
        let verified = signature.isSigned && !signature.isAdHoc
        if verified, let requirement = signature.designatedRequirement,
            !requirement.hasPrefix(Self.guestKeyPrefix), !requirement.hasPrefix(Self.remoteKeyPrefix),
            signature.teamIdentifier != nil || signature.isApple
        {
            let isTeam = signature.teamIdentifier != nil && !signature.isApple
            let name =
                signature.bundleName
                ?? (isTeam ? signature.identifier.map(Self.lastPart) : signature.identifier) ?? signature.fileName
            self.init(
                key: requirement, kind: isTeam ? .team : .apple, name: name,
                organization: isTeam ? signature.organization : "Apple", signer: signature.signer,
                executable: signature.executable, reportedName: reported)
        } else if signature.isSigned, let hash = signature.codeDirectoryHash {
            self.init(
                key: "cdhash:\(hash)", kind: .adHoc, name: signature.fileName, executable: signature.executable,
                reportedName: reported)
        } else {
            self.init(
                key: "path:\(signature.executable)", kind: .unsigned, name: signature.fileName,
                executable: signature.executable, reportedName: reported)
        }
    }

    // com.anthropic.claude-code names claude-code.
    static func lastPart(_ identifier: String) -> String {
        String(identifier.split(separator: ".").last ?? Substring(identifier))
    }
}

// What `osmates mcp` or `osmates agent` tells osmatesd when it opens an agent session. osmatesd reads the process's
// start time itself, while the process waits for the answer.
public struct AgentSessionHello: Codable, Hashable, Sendable {
    public enum Kind: Codable, Hashable, Sendable {
        // `osmates mcp`, whose session is its own process: the profile it was registered with and what the client
        // reported over MCP.
        case mcp(profile: AgentProfile, reportedName: String?)
        // `osmates agent`, whose session is the process of the client above it (ADR-0143).
        case command
    }

    // The `osmates` process itself.
    public var processIdentifier: Int32
    public var kind: Kind

    public init(processIdentifier: Int32, kind: Kind) {
        self.processIdentifier = processIdentifier
        self.kind = kind
    }
}

public struct AgentSession: Codable, Hashable, Sendable {
    // How the agent reaches osmatesd, which the sheet and the trail say (ADR-0143, ADR-0150).
    public enum Transport: String, Codable, Hashable, Sendable, CaseIterable {
        case mcp
        case command
        // MCP over HTTP through osmates-remoted.
        case http
        // MCP from a paired Mac's `osmates mcp --mac`, through both Macs' osmates-remoted (ADR-0151 point 6).
        case device
    }

    // `osmates mcp`, the client process above `osmates agent`, or a session of osmates-remoted.
    public var id: AgentSessionID
    public var client: AgentClient
    // Its own: the hello's for MCP, full for commands, the token's over HTTP, the other Mac's `--profile` from a paired
    // Mac. The client's profile bounds it too.
    public var profile: AgentProfile
    public var transport: Transport
    public var startedAt: Date
    // Over HTTP or from a paired Mac: where the client connected from and which era it speaks, which the trail records.
    public var remote: RemoteOrigin?

    public init(
        id: AgentSessionID, client: AgentClient, profile: AgentProfile, transport: Transport = .mcp,
        startedAt: Date = .now, remote: RemoteOrigin? = nil
    ) {
        self.id = id
        self.client = client
        self.profile = profile
        self.transport = transport
        self.startedAt = startedAt
        self.remote = remote
    }
}

// A remote session's connection: the listener, the client's address, its MCP era and the paired Mac it came from.
public struct RemoteOrigin: Codable, Hashable, Sendable {
    public enum Listener: String, Codable, Hashable, Sendable, CaseIterable {
        case local
        // This Network's, on port 7331 (ADR-0151).
        case device
        // The Funnel name's, for cloud clients (ADR-0194).
        case funnel
    }

    public var listener: Listener
    public var address: String
    public var era: RemoteEra
    public var device: DeviceReference?

    public init(listener: Listener = .local, address: String, era: RemoteEra, device: DeviceReference? = nil) {
        self.listener = listener
        self.address = address
        self.era = era
        self.device = device
    }
}

public enum PermissionTarget: Codable, Hashable, Sendable {
    case machine(VirtualMachineID)
    // Making machines: creations, clones and throwaway runs.
    case newMachines
}

// A Mac folder whose copies do not ask each time.
public struct FolderAllowance: Codable, Hashable, Sendable {
    public var path: String
    public var readOnly: Bool

    public init(path: String, readOnly: Bool = false) {
        self.path = path
        self.readOnly = readOnly
    }

    // A share's folder, which allowing the share allows (ADR-0077 point 6).
    public init(_ share: SharedFolder) {
        self.init(path: share.folder.path(percentEncoded: false), readOnly: share.readOnly)
    }
}

public enum GrantDuration: String, Codable, Hashable, Sendable, CaseIterable {
    // Until the asking session ends; never stored.
    case session
    case day = "24h"
    case always

    public func expiry(from start: Date) -> Date? {
        switch self {
        case .session, .always: nil
        case .day: start.addingTimeInterval(24 * 60 * 60)
        }
    }

    public var title: String {
        switch self {
        case .session: "For This Session"
        case .day: "For 24 Hours"
        case .always: "Always"
        }
    }
}

public struct PermissionGrant: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var clientKey: String
    public var target: PermissionTarget
    public var scopes: Set<AgentScope>
    public var folders: [FolderAllowance]
    public var grantedAt: Date
    // Nil lasts until revoked, or, for a session's grant, until its session ends.
    public var expiresAt: Date?
    // A session's grant, kept in memory only.
    public var session: AgentSessionID?
    // Set by End Session and Undo: nothing is given until the person allows the client again (ADR-0077 point 9).
    public var needsConfirmation: Bool

    public init(
        id: UUID = UUID(), clientKey: String, target: PermissionTarget, scopes: Set<AgentScope>,
        folders: [FolderAllowance] = [], grantedAt: Date = .now, expiresAt: Date? = nil, session: AgentSessionID? = nil,
        needsConfirmation: Bool = false
    ) {
        self.id = id
        self.clientKey = clientKey
        self.target = target
        self.scopes = scopes
        self.folders = folders
        self.grantedAt = grantedAt
        self.expiresAt = expiresAt
        self.session = session
        self.needsConfirmation = needsConfirmation
    }

    // `session` names the asking session, which a grant for the session needs and no other keeps.
    public static func granting(
        _ scopes: Set<AgentScope>, folders: [FolderAllowance] = [], to client: AgentClient, on target: PermissionTarget,
        for duration: GrantDuration, session: AgentSessionID? = nil, at now: Date
    ) throws -> PermissionGrant {
        guard client.kind.durations.contains(duration) else {
            throw AgentAccessError.durationNotAllowed(duration, client.kind.limit ?? "")
        }
        guard duration != .session || session != nil else {
            throw AgentAccessError.durationNotAllowed(duration, "Only an agent's session is allowed for its session.")
        }
        if client.kind == .guest {
            guard let machine = client.guestMachine, target == .machine(machine) else {
                throw AgentAccessError.guestGrant("Programs in a machine can be allowed on that machine only.")
            }
            guard scopes == [.snapshots], folders.isEmpty else {
                throw AgentAccessError.guestGrant("Programs in a machine can be allowed snapshots only.")
            }
        }
        return PermissionGrant(
            clientKey: client.key, target: target, scopes: scopes, folders: folders, grantedAt: now,
            expiresAt: duration.expiry(from: now), session: duration == .session ? session : nil)
    }

    public func isExpired(at now: Date) -> Bool {
        expiresAt.map { now >= $0 } ?? false
    }

    // What it gives now: nothing once it expired or while it waits for the person's confirmation.
    public func scopes(at now: Date) -> Set<AgentScope> {
        isExpired(at: now) || needsConfirmation ? [] : scopes
    }

    public var duration: GrantDuration {
        session != nil ? .session : expiresAt == nil ? .always : .day
    }
}

// What a client may do with one machine, for its own lists (`vm_list`, `vm_info`).
public struct MachineAccess: Codable, Hashable, Sendable {
    public var machine: VirtualMachineID
    public var scopes: Set<AgentScope>
    public var folders: [FolderAllowance]
    // The earliest end of a grant that gives a scope; nil while every one lasts.
    public var until: Date?
    // Grants wait for the person after End Session or Undo.
    public var needsConfirmation: Bool
    // Made by this client, which has its scopes through that.
    public var isCreator: Bool

    public init(
        machine: VirtualMachineID, scopes: Set<AgentScope> = [], folders: [FolderAllowance] = [], until: Date? = nil,
        needsConfirmation: Bool = false, isCreator: Bool = false
    ) {
        self.machine = machine
        self.scopes = scopes
        self.folders = folders
        self.until = until
        self.needsConfirmation = needsConfirmation
        self.isCreator = isCreator
    }

    public var summary: String {
        if scopes.isEmpty {
            return needsConfirmation
                ? "no access until the person allows it again" : "no access yet; a change asks the person on the Mac"
        }
        let names = scopes.sorted().map(\.rawValue).joined(separator: ", ")
        let end = until.map { ", until \($0.formatted(.iso8601))" } ?? ""
        return names + end + (isCreator ? " (it made the machine)" : "")
    }
}

// A client osmatesd has seen, with when.
public struct KnownClient: Codable, Hashable, Sendable {
    public var client: AgentClient
    public var firstSeen: Date
    public var lastSeen: Date
    // The person's bound on every session of it; nil until they set one, which bounds as full (ADR-0143).
    public var profile: AgentProfile?

    public init(client: AgentClient, firstSeen: Date, lastSeen: Date, profile: AgentProfile? = nil) {
        self.client = client
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
        self.profile = profile
    }
}

// Permissions.json: the clients seen and the grants that outlive a session.
public struct PermissionBook: Codable, Hashable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var clients: [KnownClient]
    public var grants: [PermissionGrant]

    public init(clients: [KnownClient] = [], grants: [PermissionGrant] = []) {
        version = Self.currentVersion
        self.clients = clients
        self.grants = grants
    }

    public mutating func saw(_ client: AgentClient, at now: Date) {
        guard client.kind != .unidentified else { return }
        if let index = clients.firstIndex(where: { $0.client.key == client.key }) {
            clients[index].client = client
            clients[index].lastSeen = now
        } else {
            clients.append(KnownClient(client: client, firstSeen: now, lastSeen: now))
        }
    }

    public func profile(of client: String) -> AgentProfile? {
        clients.first { $0.client.key == client }?.profile
    }

    // A client seen before keeps its profile from its next call.
    public mutating func setProfile(_ profile: AgentProfile, of client: AgentClient, at now: Date) {
        saw(client, at: now)
        if let index = clients.firstIndex(where: { $0.client.key == client.key }) {
            clients[index].profile = profile
        }
    }

    // Grants of a session never reach the file.
    public var stored: PermissionBook {
        var book = self
        book.grants = grants.filter { $0.session == nil }
        return book
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(stored)
    }

    public static func decode(_ data: Data) throws -> PermissionBook {
        struct Header: Decodable { var version: Int }
        let version = try JSONDecoder().decode(Header.self, from: data).version
        guard version == currentVersion else { throw AgentAccessError.unreadableBook("version \(version)") }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PermissionBook.self, from: data)
    }
}

public enum AgentAccessError: Error, Equatable, Sendable {
    case unknownScope(String)
    case durationNotAllowed(GrantDuration, String)
    case unreadableBook(String)
    case guestGrant(String)
}

extension AgentAccessError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .unknownScope(let name):
            "\"\(name)\" is not a scope; use \(AgentScope.allCases.map(\.rawValue).joined(separator: ", "))."
        case .durationNotAllowed(let duration, let reason):
            "\(duration.title) is not offered for this client. \(reason)"
        case .unreadableBook(let reason):
            "The permissions file cannot be read: \(reason)"
        case .guestGrant(let reason):
            reason
        }
    }
}

extension PermissionTarget: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case machine, newMachines
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .machine: .machine
        case .newMachines: .newMachines
        }
    }
}

extension PermissionTarget {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .machine: self = .machine(try coded.value("id"))
        case .newMachines: self = .newMachines
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .newMachines: try CaseEncoder.name(encodedCase, to: encoder)
        case .machine(let id):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(id, "id")
        }
    }
}
