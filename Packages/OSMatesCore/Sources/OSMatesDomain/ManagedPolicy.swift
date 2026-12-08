import CoreFoundation
import Foundation

// A key an organization sets for OSMates through its MDM: a configuration profile's payload for the app's preference
// domain, which macOS keeps as managed preferences. A value counts only when the system says it is forced, so the
// person's own `defaults write` sets nothing (ADR-0195).
public enum ManagedKey: String, Codable, Hashable, Sendable, CaseIterable {
    case allowShares = "AllowShares"
    case allowClipboard = "AllowClipboard"
    case allowDragAndDrop = "AllowDragAndDrop"
    case allowRemoteLocal = "AllowRemoteLocal"
    case allowRemoteNetwork = "AllowRemoteNetwork"
    case allowRemoteTailnet = "AllowRemoteTailnet"
    case allowRemoteCloudClients = "AllowRemoteCloudClients"
    case requiredEgress = "RequiredEgress"
    case egressRules = "EgressRules"
    // The daily audit export's folder and how many exports it keeps (ADR-0196).
    case auditExportFolder = "AuditExportFolder"
    case auditExportKeep = "AuditExportKeep"
    // The organization's images: the repositories they come from, whether new machines may come from anything else,
    // and the keys that sign them (ADR-0197).
    case imageRepositories = "ImageRepositories"
    case allowOtherMachineSources = "AllowOtherMachineSources"
    case imageSigningKeys = "ImageSigningKeys"
    // The team this Mac reports to once the person signs in and an admin of the team approves it (ADR-0239).
    case organizationTeam = "OrganizationTeam"

    // The app's bundle identifier, which a profile's payload names.
    public static let domain = "com.osmates.OSMates"

    public enum ValueKind: String, Hashable, Sendable, CaseIterable {
        case boolean, string, strings
        // An absolute path, or one from the person's home folder with `~/`.
        case path
        case count
        // `registry/repository` names, without a tag or a digest.
        case repositories
        // Public keys in PEM.
        case keys
        // A team's ID on the account service.
        case team
    }

    public var kind: ValueKind {
        switch self {
        case .requiredEgress: .string
        case .egressRules: .strings
        case .auditExportFolder: .path
        case .auditExportKeep: .count
        case .imageRepositories: .repositories
        case .imageSigningKeys: .keys
        case .organizationTeam: .team
        case .allowShares, .allowClipboard, .allowDragAndDrop, .allowRemoteLocal, .allowRemoteNetwork,
            .allowRemoteTailnet, .allowRemoteCloudClients, .allowOtherMachineSources:
            .boolean
        }
    }

    // What it governs, as `osmates policy` and the refusals name it.
    public var setting: String {
        switch self {
        case .allowShares: "shared folders"
        case .allowClipboard: "the clipboard between machines and this Mac"
        case .allowDragAndDrop: "dragging files between machine windows and this Mac"
        case .allowRemoteLocal: "MCP over HTTP on this Mac"
        case .allowRemoteNetwork: "connections from the person's other Macs"
        case .allowRemoteTailnet: "the browser at this Mac's tailnet name"
        case .allowRemoteCloudClients: "cloud clients through Tailscale Funnel"
        case .requiredEgress: "each machine's network access"
        case .egressRules: "the destinations an allowlist may hold"
        case .auditExportFolder: "the folder the audit trail is exported to each day"
        case .auditExportKeep: "how many audit exports that folder keeps"
        case .imageRepositories: "the repositories of the organization's images"
        case .allowOtherMachineSources: "new machines from anything but the organization's images"
        case .imageSigningKeys: "the keys the organization's images are signed with"
        case .organizationTeam: "the team this Mac reports to"
        }
    }
}

// A value as the preferences system holds it, read without trusting its type.
public enum ManagedValue: Hashable, Sendable {
    case boolean(Bool)
    case string(String)
    case array([ManagedValue])
    case integer(Int)
    // A type no key takes, by its name: a number, a date, data or a dictionary.
    case other(String)

