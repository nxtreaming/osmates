import Foundation

// A macOS version as softwareupdate lists it and the macOS guest agent reports it: 1 to 4 numbers of at most 3 digits
// joined by dots, compared number by number, a missing one counting as 0 (ADR-0133).
public struct MacOSVersion: Hashable, Sendable, Comparable, LosslessStringConvertible, Codable {
    public let components: [Int]

    public init?(_ description: String) {
        let parts = description.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var components: [Int] = []
        for part in parts {
            guard (1...3).contains(part.utf8.count), part.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                let value = Int(part)
            else { return nil }
            components.append(value)
        }
        self.components = components
    }

    init(components: [Int]) {
        self.components = components
    }

    // guest/info's `operating_system`, "macOS 27.0.1" (ADR-0080).
    public init?(operatingSystem: String) {
        guard operatingSystem.hasPrefix("macOS ") else { return nil }
        self.init(String(operatingSystem.dropFirst("macOS ".count)))
    }

    public var major: Int { components[0] }

    public var description: String {
        components.map(String.init).joined(separator: ".")
    }

    private var significant: ArraySlice<Int> {
        let last = components.lastIndex { $0 != 0 } ?? 0
        return components[...last]
    }

    public static func == (lhs: MacOSVersion, rhs: MacOSVersion) -> Bool {
        lhs.significant == rhs.significant
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(Array(significant))
    }

    public static func < (lhs: MacOSVersion, rhs: MacOSVersion) -> Bool {
        for index in 0..<max(lhs.components.count, rhs.components.count) {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let version = MacOSVersion(text) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "\(text) is not a version."))
        }
        self = version
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

// One item of `softwareupdate --list`. The guest is untrusted: the label is checked before it reaches an argument,
// and the title is guest text (ADR-0102).
public struct SoftwareUpdateItem: Codable, Hashable, Sendable {
    public var label: String
    public var title: String
    public var version: MacOSVersion?
    public var size: UInt64?
    public var isRecommended: Bool
    // Installing it restarts the machine, or shuts it down.
    public var restarts: Bool

    public init(
        label: String, title: String, version: MacOSVersion? = nil, size: UInt64? = nil, isRecommended: Bool = true,
        restarts: Bool = true
    ) {
        self.label = label
        self.title = title
        self.version = version
        self.size = size
        self.isRecommended = isRecommended
        self.restarts = restarts
    }
}

// The text of `softwareupdate --list` as macOS 27 prints it: a `* Label:` line, or `- Label:` for one not
// recommended, then a `Title:` line of comma-separated fields (softwareupdate(8)).
public enum SoftwareUpdateListing {
    public static let maximumBytes = 64 * 1024
    public static let maximumItems = 32
    public static let maximumLabelBytes = 128
    public static let maximumTitleBytes = 256

    private static let fields = ["Version: ", "Size: ", "Recommended: ", "Action: "]

