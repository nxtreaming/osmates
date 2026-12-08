import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Permissions: each agent with its grants by target and the machines it made, read again while it shows, and one editor
// whose Save sends only what changed (ADR-0107 points 3 to 6, ADR-0155 point 11).
@MainActor
@Observable
public final class PermissionsModel {
    public struct Timing: Sendable {
        // How often Permissions reads osmatesd again while it shows, for a change from the command line.
        public var refresh: Duration

        public init(refresh: Duration = .seconds(5)) {
            self.refresh = refresh
        }
    }

    // How long a scope lasts on a target: the longest of the grants that give it.
    public enum Lasting: Hashable, Sendable, Comparable {
        case session
        case until(Date)
        case always

        init(_ grant: PermissionGrant) {
            self = grant.session != nil ? .session : grant.expiresAt.map(Lasting.until) ?? .always
        }

        public var duration: GrantDuration {
            switch self {
            case .session: .session
            case .until: .day
            case .always: .always
            }
        }
    }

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
        // Each scope's own time, which differs when the grants here last differently.
        public var lasting: [AgentScope: Lasting]
        // The bound on every session of the client, when it is below Full (ADR-0143).
        public var limit: AgentProfile?
        // False where a machine the agent made gets its access and no grant is left: nothing to revoke, only Allow….
        public var hasGrants = true

        public var id: String { "\(client)|\(target)" }