    // A property list value, as CFPreferences or PropertyListSerialization give it; a number is never a boolean.
    public init(propertyList value: Any) {
        if let number = value as? NSNumber {
            self =
                CFGetTypeID(number) == CFBooleanGetTypeID()
                ? .boolean(number.boolValue)
                : CFNumberIsFloatType(number) ? .other("number") : .integer(number.intValue)
        } else if let text = value as? String {
            self = .string(text)
        } else if let items = value as? [Any] {
            self = .array(items.map(ManagedValue.init(propertyList:)))
        } else if value is Date {
            self = .other("date")
        } else if value is Data {
            self = .other("data")
        } else if value is [String: Any] {
            self = .other("dictionary")
        } else {
            self = .other("value")
        }
    }

    var typeName: String {
        switch self {
        case .boolean: "boolean"
        case .string: "string"
        case .array: "array"
        case .integer: "number"
        case .other(let name): name
        }
    }
}

// A forced value no key takes as it is, which reads as the narrowest the key allows.
public struct ManagedProblem: Codable, Hashable, Sendable, CustomStringConvertible {
    public var key: ManagedKey
    // What was wrong with it.
    public var reason: String

    public init(key: ManagedKey, reason: String) {
        self.key = key
        self.reason = reason
    }

    public var description: String {
        "\(key.rawValue) \(reason)."
    }
}

// What the organization set, each nil when its key is not managed: the person's settings decide then (ADR-0195).
public struct ManagedPolicy: Codable, Hashable, Sendable {
    public var shares: Bool?
    public var clipboard: Bool?
    public var dragAndDrop: Bool?
    public var remoteLocal: Bool?
    public var remoteNetwork: Bool?
    public var remoteTailnet: Bool?
    public var remoteCloudClients: Bool?
    // The widest network access a machine may have: allowlist or blocked.
    public var requiredEgress: EgressMode?
    // The only rules an allowlist may hold.
    public var egressRules: [EgressRule]?
    // As the profile gives it; the daily export expands `~/` (ADR-0196).
    public var auditExportFolder: String?
    public var auditExportKeep: Int?
    // Where the organization's images come from, each `registry/repository` (ADR-0197).
    public var imageRepositories: [RegistryReference]?
    // False: new machines come only from templates pulled from `imageRepositories`.
    public var otherMachineSources: Bool?
    // Set, even empty: every pull needs a signature by one of them.
    public var imageSigningKeys: [ImageSigningKey]?
    // The team this Mac asks to report to (ADR-0239).
    public var organizationTeam: AccountTeamID?
    public var problems: [ManagedProblem]

    public init(
        shares: Bool? = nil, clipboard: Bool? = nil, dragAndDrop: Bool? = nil, remoteLocal: Bool? = nil,
        remoteNetwork: Bool? = nil, remoteTailnet: Bool? = nil, remoteCloudClients: Bool? = nil,
        requiredEgress: EgressMode? = nil, egressRules: [EgressRule]? = nil, problems: [ManagedProblem] = []
    ) {
        self.shares = shares
        self.clipboard = clipboard
        self.dragAndDrop = dragAndDrop
        self.remoteLocal = remoteLocal
        self.remoteNetwork = remoteNetwork
        self.remoteTailnet = remoteTailnet
        self.remoteCloudClients = remoteCloudClients
        self.requiredEgress = requiredEgress
        self.egressRules = egressRules
        self.problems = problems
    }

    public static let unmanaged = ManagedPolicy()