    public static func parse(_ data: Data) -> [SoftwareUpdateItem] {
        let text = String(decoding: data.prefix(maximumBytes), as: UTF8.self)
        var items: [SoftwareUpdateItem] = []
        var current: SoftwareUpdateItem?
        var hasTitle = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.drop { $0 == " " || $0 == "\t" }
            if line.hasPrefix("* Label: ") || line.hasPrefix("- Label: ") {
                if let current { items.append(current) }
                current = nil
                hasTitle = false
                guard items.count < maximumItems else { break }
                let label = String(line.dropFirst("* Label: ".count)).trimmingTrailingSpace
                guard isLabel(label) else { continue }
                current = SoftwareUpdateItem(
                    label: label, title: label, isRecommended: line.hasPrefix("*"), restarts: false)
            } else if line.hasPrefix("Title: "), !hasTitle, var item = current {
                hasTitle = true
                read(String(line.dropFirst("Title: ".count)), into: &item)
                current = item
            }
        }
        if let current, items.count < maximumItems { items.append(current) }
        return items
    }

    // Printable UTF-8 within its bound, never one softwareupdate would read as an option.
    public static func isLabel(_ label: String) -> Bool {
        !label.isEmpty && label.utf8.count <= maximumLabelBytes && !label.hasPrefix("-")
            && !label.unicodeScalars.contains { $0 == "\u{FFFD}" || GuestText.isControl($0) || GuestText.isHidden($0) }
    }

    // "macOS 27.2, Version: 27.2, Size: 6067473KiB, Recommended: YES, Action: restart, ": a title may hold commas, so
    // a field starts only at a name softwareupdate prints.
    private static func read(_ fieldsText: String, into item: inout SoftwareUpdateItem) {
        var title: [Substring] = []
        var values: [String: String] = [:]
        var field: String?
        for part in fieldsText.components(separatedBy: ", ").map({ Substring($0) }) where !part.isEmpty {
            if let name = fields.first(where: { part.hasPrefix($0) }) {
                field = name
                values[name] = String(part.dropFirst(name.count))
            } else if let field {
                values[field, default: ""] += ", " + part
            } else {
                title.append(part)
            }
        }
        values = values.mapValues(\.trimmingTrailingComma)
        let shown = GuestText.printable(title.joined(separator: ", ").trimmingTrailingComma)
        item.title = shown.isEmpty ? item.label : GuestText.cut(shown, maximumBytes: maximumTitleBytes).text
        item.version = values["Version: "].flatMap { MacOSVersion($0) }
        item.size = values["Size: "].flatMap(kibibytes)
        if let recommended = values["Recommended: "] {
            item.isRecommended = recommended == "YES"
        }
        item.restarts = ["restart", "shut down"].contains(values["Action: "]?.lowercased() ?? "")
    }

    private static func kibibytes(_ text: String) -> UInt64? {
        guard text.hasSuffix("KiB") else { return nil }
        let digits = text.dropLast(3)
        guard (1...12).contains(digits.count), digits.allSatisfy({ ("0"..."9").contains($0) }),
            let value = UInt64(digits)
        else {
            return nil
        }
        return value * 1024
    }
}

extension String {
    fileprivate var trimmingTrailingSpace: String {
        String(Substring(self).reversed().drop { $0 == " " || $0 == "\t" || $0 == "\r" }.reversed())
    }

    // A field's value as softwareupdate ends it, ", ".
    fileprivate var trimmingTrailingComma: String {
        String(Substring(self).reversed().drop { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "," }.reversed())
    }
}

// What Software Update offers a machine: the update of its own major that OSMates installs, or an item that restarts
// without a version; and a higher major, an upgrade, which only System Settings in the guest installs (ADR-0133).
public struct MacOSUpdateChoice: Hashable, Sendable {
    public var update: SoftwareUpdateItem?
    public var upgrade: SoftwareUpdateItem?

    public init(update: SoftwareUpdateItem? = nil, upgrade: SoftwareUpdateItem? = nil) {
        self.update = update
        self.upgrade = upgrade
    }

    // Among the items that restart: the highest version above `current` with its major, else the first without a
    // version; and the highest of a higher major.
    public init(_ items: [SoftwareUpdateItem], current: MacOSVersion) {
        let restarting = items.filter(\.restarts)
        let sameMajor = restarting.filter { item in
            item.version.map { $0.major == current.major && $0 > current } ?? false
        }
        update =
            sameMajor.max { ($0.version ?? current) < ($1.version ?? current) }
            ?? restarting.first { $0.version == nil }
        upgrade =
            restarting.filter { ($0.version?.major ?? 0) > current.major }
            .max { ($0.version ?? current) < ($1.version ?? current) }
    }

    public var offersSomething: Bool {
        update != nil || upgrade != nil
    }

    public func offer(since: Date) -> MacOSOffer? {
        guard offersSomething else { return nil }
        return MacOSOffer(update: update?.version, upgrade: upgrade?.version, since: since)
    }
}

// An offer the watch saves for, and when it first saw it: its first day saves every 6 hours (ADR-0133).
public struct MacOSOffer: Codable, Hashable, Sendable {
    // Nil for an update that restarts without a version, as a security improvement.
    public var update: MacOSVersion?
    public var upgrade: MacOSVersion?
    public var since: Date

    public init(update: MacOSVersion?, upgrade: MacOSVersion?, since: Date) {
        self.update = update
        self.upgrade = upgrade
        self.since = Date(timeIntervalSince1970: since.timeIntervalSince1970.rounded(.down))
    }

    // The same versions offered again keep their first day.
    public func continued(by later: MacOSOffer) -> MacOSOffer {
        later.update == update && later.upgrade == upgrade ? self : later
    }
}

