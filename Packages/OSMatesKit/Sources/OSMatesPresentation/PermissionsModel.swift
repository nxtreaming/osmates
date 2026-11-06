import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// One editor and one request: Save replaces the client's grants on its target (ADR-0107 points 3 to 6).
@MainActor
@Observable
public final class PermissionsModel {
    // What a client may do on one target, its grants joined.
    public struct TargetRow: Identifiable, Hashable, Sendable {
        public var client: String
        public var target: PermissionTarget
        public var scopes: Set<AgentScope>
        public var folders: [FolderAllowance]
        // The earliest end of a 24 Hours grant; nil while every grant lasts.
        public var until: Date?
        public var duration: GrantDuration
        // After End Session or Undo, nothing is given until the person allows it again.
        public var asksAgain: Bool

        public var id: String { "\(client)|\(target)" }
    }

    public struct ClientGroup: Identifiable, Hashable, Sendable {
        public var known: KnownClient
        public var targets: [TargetRow]
        public var created: [CreatorAccess]

        public var id: String { known.client.key }
    }

    // A change that failed, which the window's alert words as a RecoverableFailure (ADR-0104).
    public struct Failure: Identifiable, Sendable {
        public enum Action: Hashable, Sendable {
            case save, revoke, profile
        }

        public let id = UUID()
        public var action: Action
        public var error: any Error
    }

    public private(set) var permissions = AgentPermissions()
    public private(set) var isLoaded = false
    // Why the last load failed, which the section shows with Try Again.
    public private(set) var problem: (any Error)?
    public var failure: Failure?
    @ObservationIgnored private let access: any AgentAccessService
    @ObservationIgnored private let now: @Sendable () -> Date

    public init(access: any AgentAccessService, now: @escaping @Sendable () -> Date = { .now }) {
        self.access = access
        self.now = now
    }

    public func load() async {
        do {
            permissions = try await access.permissions()
            problem = nil
            isLoaded = true
        } catch {
            problem = error
        }
    }

    public var questions: [ApprovalRequest] {
        permissions.questions
    }

    // Each client by its signature, with its grants by target and the machines it made.
    public var groups: [ClientGroup] {
        permissions.clients.map { known in
            ClientGroup(
                known: known, targets: rows(of: known.client.key),
                created: permissions.creatorAccess.filter { $0.client == known.client.key })
        }
    }

    // The library's search matches an agent's name and developer, and the machine a question or a row names.
    public func questions(matching search: String) -> [ApprovalRequest] {
        let query = SearchQuery(search)
        return questions.filter { query.matches(Self.words(of: $0.client) + [Self.machineName(of: $0.subject)]) }
    }

    // An agent the search names keeps every row, and one without rows its empty group.
    public func groups(matching search: String) -> [ClientGroup] {
        let query = SearchQuery(search)
        guard !query.isEmpty else { return groups }
        return groups.compactMap { group in
            let agent = Self.words(of: group.known.client)
            var found = group
            found.targets = group.targets.filter { query.matches(agent + [machineName(of: $0.target)]) }
            found.created = group.created.filter { query.matches(agent + [name(of: $0.machine)]) }
            return found.targets.isEmpty && found.created.isEmpty && !query.matches(agent) ? nil : found
        }
    }

    private func machineName(of target: PermissionTarget) -> String? {
        if case .machine(let id) = target { name(of: id) } else { nil }
    }

    private static func words(of client: AgentClient) -> [String?] {
        [client.name, client.organization]
    }

    private static func machineName(of subject: ApprovalSubject) -> String? {
        switch subject {
        case .grant(let question): question.machineName
        case .copy(let question): question.machineName
        case .hostFile: nil
        case .deleteMachine(_, let name, _), .useAgain(_, let name): name
        case .forward(let question): question.machineName
        }
    }

    public func client(_ key: String) -> AgentClient? {
        permissions.clients.first { $0.client.key == key }?.client
    }

    public func name(of machine: VirtualMachineID) -> String? {
        permissions.machineNames[machine]
    }

    // The clients that may use a machine, by grant, and what its creator may do. Programs in the machine have a
    // switch of their own (ADR-0131).
    public func rows(on machine: VirtualMachineID) -> [TargetRow] {
        permissions.clients.filter { $0.client.kind != .guest }.flatMap { rows(of: $0.client.key) }
            .filter { $0.target == .machine(machine) }
    }

    // Whether programs in the machine may ask for its snapshots, reverts and restarts.
    public func guestRequests(on machine: VirtualMachineID) -> Bool {
        current(of: AgentClient.guestKeyPrefix + machine.description).contains {
            $0.target == .machine(machine) && $0.scopes.contains(.snapshots)
        }
    }