    // The forced values by key; an unknown key is left alone. A value of the wrong kind reads as the narrowest, so a
    // mistake in a profile never opens what the organization meant to close.
    public init(values: [String: ManagedValue]) {
        self.init()
        for key in ManagedKey.allCases {
            guard let value = values[key.rawValue] else { continue }
            switch key.kind {
            case .boolean:
                if case .boolean(let allowed) = value {
                    set(key, allowed)
                } else {
                    set(key, false)
                    note(key, "holds a \(value.typeName), not a boolean, so it reads as false")
                }
            case .string:
                if case .string(let text) = value, let mode = EgressMode(rawValue: text.lowercased()), mode != .open {
                    requiredEgress = mode
                } else {
                    requiredEgress = .blocked
                    let found = if case .string(let text) = value { "\"\(text)\"" } else { "a \(value.typeName)" }
                    note(key, "holds \(found), not allowlist or blocked, so it reads as blocked")
                }
            case .strings:
                egressRules = rules(of: value)
            case .path:
                if case .string(let text) = value, text.hasPrefix("/") || text.hasPrefix("~/") {
                    auditExportFolder = text
                } else {
                    note(key, "holds no absolute path, so no export runs for it")
                }
            case .count:
                if case .integer(let count) = value, (1...3650).contains(count) {
                    auditExportKeep = count
                } else {
                    note(key, "holds no number from 1 to 3650, so it is left out")
                }
            case .repositories:
                imageRepositories = repositories(of: value)
            case .keys:
                imageSigningKeys = signingKeys(of: value)
            case .team:
                // It opens nothing, so a broken value reads as not set and asks no team.
                if case .string(let text) = value, let team = AccountTeamID(text) {
                    organizationTeam = team
                } else {
                    let found = if case .string(let text) = value { "\"\(text)\"" } else { "a \(value.typeName)" }
                    note(key, "holds \(found), not a team's ID, so this Mac asks no team")
                }
            }
        }
    }

    // Each `registry/repository` that parses; anything else is left out, so no image comes from it.
    private mutating func repositories(of value: ManagedValue) -> [RegistryReference] {
        let key = ManagedKey.imageRepositories
        guard case .array(let items) = value else {
            note(key, "holds a \(value.typeName), not an array of repositories, so no repository is the organization's")
            return []
        }
        var repositories: [RegistryReference] = []
        for item in items {
            guard case .string(let text) = item else {
                note(key, "holds a \(item.typeName) among its repositories, which is left out")
                continue
            }
            switch ImageRepository.parse(text) {
            case .success(let repository):
                if !repositories.contains(repository) { repositories.append(repository) }
            case .failure(let reason):
                note(key, "holds \"\(text)\", which is left out: \(reason)")
            }
        }
        return repositories
    }

    // Each key that reads as one; anything else is left out, so it signs nothing.
    private mutating func signingKeys(of value: ManagedValue) -> [ImageSigningKey] {
        let key = ManagedKey.imageSigningKeys
        guard case .array(let items) = value else {
            note(key, "holds a \(value.typeName), not an array of keys, so no image is signed by one")
            return []
        }
        var keys: [ImageSigningKey] = []
        for (index, item) in items.enumerated() {
            guard case .string(let text) = item else {
                note(key, "holds a \(item.typeName) among its keys, which is left out")
                continue
            }
            do {
                let signing = try ImageSigningKey(pem: text)
                if !keys.contains(signing) { keys.append(signing) }
            } catch {
                note(key, "holds a key at \(index + 1) that is left out: \(error.description)")
            }
        }
        return keys
    }

    // Each rule that parses; anything else is left out, so it allows nothing.
    private mutating func rules(of value: ManagedValue) -> [EgressRule] {
        guard case .array(let items) = value else {
            note(.egressRules, "holds a \(value.typeName), not an array of rules, so no rule is allowed")
            return []
        }
        var rules: [EgressRule] = []
        for item in items {
            guard case .string(let text) = item else {
                note(.egressRules, "holds a \(item.typeName) among its rules, which is left out")
                continue
            }
            do {
                rules.append(try EgressRule(text))
            } catch {
                note(.egressRules, "holds \"\(text)\", which is left out: \(error.description)")
            }
        }
        return EgressPolicy.distinct(rules)
    }

    private mutating func note(_ key: ManagedKey, _ reason: String) {
        problems.append(ManagedProblem(key: key, reason: reason))
    }