// A library macOS machine's system as its guest agent last reported it, and what Software Update last offered it,
// which `config.json` keeps across osmatesd's restarts; a revert forgets it (ADR-0133).
public struct MacOSRecord: Codable, Hashable, Sendable {
    public var version: MacOSVersion
    public var reportedAt: Date
    public var offer: MacOSOffer?
    public var listedAt: Date?
    // The newest save from the version before the last change, which retention spares until the next change: the
    // new version's own saves would push it out within days.
    public var wayBack: SnapshotReference?

    public init(
        version: MacOSVersion, reportedAt: Date, offer: MacOSOffer? = nil, listedAt: Date? = nil,
        wayBack: SnapshotReference? = nil
    ) {
        self.version = version
        self.reportedAt = Date(timeIntervalSince1970: reportedAt.timeIntervalSince1970.rounded(.down))
        self.offer = offer
        self.listedAt = listedAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
        self.wayBack = wayBack
    }

    // A version the agent reports anew: another one drops what was offered to the old one and keeps the way back to
    // it, or the one before when nothing was saved from it.
    public func reported(_ version: MacOSVersion, at date: Date, wayBack: SnapshotReference? = nil) -> MacOSRecord {
        guard version == self.version else {
            return MacOSRecord(version: version, reportedAt: date, wayBack: wayBack ?? self.wayBack)
        }
        var record = self
        record.reportedAt = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        return record
    }

    public func listed(_ choice: MacOSUpdateChoice, at date: Date) -> MacOSRecord {
        var record = self
        let offer = choice.offer(since: date)
        record.offer = offer.map { offer in record.offer?.continued(by: offer) ?? offer }
        record.listedAt = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        return record
    }
}

// Why a snapshot was saved before a macOS update: the guest's version, the update or upgrade it saves for, and whether
// Update macOS… took it before installing (ADR-0133).
public struct MacOSUpdateMark: Codable, Hashable, Sendable {
    public var from: MacOSVersion
    public var to: MacOSVersion?
    public var upgrade: MacOSVersion?
    public var requested: Bool

    public init(from: MacOSVersion, to: MacOSVersion?, upgrade: MacOSVersion? = nil, requested: Bool) {
        self.from = from
        self.to = to
        self.upgrade = upgrade
        self.requested = requested
    }

    // Before macOS 27.2
    public var snapshotName: String {
        if let to { return "Before macOS \(to)" }
        if let upgrade { return "Before macOS \(upgrade)" }
        return "Before a macOS update"
    }

    // A revert to it leaves the offer standing in the guest.
    public var afterRevert: String? {
        guard let offered = to ?? upgrade else { return nil }
        return "Software Update may install macOS \(offered) again. To stay on \(from), turn off automatic updates in "
            + "the machine's System Settings."
    }

    // While Software Update offered macOS 27.2 to 27.0.1; before OSMates installed macOS 27.2 over 27.0.1.
    public var reason: String {
        let offered = (to ?? upgrade).map { "macOS \($0)" } ?? "a macOS update"
        return requested
            ? "before OSMates installed \(offered) over \(from)" : "while Software Update offered \(offered) to \(from)"
    }
}

// When the watch lists and saves a running machine (ADR-0133).
public enum MacOSUpdateSchedule {
    // After the agent connects, so a start's own work goes first.
    public static let firstListing: TimeInterval = 2 * 60
    // A start soon after a listing does not list again.
    public static let listingFloor: TimeInterval = 30 * 60
    public static let listEvery: TimeInterval = 6 * 60 * 60
    public static let saveEvery: TimeInterval = 6 * 60 * 60
    public static let saveEveryLater: TimeInterval = 24 * 60 * 60
    public static let firstDay: TimeInterval = 24 * 60 * 60
    // A listing or a save that failed waits this long before the next try.
    public static let retryAfter: TimeInterval = 30 * 60
    // A listing scans Apple's catalog: 14 seconds on this Mac.
    public static let listingBound = Duration.seconds(180)
    // Through the restart that installs it; the guest writes to its disks meanwhile.
    public static let installWait = GuestWait(stall: .seconds(90 * 60), cap: .seconds(90 * 60), kind: .following)
    // An install that ends without restarting the machine.
    public static let restartWait = Duration.seconds(10 * 60)

    public static func listingDue(connectedAt: Date, listedAt: Date?, failedAt: Date?, now: Date) -> Bool {
        guard now.timeIntervalSince(connectedAt) >= firstListing else { return false }
        if let failedAt, now.timeIntervalSince(failedAt) < retryAfter { return false }
        guard let listedAt else { return true }
        let since = now.timeIntervalSince(listedAt)
        return since >= listEvery || (listedAt < connectedAt && since >= listingFloor)
    }