    // On grants it always, off revokes it.
    public func setGuestRequests(_ allowed: Bool, on machine: VirtualMachineID) async {
        do {
            if allowed {
                _ = try await access.grant(
                    GrantRequest(
                        client: GuestClient.name, target: .machine(machine.description), scopes: [.snapshots],
                        duration: .always, replacing: true))
            } else {
                _ = try await access.revoke(
                    RevokeRequest(client: GuestClient.name, target: .machine(machine.description)))
            }
            await load()
        } catch {
            failure = Failure(action: allowed ? .save : .revoke, error: error)
        }
    }

    // The person's bound on every session of the client; nil until they set one, which bounds as full (ADR-0143).
    public func profile(of client: String) -> AgentProfile? {
        permissions.clients.first { $0.client.key == client }?.profile
    }

    public func setProfile(_ profile: AgentProfile, of client: String) async {
        do {
            permissions = try await access.setClientProfile(ClientProfileRequest(client: client, profile: profile))
        } catch {
            failure = Failure(action: .profile, error: error)
        }
    }

    public func creator(of machine: VirtualMachineID) -> CreatorAccess? {
        permissions.creatorAccess.first { $0.machine == machine }
    }

    // An expired 24 Hours grant gives nothing, so it shows nowhere.
    private func current(of client: String) -> [PermissionGrant] {
        let now = now()
        return permissions.grants.filter { $0.clientKey == client && !$0.isExpired(at: now) }
    }

    private func rows(of client: String) -> [TargetRow] {
        let grants = current(of: client)
        var targets: [PermissionTarget] = []
        for grant in grants where !targets.contains(grant.target) {
            targets.append(grant.target)
        }
        return targets.map { target in
            let joined = grants.filter { $0.target == target }
            let giving = joined.filter { !$0.scopes.isEmpty }
            return TargetRow(
                client: client, target: target, scopes: Self.union(joined.map(\.scopes)),
                folders: joined.flatMap(\.folders), until: joined.compactMap(\.expiresAt).min(),
                duration: Self.longest((giving.isEmpty ? joined : giving).map(\.duration)),
                asksAgain: joined.contains(where: \.needsConfirmation))
        }
    }

    private static func union(_ sets: [Set<AgentScope>]) -> Set<AgentScope> {
        sets.reduce(into: Set<AgentScope>()) { $0.formUnion($1) }
    }

    private static func longest(_ durations: [GrantDuration]) -> GrantDuration {
        durations.contains(.always) ? .always : durations.contains(.day) ? .day : .session
    }

    // MARK: - The editor

    // Allow an Agent… with the client or the machine to pick, or Edit… of a client's grants on a target.
    public func editor(for client: AgentClient? = nil, target: PermissionTarget? = nil) -> GrantEditor {
        let editor = GrantEditor(
            client: client.map { .known($0) }, target: target, picksClient: client == nil || target == nil)
        return loaded(editor)
    }

    // The editor once its client and machine are known: it starts from the union of what that client has there, so
    // Save, which replaces it, keeps what stays ticked. End Session's markers, which give nothing, count for no
    // duration.
    public func loaded(_ editor: GrantEditor) -> GrantEditor {
        var editor = editor
        guard case .known(let client)? = editor.client, let target = editor.target else {
            editor.reset(start: nil, sessionOnly: false)
            return editor
        }
        let grants = current(of: client.key).filter { $0.target == target }
        guard !grants.isEmpty else {
            editor.reset(start: nil, sessionOnly: false)
            return editor
        }
        let durations = grants.filter { !$0.scopes.isEmpty }.map(\.duration)
        let longest: GrantDuration =
            durations.contains(.always) ? .always : durations.contains(.day) ? .day : Self.offered(client.kind)
        let duration = client.kind.durations.contains(longest) ? longest : Self.offered(client.kind)
        var folders: [FolderAllowance] = []
        for folder in grants.flatMap(\.folders) where !folders.contains(folder) {
            folders.append(folder)
        }
        editor.reset(
            start: GrantEditor.Values(scopes: Self.union(grants.map(\.scopes)), folders: folders, duration: duration),
            sessionOnly: !durations.isEmpty && durations.allSatisfy { $0 == .session })
        return editor
    }

    nonisolated static func offered(_ kind: AgentClient.Kind) -> GrantDuration {
        kind.durations.contains(.always) ? .always : .day
    }

    // One request: the client's grants on the target replaced, or revoked when nothing is ticked. A client with
    // nothing there, or a program only osmatesd knows by its signature, is added to.
    @discardableResult
    public func save(_ editor: GrantEditor) async -> Bool {
        guard editor.canSave, let client = editor.client?.reference, let target = editor.target else { return false }
        do {
            if editor.revokes {
                _ = try await access.revoke(RevokeRequest(client: client, target: Self.revokeTarget(target)))
            } else {
                _ = try await access.grant(
                    GrantRequest(
                        client: client, target: Self.grantTarget(target), scopes: editor.values.scopes,
                        folders: editor.values.folders, duration: editor.values.duration, replacing: !editor.isNew))
            }
            await load()
            return true
        } catch {
            failure = Failure(action: .save, error: error)
            return false
        }
    }