    private mutating func set(_ key: ManagedKey, _ allowed: Bool) {
        switch key {
        case .allowShares: shares = allowed
        case .allowClipboard: clipboard = allowed
        case .allowDragAndDrop: dragAndDrop = allowed
        case .allowRemoteLocal: remoteLocal = allowed
        case .allowRemoteNetwork: remoteNetwork = allowed
        case .allowRemoteTailnet: remoteTailnet = allowed
        case .allowRemoteCloudClients: remoteCloudClients = allowed
        case .allowOtherMachineSources: otherMachineSources = allowed
        case .requiredEgress, .egressRules, .auditExportFolder, .auditExportKeep, .imageRepositories,
            .imageSigningKeys, .organizationTeam:
            break
        }
    }

    // An Allow key's value; true for the egress keys, which `refusal(of:)` judges.
    public func allows(_ key: ManagedKey) -> Bool {
        switch key {
        case .allowShares: shares != false
        case .allowClipboard: clipboard != false
        case .allowDragAndDrop: dragAndDrop != false
        case .allowRemoteLocal: remoteLocal != false
        case .allowRemoteNetwork: remoteNetwork != false
        case .allowRemoteTailnet: remoteTailnet != false
        case .allowRemoteCloudClients: remoteCloudClients != false
        case .allowOtherMachineSources: otherMachineSources != false
        case .requiredEgress, .egressRules, .auditExportFolder, .auditExportKeep, .imageRepositories,
            .imageSigningKeys, .organizationTeam:
            true
        }
    }

    // The keys the organization set, in their order.
    public var managedKeys: [ManagedKey] {
        ManagedKey.allCases.filter { key in
            switch key {
            case .requiredEgress: requiredEgress != nil
            case .egressRules: egressRules != nil
            case .auditExportFolder: auditExportFolder != nil
            case .auditExportKeep: auditExportKeep != nil
            case .imageRepositories: imageRepositories != nil
            case .imageSigningKeys: imageSigningKeys != nil
            case .organizationTeam: organizationTeam != nil
            default: value(of: key) != nil
            }
        }
    }

    // Whether a setting shows as managed: an Allow key that turns it off, or an egress key at all.
    public func manages(_ key: ManagedKey) -> Bool {
        switch key {
        case .requiredEgress, .egressRules: egressRequirement != nil
        case .auditExportFolder: auditExportFolder != nil
        case .auditExportKeep: auditExportKeep != nil
        case .imageRepositories: imageRepositories != nil
        case .imageSigningKeys: imageSigningKeys != nil
        case .organizationTeam: organizationTeam != nil
        default: !allows(key)
        }
    }

    public var isEmpty: Bool {
        managedKeys.isEmpty
    }

    func value(of key: ManagedKey) -> Bool? {
        switch key {
        case .allowShares: shares
        case .allowClipboard: clipboard
        case .allowDragAndDrop: dragAndDrop
        case .allowRemoteLocal: remoteLocal
        case .allowRemoteNetwork: remoteNetwork
        case .allowRemoteTailnet: remoteTailnet
        case .allowRemoteCloudClients: remoteCloudClients
        case .allowOtherMachineSources: otherMachineSources
        case .requiredEgress, .egressRules, .auditExportFolder, .auditExportKeep, .imageRepositories,
            .imageSigningKeys, .organizationTeam:
            nil
        }
    }

    // MARK: - Network access

    // RequiredEgress, or allowlist when EgressRules alone is set.
    public var egressRequirement: EgressMode? {
        requiredEgress ?? (egressRules != nil ? .allowlist : nil)
    }

    // The key a machine's policy breaks: wider than the requirement, or an allowlist rule outside EgressRules.
    public func refusal(of policy: EgressPolicy) -> ManagedKey? {
        guard let required = egressRequirement else { return nil }
        if policy.mode > required {
            return requiredEgress != nil ? .requiredEgress : .egressRules
        }
        if policy.mode == .allowlist, let allowed = egressRules, !Set(policy.rules).isSubset(of: Set(allowed)) {
            return .egressRules
        }
        return nil
    }