    // Every 6 hours in the offer's first day, then every day; counted from the newest save from the running version.
    public static func savingDue(offer: MacOSOffer?, lastSaved: Date?, failedAt: Date?, now: Date) -> Bool {
        guard let offer else { return false }
        if let failedAt, now.timeIntervalSince(failedAt) < retryAfter { return false }
        guard let lastSaved else { return true }
        let every = now.timeIntervalSince(offer.since) < firstDay ? saveEvery : saveEveryLater
        return now.timeIntervalSince(lastSaved) >= every
    }
}

// softwareupdate's arguments, which the agent runs as given, never through a shell (softwareupdate(8)).
public enum SoftwareUpdateCommand {
    public static let program = "/usr/sbin/softwareupdate"

    public static var list: GuestCommand {
        GuestCommand(
            [program, "--list"], timeout: MacOSUpdateSchedule.listingBound,
            outputLimit: SoftwareUpdateListing.maximumBytes)
    }

    // As the account that owns the guest's volume, whose password comes on standard input; macOS asks open apps to
    // quit when the account is signed in. No timeout: a download of several GB can take past the hour a timeout
    // allows, and the follow rule and the person's Cancel bound the wait.
    public static func install(_ label: String, account: String) -> GuestProcessRequest {
        GuestProcessRequest(
            [program, "--install", label, "--restart", "--user", account, "--stdinpass"], user: account,
            takesInput: true)
    }
}

// What Update macOS… did (ADR-0133).
public struct MacOSUpdateResult: Codable, Hashable, Sendable {
    public var machine: String
    public var version: MacOSVersion
    public var items: [SoftwareUpdateItem]
    public var update: SoftwareUpdateItem?
    public var upgrade: SoftwareUpdateItem?
    // Taken before the install; nil when nothing was installed.
    public var snapshot: SnapshotRecord?
    public var account: String?
    public var outcome: MacOSUpdateOutcome?

    public init(
        machine: String, version: MacOSVersion, items: [SoftwareUpdateItem], update: SoftwareUpdateItem? = nil,
        upgrade: SoftwareUpdateItem? = nil, snapshot: SnapshotRecord? = nil, account: String? = nil,
        outcome: MacOSUpdateOutcome? = nil
    ) {
        self.machine = machine
        self.version = version
        self.items = items
        self.update = update
        self.upgrade = upgrade
        self.snapshot = snapshot
        self.account = account
        self.outcome = outcome
    }

    // The update's title is guest text; versions are checked numbers.
    public var text: HostText {
        var upgradeNote: HostText = ""
        if let version = upgrade?.version {
            upgradeNote =
                " macOS \(host: version.description) is offered as an upgrade; install it from System Settings "
            upgradeNote += "in the machine."
        }
        guard let update else {
            return "macOS \(host: version.description) in \(host: machine) is up to date." + upgradeNote
        }
        let target = update.version.map { "macOS \($0)" } ?? "the update"
        let back: HostText? = snapshot.map { "revert to \"\(host: $0.name)\" (\(host: $0.id.uuidString))" }
        switch outcome {
        case nil:
            return "\(guest: update.title) is available for \(host: machine)." + upgradeNote
        case .updated(let to)?:
            let went: HostText =
                "macOS in \(host: machine) went from \(host: version.description) to \(host: to.description)."
            return went + (back.map { " To go back, \($0)." } ?? "")
        case .unchanged?:
            let still: HostText = "macOS in \(host: machine) is still \(host: version.description) after the restart."
            return still + (back.map { " Its snapshot stays: \($0) to undo what the install changed." } ?? "")
        case .notRestarted?:
            let finished: HostText =
                "softwareupdate finished and macOS did not restart, so \(host: target) is not installed yet."
            return finished + (back.map { " Once it restarts, \($0) to go back." } ?? "")
        case .shutDown?:
            let stopped: HostText =
                "\(host: machine) shut down while macOS installed \(host: target). Start it to finish."
            return stopped + (back.map { " If it shows a black screen, \($0)." } ?? "")
        case .notBack?:
            var text: HostText = "macOS has not come back within 90 minutes of restarting to install \(host: target). "
            text += "It may still be installing or waiting at its login screen: look at the machine's window."
            return text + (back.map { " If it shows a black screen, \($0)." } ?? "")
        }
    }
}