    public func revoke(client: String, target: PermissionTarget) async {
        await revoke(RevokeRequest(client: client, target: Self.revokeTarget(target)))
    }

    // Revoke Everything…: every grant of the client, on every machine and on new machines.
    public func revokeAll(client: String) async {
        await revoke(RevokeRequest(client: client, target: .everything))
    }

    private func revoke(_ request: RevokeRequest) async {
        do {
            _ = try await access.revoke(request)
            await load()
        } catch {
            failure = Failure(action: .revoke, error: error)
        }
    }

    static func grantTarget(_ target: PermissionTarget) -> GrantRequest.Target {
        switch target {
        case .machine(let id): .machine(id.description)
        case .newMachines: .newMachines
        }
    }

    static func revokeTarget(_ target: PermissionTarget) -> RevokeRequest.Target {
        switch target {
        case .machine(let id): .machine(id.description)
        case .newMachines: .newMachines
        }
    }
}

// Allow an Agent…, Edit… and a machine's pane share it (ADR-0107 point 4).
public struct GrantEditor: Hashable, Sendable {
    public enum Client: Hashable, Sendable {
        case known(AgentClient)
        // A program the person chose by its path, whose signature osmatesd reads.
        case program(String)

        var reference: String {
            switch self {
            case .known(let client): client.key
            case .program(let path): path
            }
        }

        public var kind: AgentClient.Kind? {
            if case .known(let client) = self { client.kind } else { nil }
        }
    }

    public struct Values: Hashable, Sendable {
        public var scopes: Set<AgentScope>
        public var folders: [FolderAllowance]
        public var duration: GrantDuration

        public init(scopes: Set<AgentScope> = [], folders: [FolderAllowance] = [], duration: GrantDuration = .day) {
            self.scopes = scopes
            self.folders = folders
            self.duration = duration
        }
    }

    public var client: Client? {
        didSet {
            if !durations.contains(values.duration), let longest = durations.last {
                values.duration = longest
            }
        }
    }
    public var target: PermissionTarget? {
        didSet {
            if target == .newMachines {
                values.scopes = values.scopes.intersection([.lifecycle])
                values.folders = []
            }
        }
    }
    public var values: Values
    // What the client has on the target now; nil for one it has nothing on.
    public private(set) var start: Values?
    // Its grants there are session grants, which Save turns into 24 Hours or Always.
    public private(set) var sessionOnly: Bool
    // Allow an Agent…: the person picks the client, and the machine unless a machine's pane fixed it.
    public let picksClient: Bool

    public init(
        client: Client?, target: PermissionTarget?, start: Values? = nil, sessionOnly: Bool = false,
        picksClient: Bool = false
    ) {
        self.client = client
        self.target = target
        self.start = start
        self.sessionOnly = sessionOnly
        self.picksClient = picksClient
        values = start ?? Self.fresh(client: client, target: target)
    }

    private static func fresh(client: Client?, target: PermissionTarget?) -> Values {
        Values(
            scopes: target == .newMachines ? [.lifecycle] : [],
            duration: client?.kind.map(PermissionsModel.offered) ?? .day)
    }

    // What the client has on the target, which the values become; values the person ticked for a client with nothing
    // there stay.
    mutating func reset(start: Values?, sessionOnly: Bool) {
        if let start {
            values = start
        } else if self.start != nil {
            values = Self.fresh(client: client, target: target)
        }
        self.start = start
        self.sessionOnly = sessionOnly
    }

    public var isNew: Bool {
        start == nil
    }

    // New machines take lifecycle only; a scope a target cannot take is not offered.
    public var offeredScopes: [AgentScope] {
        target == .newMachines ? [.lifecycle] : AgentScope.allCases
    }

    // As the client's signature allows; a program chosen by its path may have any, which osmatesd checks.
    public var durations: [GrantDuration] {
        (client?.kind?.durations ?? [.day, .always]).filter { $0 != .session }
    }

    public var hasChanges: Bool {
        guard let start else { return true }
        return values != start || sessionOnly
    }

    // Nothing ticked on an existing grant is Revoke.
    public var revokes: Bool {
        !isNew && values.scopes.isEmpty
    }

    public var canSave: Bool {
        guard client != nil, target != nil, hasChanges else { return false }
        return revokes || !values.scopes.isEmpty
    }

    public mutating func set(_ scope: AgentScope, _ isOn: Bool) {
        guard offeredScopes.contains(scope) else { return }
        if isOn {
            values.scopes.insert(scope)
        } else {
            values.scopes.remove(scope)
            if scope == .hostTransfer {
                values.folders = []
            }
        }
    }
}