    // What a run takes: the machine's policy within what the organization allows. Open within an allowlist is every
    // rule EgressRules allows, or the rules the machine keeps for one.
    public func narrowed(_ policy: EgressPolicy) -> EgressPolicy {
        guard let required = egressRequirement, refusal(of: policy) != nil else { return policy }
        switch (required, policy.mode) {
        case (.blocked, _), (_, .blocked):
            return EgressPolicy(mode: .blocked, rules: policy.rules)
        case (_, .open):
            return EgressPolicy(mode: .allowlist, rules: egressRules ?? policy.rules)
        case (_, .allowlist):
            let kept = egressRules.map { allowed in policy.rules.filter(allowed.contains) }
            return EgressPolicy(mode: .allowlist, rules: kept ?? policy.rules)
        }
    }

    // The network access a new machine records: the one it asks for, else open within the organization's.
    public func egress(forNew requested: EgressPolicy?) -> EgressPolicy? {
        if let requested { return requested }
        let narrowed = narrowed(.open)
        return narrowed == .open ? nil : narrowed
    }

    // MARK: - Requests

    // A change the organization forbids; turning something off or narrowing the network never is. An edit that leaves
    // the network as it was narrows nothing, so on a machine outside the keys it is refused like a widening.
    public func refusal(of change: MachineSettingChange, current: EgressPolicy) -> ManagedKey? {
        switch change {
        case .clipboard(let sharing) where sharing != .off && !allows(.allowClipboard): .allowClipboard
        case .share where !allows(.allowShares): .allowShares
        case .shareReadOnly(_, false) where !allows(.allowShares): .allowShares
        case .dragAndDrop(true) where !allows(.allowDragAndDrop): .allowDragAndDrop
        case .egress(let edit):
            Self.changes(edit.applied(to: current), current) && edit.narrows(current)
                ? nil : refusal(of: edit.applied(to: current))
        default: nil
        }
    }

    private static func changes(_ result: EgressPolicy, _ current: EgressPolicy) -> Bool {
        result.mode != current.mode || Set(result.rules) != Set(current.rules)
    }

    // A new machine's request: a clipboard or network access it names that the organization forbids, or the template
    // for Xcode work, whose set-up shares the Mac's Xcode (ADR-0179).
    public func refusal(of request: MachineRequest, sharesXcode: Bool) -> ManagedKey? {
        if let clipboard = request.clipboard, clipboard != .off, !allows(.allowClipboard) { return .allowClipboard }
        if sharesXcode, !allows(.allowShares) { return .allowShares }
        return request.egress.flatMap(refusal(of:))
    }

    // A clone's request: the shares, clipboard or network access it names.
    public func refusal(of request: CloneRequest) -> ManagedKey? {
        if request.shares?.isEmpty == false, !allows(.allowShares) { return .allowShares }
        if let clipboard = request.clipboard, clipboard != .off, !allows(.allowClipboard) { return .allowClipboard }
        return request.egress.flatMap(refusal(of:))
    }

    // A run as the organization allows it, and the keys that changed it; its configuration keeps the person's settings.
    public func apply(to spec: inout VirtualMachineSpec) -> [ManagedKey] {
        var keys: [ManagedKey] = []
        if !allows(.allowShares), spec.shares?.isEmpty == false {
            spec.shares = nil
            keys.append(.allowShares)
        }
        if !allows(.allowClipboard), (spec.clipboard ?? .off) != .off {
            spec.clipboard = .off
            keys.append(.allowClipboard)
        }
        if let key = refusal(of: spec.egressPolicy) {
            let narrowed = narrowed(spec.egressPolicy)
            spec.egress = narrowed == .open ? nil : narrowed
            keys.append(key)
        }
        return keys
    }

    // What a start says of the keys that changed its run.
    public static func startNote(_ keys: [ManagedKey]) -> String? {
        guard !keys.isEmpty else { return nil }
        let parts = keys.map { key in
            switch key {
            case .allowShares: "no shared folders (AllowShares)"
            case .allowClipboard: "no clipboard (AllowClipboard)"
            default: "narrower network access (\(key.rawValue))"
            }
        }
        return "Your organization's policy gives this run " + Self.list(parts) + "."
    }

    // MARK: - Remote