public enum MacOSUpdateOutcome: Codable, Hashable, Sendable {
    case updated(to: MacOSVersion)
    case unchanged
    case notRestarted
    case notBack
    // The install shut the machine down rather than restarting it.
    case shutDown
}

extension MacOSUpdateOutcome: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case updated, unchanged, notRestarted, notBack, shutDown
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .updated: .updated
        case .unchanged: .unchanged
        case .notRestarted: .notRestarted
        case .notBack: .notBack
        case .shutDown: .shutDown
        }
    }
}

extension MacOSUpdateOutcome {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .updated: self = .updated(to: try coded.value("to"))
        case .unchanged: self = .unchanged
        case .notRestarted: self = .notRestarted
        case .notBack: self = .notBack
        case .shutDown: self = .shutDown
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .unchanged, .notRestarted, .notBack, .shutDown: try CaseEncoder.name(encodedCase, to: encoder)
        case .updated(let to):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(to, "to")
        }
    }
}

// Why Update macOS… did not install, before anything changed or once softwareupdate failed (ADR-0133).
public enum MacOSUpdateProblem: Codable, Hashable, Sendable {
    case notMacOS
    case temporary
    case noAgent
    case versionUnknown
    case listingFailed(String)
    case noSuchUpdate(label: String)
    case upgrade(title: String, major: Int)
    // An item that does not restart the machine, as developer tools.
    case notASystemUpdate(String)
    case updating
    // An imported machine whose account OSMates does not know yet.
    case noAccount
    // The snapshot before the install could not be taken, so nothing was installed.
    case notSaved(String)
    case installFailed(exitCode: Int32?, lines: [String], account: String, snapshot: String, snapshotID: UUID)

    // The guest's words stay guest pieces (ADR-0102).
    public func text(machine: String) -> HostText {
        switch self {
        case .notMacOS: "\(host: machine) is not a macOS machine."
        case .temporary: "\(host: machine) is temporary: it is deleted when it stops, so it is not updated."
        case .noAgent: "The guest agent of \(host: machine) does not answer, which lists and installs the update."
        case .versionUnknown: "The guest agent of \(host: machine) did not say which macOS it runs."
        case .listingFailed(let reason): "Software Update in \(host: machine) could not list updates: \(guest: reason)"
        case .noSuchUpdate(let label): "Software Update does not offer \(guest: label) to \(host: machine)."
        case .upgrade(let title, let major):
            "\(guest: title) is an upgrade to macOS \(major). Install it from System Settings in \(host: machine); "
                + "OSMates saves the machine while it is offered."
        case .notASystemUpdate(let title):
            "\(guest: title) does not restart \(host: machine), so it is no macOS update. Install it from Software "
                + "Update in the machine."
        case .updating: "OSMates is updating the macOS of \(host: machine) already."
        case .noAccount: "OSMates does not know the account of \(host: machine), whose password installs the update."
        case .notSaved(let reason):
            "OSMates could not save \(host: machine) first, so it installed nothing: \(host: reason)"
        case .installFailed(let exitCode, let lines, let account, let snapshot, let snapshotID):
            Self.failed(exitCode, lines: lines, account: account, snapshot: snapshot, id: snapshotID)
        }
    }

    private static func failed(_ exitCode: Int32?, lines: [String], account: String, snapshot: String, id: UUID)
        -> HostText
    {
        var text: HostText = "softwareupdate ran as \(host: account) and "
        text += exitCode.map { "exited with \($0)." } ?? "ended without an exit code."
        text += " Snapshot \"\(host: snapshot)\" (\(host: id.uuidString)) stays."
        if !lines.isEmpty {
            text += " Its last lines:\n\(guest: lines.joined(separator: "\n"))"
        }
        return text
    }
}

extension MacOSUpdateProblem: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case notMacOS, temporary, noAgent, versionUnknown, listingFailed, noSuchUpdate, upgrade, notASystemUpdate
        case updating, noAccount, notSaved, installFailed
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .notMacOS: .notMacOS
        case .temporary: .temporary
        case .noAgent: .noAgent
        case .versionUnknown: .versionUnknown
        case .listingFailed: .listingFailed
        case .noSuchUpdate: .noSuchUpdate
        case .upgrade: .upgrade
        case .notASystemUpdate: .notASystemUpdate
        case .updating: .updating
        case .noAccount: .noAccount
        case .notSaved: .notSaved
        case .installFailed: .installFailed
        }
    }
}