        // Two 24 Hours grants made at different times end at different times.
        public var isMixed: Bool {
            Set(lasting.values).count > 1
        }
    }

    public struct ClientGroup: Identifiable, Hashable, Sendable {
        public var known: KnownClient
        public var targets: [TargetRow]
        public var created: [CreatorAccess]

        public var id: String { known.client.key }
    }

    // A row of the list: a question, a grant, a machine the agent made, or an agent with nothing allowed.
    public enum Selection: Hashable, Sendable {
        case question(WaitingQuestion.ID)
        case grant(client: String, target: PermissionTarget)
        case creator(VirtualMachineID)
        case agent(String)
    }

    // A change that failed, which the window's alert words as a RecoverableFailure (ADR-0104).
    public struct Failure: Identifiable, Sendable {
        public enum Action: Hashable, Sendable {
            case save, revoke
            // An agent's Access Limit (ADR-0143).
            case profile
        }

        public let id = UUID()
        public var action: Action
        public var error: any Error
    }

    public private(set) var permissions = AgentPermissions()
    public private(set) var isLoaded = false
    // Why the last read failed: with Try Again before the first, and above the rows it left after.
    public private(set) var problem: (any Error)?
    public var failure: Failure?
    // The Machine picker's choice; nil is every machine.
    public var machine: VirtualMachineID?
    @ObservationIgnored private let access: any AgentAccessService
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private var reads = 0

    public init(
        access: any AgentAccessService, now: @escaping @Sendable () -> Date = { .now }, timing: Timing = Timing()
    ) {
        self.access = access
        self.now = now
        self.timing = timing
    }

    public func load() async {
        _ = try? await read()
    }

    // The list takes only the latest read, so a slow one never puts back what a later one replaced; the caller gets
    // what it read either way. Ended grants go here, so a grant that ends while the list shows goes at the next read.
    private func read() async throws -> AgentPermissions {
        reads += 1
        let read = reads
        do {
            var permissions = try await access.permissions()
            let now = now()
            permissions.grants.removeAll { $0.isExpired(at: now) }
            guard read == reads else { return permissions }
            // A read each few seconds changes nothing the list shows most of the time.
            if permissions != self.permissions {
                self.permissions = permissions
            }
            if problem != nil {
                problem = nil
            }
            if !isLoaded {
                isLoaded = true
            }
            return permissions
        } catch {
            if read == reads {
                problem = error
            }
            throw error
        }
    }

    // While Permissions shows: a read now and one each `timing.refresh`, so a grant made on the command line or in
    // another window shows; the view reads again at once when a question comes or goes.
    public func follow() async {
        while !Task.isCancelled {
            await load()
            try? await Task.sleep(for: timing.refresh)
        }
    }

    // Each client by its signature, with its grants by target and the machines it made.
    public var groups: [ClientGroup] {
        permissions.clients.map { known in
            ClientGroup(
                known: known, targets: listed(of: known.client.key),
                created: permissions.creatorAccess.filter { $0.client == known.client.key })
        }
    }

    // The search matches an agent's name and developer, and the machine a row names; an agent the search names keeps
    // every row, and one without rows its empty group. The Machine picker keeps the rows of its machine alone.
    public func groups(matching search: String) -> [ClientGroup] {
        let query = SearchQuery(search)
        guard !query.isEmpty || machine != nil else { return groups }
        return groups.compactMap { group in
            let agent = Self.words(of: group.known.client)
            var found = group
            found.targets = group.targets.filter {
                shows($0.target) && query.matches(agent + [machineName(of: $0.target)])
            }
            found.created = group.created.filter {
                shows(.machine($0.machine)) && query.matches(agent + [name(of: $0.machine)])
            }
            let keepsEmpty = machine == nil && !query.isEmpty && query.matches(agent)
            return found.targets.isEmpty && found.created.isEmpty && !keepsEmpty ? nil : found
        }
    }

    // The questions that wait, by the same search and machine; a paired Mac's machines are not this Mac's.
    public func waiting(_ questions: [WaitingQuestion], matching search: String) -> [WaitingQuestion] {
        let query = SearchQuery(search)
        return questions.filter { waiting in
            if let machine {
                guard waiting.mac == nil, waiting.question.subject.target == .machine(machine) else { return false }
            }
            return query.matches(
                Self.words(of: waiting.question.client) + [
                    Self.machineName(of: waiting.question.subject), waiting.macName,
                ])
        }
    }

    private func shows(_ target: PermissionTarget) -> Bool {
        machine.map { target == .machine($0) } ?? true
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
        case .egress(let question): question.machineName
        }
    }

    // The Machine picker's choices: the library's machines, then the others osmatesd names.
    public func machineFilter(
        library: [(id: VirtualMachineID, name: String)], temporary: Set<VirtualMachineID> = []
    ) -> MachineFilter {
        let listed = Set(library.map(\.id))
        let others = permissions.machineNames.filter { !listed.contains($0.key) }.map {
            AuditedMachine(id: $0.key, names: [$0.value], isEphemeral: temporary.contains($0.key))
        }
        return MachineFilter(library: library, audited: others)
    }

    public func client(_ key: String) -> AgentClient? {
        permissions.clients.first { $0.client.key == key }?.client
    }

    public func known(_ key: String) -> KnownClient? {
        permissions.clients.first { $0.client.key == key }
    }

    public func name(of machine: VirtualMachineID) -> String? {
        permissions.machineNames[machine]
    }

    // The agent a row belongs to, which the inspector shows and the Agent menu acts on.
    public func agent(of selection: Selection?, among questions: [WaitingQuestion]) -> AgentClient? {
        switch selection {
        case .question(let id)?: questions.first { $0.id == id }?.question.client
        case .grant(let key, _)?, .agent(let key)?: client(key)
        case .creator(let machine)?: creator(of: machine).flatMap { client($0.client) }
        case nil: nil
        }
    }

    // This Mac's record of a row's agent. A paired Mac's question may name a client with the same key here, whose
    // Access Limit and dates are this Mac's, not that Mac's (ADR-0151 point 7).
    public func known(of selection: Selection?, among questions: [WaitingQuestion]) -> KnownClient? {
        if case .question(let id)? = selection, questions.first(where: { $0.id == id })?.mac != nil { return nil }
        return agent(of: selection, among: questions).flatMap { known($0.key) }
    }

    public func row(_ selection: Selection?) -> TargetRow? {
        guard case .grant(let key, let target)? = selection else { return nil }
        return listed(of: key).first { $0.target == target }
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

    // The person's bound on every session of the client; nil until they set one, which bounds as Full (ADR-0143).
    public func profile(of client: String) -> AgentProfile? {
        known(client)?.profile
    }

    // The inspector's Access Limit: osmatesd answers with the permissions as they are now, which the list takes.
    public func setProfile(_ profile: AgentProfile, of client: String) async {
        guard known(client).map({ ($0.profile ?? .full) != profile }) == true else { return }
        do {
            permissions = try await access.setClientProfile(ClientProfileRequest(client: client, profile: profile))
        } catch {
            failure = Failure(action: .profile, error: error)
            await load()
        }
    }

    // The bound when it holds the client below Full.
    public func limit(of client: String) -> AgentProfile? {
        profile(of: client).flatMap { $0 < .full ? $0 : nil }
    }

    public func creator(of machine: VirtualMachineID) -> CreatorAccess? {
        permissions.creatorAccess.first { $0.machine == machine }
    }

    // Where a made machine's access comes from: what the agent may do on the origin, or on new machines.
    public static func source(of made: CreatorAccess) -> PermissionTarget {
        made.origin.map(PermissionTarget.machine) ?? .newMachines
    }

    // Where a creator row's link goes: the agent's row on the source, which allows nothing when no grant is left there;
    // on a clone of a machine the agent made and holds no grant on, that machine's creator row. Nil once the origin is
    // gone, which gives the clone nothing.
    public func selection(sourceOf made: CreatorAccess) -> Selection? {
        selection(sourceOf: made, among: rows(of: made.client))
    }

    private func selection(sourceOf made: CreatorAccess, among rows: [TargetRow]) -> Selection? {
        let target = Self.source(of: made)
        if case .machine(let origin) = target {
            guard name(of: origin) != nil else { return nil }
            if !rows.contains(where: { $0.target == target }), creator(of: origin)?.client == made.client {
                return .creator(origin)
            }
        }
        return .grant(client: made.client, target: target)
    }

    // Show Permissions of a creator row. The Machine picker goes back to every machine, and the search is cleared, when
    // either would hide the row.
    public func reveal(sourceOf made: CreatorAccess, search: inout String) -> Selection? {
        guard let selection = selection(sourceOf: made) else { return nil }
        if !lists(selection, matching: search) {
            machine = nil
        }
        if !lists(selection, matching: search) {
            search = ""
        }
        return selection
    }

    private func lists(_ selection: Selection, matching search: String) -> Bool {
        let groups = groups(matching: search)
        switch selection {
        case .grant(let client, let target):
            return groups.contains { $0.id == client && $0.targets.contains { $0.target == target } }
        case .creator(let machine):
            return groups.contains { $0.created.contains { $0.machine == machine } }
        case .agent(let client):
            return groups.contains { $0.id == client }
        case .question:
            return true
        }
    }

    // An expired 24 Hours grant gives nothing, so it shows nowhere.
    private func current(of client: String, in permissions: AgentPermissions? = nil) -> [PermissionGrant] {
        let now = now()
        return (permissions ?? self.permissions).grants.filter { $0.clientKey == client && !$0.isExpired(at: now) }
    }

    private func rows(of client: String) -> [TargetRow] {
        let grants = current(of: client)
        var targets: [PermissionTarget] = []
        for grant in grants where !targets.contains(grant.target) {
            targets.append(grant.target)
        }
        let limit = limit(of: client)
        return targets.map { target in
            let joined = grants.filter { $0.target == target }
            let giving = joined.filter { !$0.scopes.isEmpty }
            return TargetRow(
                client: client, target: target, scopes: Self.union(joined.map(\.scopes)),
                folders: joined.flatMap(\.folders), until: joined.compactMap(\.expiresAt).min(),
                duration: Self.longest((giving.isEmpty ? joined : giving).map(\.duration)),
                asksAgain: joined.contains(where: \.needsConfirmation), lasting: Self.lasting(of: giving),
                limit: limit)
        }
    }

    // Permissions' rows of a client: its grants, and each source of a machine it made that has none left, so a creator
    // row's link always has a row to select. A machine's Settings lists grants only.
    private func listed(of client: String) -> [TargetRow] {
        var rows = rows(of: client)
        for made in permissions.creatorAccess where made.client == client {
            guard case .grant(_, let target)? = selection(sourceOf: made, among: rows),
                !rows.contains(where: { $0.target == target })
            else { continue }
            rows.append(
                TargetRow(
                    client: client, target: target, scopes: [], folders: [], until: nil, duration: .always,
                    asksAgain: false, lasting: [:], limit: nil, hasGrants: false))
        }
        return rows
    }

    static func lasting(of grants: [PermissionGrant]) -> [AgentScope: Lasting] {
        var lasting: [AgentScope: Lasting] = [:]
        for grant in grants {
            for scope in grant.scopes {
                lasting[scope] = max(lasting[scope] ?? .session, Lasting(grant))
            }
        }
        return lasting
    }

    private static func union(_ sets: [Set<AgentScope>]) -> Set<AgentScope> {
        sets.reduce(into: Set<AgentScope>()) { $0.formUnion($1) }
    }

    private static func longest(_ durations: [GrantDuration]) -> GrantDuration {
        durations.contains(.always) ? .always : durations.contains(.day) ? .day : .session
    }

    // MARK: - The editor

    // The agents Allow an Agent… offers: those that can keep a grant past their session. Programs in a machine have a
    // switch in its settings instead (ADR-0131).
    public var editableClients: [KnownClient] {
        permissions.clients.filter { $0.client.kind != .guest && !GrantEditor.durations(of: $0.client).isEmpty }
    }

    // The machines the editor offers, in the library's order.
    public var machines: [(id: VirtualMachineID, name: String)] {
        MachineOrder.sorted(permissions.machineNames.map { (id: $0.key, name: $0.value) }, name: \.name, id: \.id)
    }

    // Allow an Agent… with the client or the machine to pick, or Edit… of a client's grants on a target. Choose
    // Program… gives the editor a program by its path instead of a client.
    public func editor(for client: AgentClient? = nil, target: PermissionTarget? = nil) -> GrantEditor {
        let editor = GrantEditor(client: client, target: target, picksClient: client == nil || target == nil)
        return loaded(editor)
    }

    // The editor once its client and machine are known: it starts from what that client has there, each scope with
    // its own time. End Session's markers, which give nothing, count for no duration.
    public func loaded(_ editor: GrantEditor) -> GrantEditor {
        loaded(editor, from: nil)
    }

    private func loaded(_ editor: GrantEditor, from permissions: AgentPermissions?) -> GrantEditor {
        var editor = editor
        // A program chosen by its path has nothing here until osmatesd reads its signature at Save.
        guard let client = editor.client, let target = editor.target else {
            editor.reset(start: nil, lasting: [:], sessionOnly: false)
            return editor
        }
        let grants = current(of: client.key, in: permissions).filter { $0.target == target }
        guard !grants.isEmpty else {
            editor.reset(start: nil, lasting: [:], sessionOnly: false)
            return editor
        }
        let giving = grants.filter { !$0.scopes.isEmpty }
        let durations = giving.map(\.duration)
        let longest: GrantDuration =
            durations.contains(.always) ? .always : durations.contains(.day) ? .day : Self.offered(client.kind)
        let duration = GrantEditor.durations(of: client).contains(longest) ? longest : Self.offered(client.kind)
        var folders: [FolderAllowance] = []
        for folder in grants.flatMap(\.folders) where !folders.contains(where: { $0.path == folder.path }) {
            folders.append(folder)
        }
        editor.reset(
            start: GrantEditor.Values(scopes: Self.union(grants.map(\.scopes)), folders: folders, duration: duration),
            lasting: Self.lasting(of: giving),
            sessionOnly: !durations.isEmpty && durations.allSatisfy { $0 == .session })
        return editor
    }

    nonisolated static func offered(_ kind: AgentClient.Kind) -> GrantDuration {
        kind.durations.contains(.always) ? .always : .day
    }

    // What changed, in a request or a few: scopes unticked are revoked and scopes ticked added, so what the client got
    // elsewhere while the sheet was open stays. A Save that replaces every grant there, or copies with their folders,
    // first reads osmatesd again and stops if they changed since the sheet opened. A failure stays on the
    // editor, which the sheet shows.
    @discardableResult
    public func save(_ editor: inout GrantEditor) async -> Bool {
        guard editor.canSave, let reference = editor.reference, let target = editor.target else { return false }
        editor.problem = nil
        var sent = 0
        do {
            if let client = editor.client, editor.replaces || editor.refolds {
                // Its own read, which a refresh that started later keeps out of the list but not out of this check.
                let fresh = loaded(GrantEditor(client: client, target: target), from: try await read())
                if fresh.start != editor.start || fresh.lasting != editor.lasting {
                    editor.rebase(on: fresh)
                    editor.problem = .changedElsewhere
                    return false
                }
            }
            for change in editor.changes {
                switch change {
                case .grant(let scopes, let folders, let duration, let replacing):
                    _ = try await access.grant(
                        GrantRequest(
                            client: reference, target: Self.grantTarget(target), scopes: scopes, folders: folders,
                            duration: duration, replacing: replacing))
                case .revoke(let scopes):
                    _ = try await access.revoke(
                        RevokeRequest(client: reference, target: Self.revokeTarget(target), scopes: scopes))
                }
                sent += 1
            }
            await load()
            return true
        } catch {
            editor.problem = .refused(Explanation(error))
            // A revoke that went through before the grant failed is what the next Save starts from.
            if sent > 0, let client = editor.client, let fresh = try? await read() {
                editor.rebase(on: loaded(GrantEditor(client: client, target: target), from: fresh))
            } else {
                await load()
            }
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

    // A request Save sends.
    public enum Change: Hashable, Sendable {
        case grant(Set<AgentScope>, folders: [FolderAllowance], duration: GrantDuration, replacing: Bool)
        case revoke(Set<AgentScope>)
    }

    public enum Problem: Hashable, Sendable {
        // What the client may do there changed since the sheet opened; the sheet now starts from it.
        case changedElsewhere
        case refused(Explanation)
    }

    // An agent OSMates has seen, or a program the person chose by its path (Choose Program…), never both.
    public enum Agent: Hashable, Sendable {
        case known(AgentClient)
        case program(String)
    }

    public var client: AgentClient? {
        didSet {
            if client != nil {
                program = nil
            }
            let durations = Self.durations(of: client)
            if !durations.contains(values.duration), let longest = durations.last {
                values.duration = longest
            }
        }
    }
    // The executable's path, whose signature osmatesd reads when Save grants: as `osmates agents allow <path>` names
    // a program that has not asked yet (ADR-0077 point 2).
    public var program: String? {
        didSet {
            if program != nil {
                client = nil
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
    // Each scope's own time there now.
    public private(set) var lasting: [AgentScope: PermissionsModel.Lasting]
    // Its grants there are session grants, which Save turns into 24 Hours or Always.
    public private(set) var sessionOnly: Bool
    // Allow an Agent…: the person picks the client, and the machine unless a machine's pane fixed it.
    public let picksClient: Bool
    public var problem: Problem?

    public var agent: Agent? {
        get { client.map(Agent.known) ?? program.map(Agent.program) }
        set {
            switch newValue {
            case .known(let known): client = known
            case .program(let path): program = path
            case nil:
                client = nil
                program = nil
            }
        }
    }

    // What a request names: the client's key, or the program's path.
    public var reference: String? {
        client?.key ?? program
    }

    public init(
        client: AgentClient?, target: PermissionTarget?, start: Values? = nil, sessionOnly: Bool = false,
        picksClient: Bool = false
    ) {
        self.client = client
        self.target = target
        self.start = start
        lasting = [:]
        self.sessionOnly = sessionOnly
        self.picksClient = picksClient
        values = start ?? Self.fresh(client: client, target: target)
    }

    private static func fresh(client: AgentClient?, target: PermissionTarget?) -> Values {
        Values(
            scopes: target == .newMachines ? [.lifecycle] : [],
            duration: client.map { PermissionsModel.offered($0.kind) } ?? .day)
    }

    // What the client has on the target, which the values become; values the person ticked for a client with nothing
    // there stay.
    mutating func reset(start: Values?, lasting: [AgentScope: PermissionsModel.Lasting], sessionOnly: Bool) {
        if let start {
            values = start
        } else if self.start != nil {
            values = Self.fresh(client: client, target: target)
        }
        self.start = start
        self.lasting = lasting
        self.sessionOnly = sessionOnly
    }

    // What osmatesd has now becomes what Save compares with, the person's own changes made again on it: after a change
    // elsewhere, and after a Save that went through in part.
    mutating func rebase(on fresh: GrantEditor) {
        let before = start?.scopes ?? []
        let removed = before.subtracting(values.scopes)
        var added = values.scopes.subtracting(before)
        // Copies with other folders stay ticked, whatever a Save that went through in part revoked.
        let copies = refolds ? copiesDuration : nil
        if copies != nil {
            added.insert(.hostTransfer)
        }
        let now = fresh.start?.scopes ?? []
        values.scopes = now.subtracting(removed).union(added).intersection(offeredScopes)
        if values.folders == start?.folders ?? [] {
            values.folders = values.scopes.contains(.hostTransfer) ? fresh.start?.folders ?? [] : []
        }
        if let start, values.duration == start.duration, let fresh = fresh.start {
            values.duration = fresh.duration
        }
        // Copies revoked are now ticked anew, which the duration is for, so they keep the time they had.
        if let copies, !now.contains(.hostTransfer), added == [.hostTransfer] {
            values.duration = copies
        }
        start = fresh.start
        lasting = fresh.lasting
        sessionOnly = fresh.sessionOnly
    }

    public var isNew: Bool {
        start == nil
    }

    // Its scopes there last differently, so each shows its own time and the duration is for what is ticked now. Two
    // 24 Hours grants made at different times end at different times.
    public var isMixed: Bool {
        Set(lasting.values).count > 1
    }

    // New machines take lifecycle only; a scope a target cannot take is not offered.
    public var offeredScopes: [AgentScope] {
        target == .newMachines ? [.lifecycle] : AgentScope.allCases
    }

    // As the client's signature allows, never for a session: only a question names one. A program chosen by its path
    // may have any, which osmatesd checks against its signature.
    public var durations: [GrantDuration] {
        Self.durations(of: client)
    }

    static func durations(of client: AgentClient?) -> [GrantDuration] {
        (client?.kind.durations ?? [.day, .always]).filter { $0 != .session }
    }

    // Save gives every scope ticked the chosen time in place of every grant there: for a duration chosen while they
    // last alike, and for session grants.
    public var replaces: Bool {
        guard let start, !values.scopes.isEmpty else { return false }
        return sessionOnly || (!isMixed && values.duration != start.duration)
    }

    // Copies stay ticked with other folders: Save revokes copies there, which takes their folders, and gives them again
    // with these. What else it may do there keeps its own time.
    public var refolds: Bool {
        guard let start, !replaces else { return false }
        return start.scopes.contains(.hostTransfer) && values.scopes.contains(.hostTransfer)
            && values.folders != start.folders
    }

    // Copies given again keep their kind of time, so 24 Hours never becomes Always; it counts from the Save.
    public var copiesDuration: GrantDuration {
        guard let kept = lasting[.hostTransfer]?.duration, durations.contains(kept) else { return values.duration }
        return kept
    }

    public var changes: [Change] {
        guard let start else {
            guard !values.scopes.isEmpty else { return [] }
            return [
                .grant(values.scopes, folders: folders(for: values.scopes), duration: values.duration, replacing: false)
            ]
        }
        // The scopes the sheet saw, so one given elsewhere while it was open stays.
        if values.scopes.isEmpty {
            return start.scopes.isEmpty ? [] : [.revoke(start.scopes)]
        }
        if replaces {
            return [
                .grant(values.scopes, folders: folders(for: values.scopes), duration: values.duration, replacing: true)
            ]
        }
        var removed = start.scopes.subtracting(values.scopes)
        var added = values.scopes.subtracting(start.scopes)
        var copies: Change?
        if refolds {
            removed.insert(.hostTransfer)
            if copiesDuration == values.duration {
                added.insert(.hostTransfer)
            } else {
                copies = .grant([.hostTransfer], folders: values.folders, duration: copiesDuration, replacing: false)
            }
        }
        var changes: [Change] = []
        if !removed.isEmpty {
            changes.append(.revoke(removed))
        }
        if !added.isEmpty {
            changes.append(.grant(added, folders: folders(for: added), duration: values.duration, replacing: false))
        }
        if let copies {
            changes.append(copies)
        }
        return changes
    }

    private func folders(for scopes: Set<AgentScope>) -> [FolderAllowance] {
        scopes.contains(.hostTransfer) ? values.folders : []
    }

    public var hasChanges: Bool {
        !changes.isEmpty
    }

    // Nothing ticked on an existing grant is Revoke.
    public var revokes: Bool {
        !isNew && values.scopes.isEmpty
    }

    public var canSave: Bool {
        reference != nil && target != nil && !durations.isEmpty && hasChanges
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

    // A folder once: by its path, which identifies its row.
    public mutating func add(folder path: String) {
        guard !values.folders.contains(where: { $0.path == path }) else { return }
        values.folders.append(FolderAllowance(path: path, readOnly: true))
    }

    public mutating func remove(folder path: String) {
        values.folders.removeAll { $0.path == path }
    }

    public mutating func setReadOnly(_ readOnly: Bool, folder path: String) {
        guard let index = values.folders.firstIndex(where: { $0.path == path }) else { return }
        values.folders[index].readOnly = readOnly
    }
}