    // What Remote serves: the person's switches within the organization's. Cloud clients go with the tailnet page.
    public func apply(to settings: RemoteSettings) -> RemoteSettings {
        let tailnet = settings.tailnet && allows(.allowRemoteTailnet)
        return RemoteSettings(
            local: settings.local && allows(.allowRemoteLocal),
            network: settings.network && allows(.allowRemoteNetwork), tailnet: tailnet,
            cloudClients: tailnet && settings.cloudClients && allows(.allowRemoteCloudClients))
    }

    // Turning on what the organization turned off; turning anything off never is.
    public func refusal(of change: RemoteSettingsChange) -> ManagedKey? {
        let asked: [(Bool?, ManagedKey)] = [
            (change.local, .allowRemoteLocal), (change.network, .allowRemoteNetwork),
            (change.tailnet, .allowRemoteTailnet), (change.cloudClients, .allowRemoteCloudClients),
        ]
        return asked.first { on, key in on == true && !allows(key) }?.1
    }

    // MARK: - Words

    // The keys the organization set, as `osmates policy` prints them.
    public var entries: [ManagedEntry] {
        managedKeys.map { key in
            switch key {
            case .requiredEgress: ManagedEntry(key: key, egress: requiredEgress)
            case .egressRules: ManagedEntry(key: key, rules: egressRules?.map(\.description))
            case .auditExportFolder: ManagedEntry(key: key, folder: auditExportFolder)
            case .auditExportKeep: ManagedEntry(key: key, count: auditExportKeep)
            case .imageRepositories: ManagedEntry(key: key, repositories: imageRepositories?.map(\.description))
            case .imageSigningKeys: ManagedEntry(key: key, keys: imageSigningKeys?.map(\.id))
            case .organizationTeam: ManagedEntry(key: key, team: organizationTeam?.rawValue)
            default: ManagedEntry(key: key, allowed: value(of: key))
            }
        }
    }

    // One sentence for agents of the keys that limit what they may ask; nil without one.
    public var summary: String? {
        let parts = managedKeys.compactMap { key -> String? in
            switch key {
            case .requiredEgress, .egressRules:
                guard key == .requiredEgress || requiredEgress == nil, let mode = egressRequirement else { return nil }
                return "network access \(mode.title) or narrower (\(key.rawValue))"
            case .imageSigningKeys:
                return "only signed images pulled (\(key.rawValue))"
            case .allowOtherMachineSources:
                return allows(key) ? nil : "new machines only from the organization's images (\(key.rawValue))"
            case .auditExportFolder, .auditExportKeep, .imageRepositories, .organizationTeam:
                return nil
            default:
                return allows(key) ? nil : "\(key.setting) off (\(key.rawValue))"
            }
        }
        guard !parts.isEmpty else { return nil }
        return "This Mac's organization manages OSMates: " + Self.list(parts) + "."
    }

    static func list(_ parts: [String]) -> String {
        guard let last = parts.last else { return "" }
        return parts.count == 1 ? last : parts.dropLast().joined(separator: ", ") + " and " + last
    }
}

// One managed key as `osmates policy` prints it: an Allow key's value, or what the egress keys allow.
public struct ManagedEntry: Codable, Hashable, Sendable {
    public var key: ManagedKey
    // What it governs.
    public var setting: String
    public var allowed: Bool?
    public var egress: EgressMode?
    public var rules: [String]?
    public var folder: String?
    public var count: Int?
    // `registry/repository` names.
    public var repositories: [String]?
    // Each key's ID: the SHA-256 of its public key.
    public var keys: [String]?
    // A team's ID.
    public var team: String?

    public init(
        key: ManagedKey, allowed: Bool? = nil, egress: EgressMode? = nil, rules: [String]? = nil,
        folder: String? = nil, count: Int? = nil, repositories: [String]? = nil, keys: [String]? = nil,
        team: String? = nil
    ) {
        self.key = key
        setting = key.setting
        self.allowed = allowed
        self.egress = egress
        self.rules = rules
        self.folder = folder
        self.count = count
        self.repositories = repositories
        self.keys = keys
        self.team = team
    }
}

// `osmates policy --json`: the domain a profile's payload names, the keys it set and the values no key takes.
public struct ManagedPolicyReport: Codable, Hashable, Sendable {
    public var domain: String
    public var managed: [ManagedEntry]
    public var problems: [ManagedProblem]

    public init(_ policy: ManagedPolicy) {
        domain = ManagedKey.domain
        managed = policy.entries
        problems = policy.problems
    }
}

// What the organization refused, by its key and what it allows (ADR-0195).
public struct ManagedRefusal: Codable, Hashable, Sendable, CustomStringConvertible {
    public var key: ManagedKey
    public var requiredEgress: EgressMode?
    public var egressRules: [EgressRule]?

    public init(_ key: ManagedKey, requiredEgress: EgressMode? = nil, egressRules: [EgressRule]? = nil) {
        self.key = key
        self.requiredEgress = requiredEgress
        self.egressRules = egressRules
    }

    public init(_ key: ManagedKey, of policy: ManagedPolicy) {
        self.init(key, requiredEgress: policy.egressRequirement, egressRules: policy.egressRules)
    }

    static let shownRules = 10

    public var description: String {
        let named = "(managed key \(key.rawValue))"
        switch key {
        case .requiredEgress:
            let modes = requiredEgress == .blocked ? "Blocked" : "Allowed Destinations Only or Blocked"
            return "Your organization requires each machine's network access to be \(modes) \(named)."
        case .egressRules:
            let rules = (egressRules ?? []).map(\.description)
            guard !rules.isEmpty else {
                return "Your organization allows no destination in a machine's allowlist \(named)."
            }
            let shown = rules.prefix(Self.shownRules).joined(separator: ", ")
            let more = rules.count > Self.shownRules ? " and \(rules.count - Self.shownRules) more" : ""
            return "Your organization allows only these destinations in a machine's allowlist: \(shown)\(more) "
                + "\(named)."
        case .auditExportFolder, .auditExportKeep, .imageRepositories, .organizationTeam:
            return "Your organization sets \(key.setting) on this Mac \(named)."
        case .allowOtherMachineSources:
            return "Your organization allows new machines only from templates pulled from its own image repositories "
                + "\(named)."
        case .imageSigningKeys:
            return "Your organization allows only images signed with its keys \(named)."
        default:
            return "Your organization turned \(key.setting) off on this Mac \(named)."
        }
    }
}

// The forced values a configuration profile sets for the domain: from Apple's ManagedPreferences payload, whose
// `Forced` array holds `mcx_preference_settings`, or from a payload whose type is the domain, as some MDMs write it.
// Set-Once values are the person's to change, so they count for nothing (ADR-0195).
public enum ManagedProfile {
    public static let managedPreferences = "com.apple.ManagedClient.preferences"

    public enum Problem: Error, Hashable, Sendable, CustomStringConvertible {
        case notAProfile

        public var description: String {
            switch self {
            case .notAProfile: "the file is not a configuration profile: it has no PayloadContent array"
            }
        }
    }

    // `profile` as PropertyListSerialization reads it.
    public static func forcedValues(in profile: Any, domain: String = ManagedKey.domain) throws
        -> [String: ManagedValue]
    {
        guard let root = profile as? [String: Any], let payloads = root["PayloadContent"] as? [[String: Any]] else {
            throw Problem.notAProfile
        }
        var values: [String: ManagedValue] = [:]
        for payload in payloads {
            switch payload["PayloadType"] as? String {
            case managedPreferences:
                let domains = payload["PayloadContent"] as? [String: Any]
                let forced = (domains?[domain] as? [String: Any])?["Forced"] as? [[String: Any]] ?? []
                for entry in forced {
                    for (key, value) in entry["mcx_preference_settings"] as? [String: Any] ?? [:] {
                        values[key] = ManagedValue(propertyList: value)
                    }
                }
            case domain:
                for (key, value) in payload where !key.hasPrefix("Payload") {
                    values[key] = ManagedValue(propertyList: value)
                }
            default:
                continue
            }
        }
        return values
    }
}
