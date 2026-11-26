import Foundation

// What a Mac runs, as words name it; a gate reads `Entitlement.features`, never this (ADR-0164 point 1).
public enum Edition: String, Codable, Hashable, Sendable, CaseIterable {
    case free, pro, team

    public var title: String {
        switch self {
        case .free: "Free"
        case .pro: "Pro"
        case .team: "Team"
        }
    }
}

// What Pro adds to Free, which Team includes; everything else, safety and the egress allowlist included, is in every
// edition (ADR-0164 point 2).
public enum EditionFeature: String, Codable, Hashable, Sendable, CaseIterable, Comparable {
    // More than Free's two machines at once.
    case moreMachines
    // Start at Login, which also starts machines again after a power failure.
    case startAtLogin
    case keepMacAwake
    // `OSMates --finish-update`, an update finished with nobody at the Mac.
    case unattendedUpdate
    // A machine's watchdog, which restarts it when its guest agent stops answering.
    case watchdog
    case recordingExport
    case proxyCredentials
    case agentSandbox
    // `template make` and the template for Xcode work; machines from a template are in every edition (ADR-0179).
    case templates
    // `template push`, a template to an OCI registry; pulling one is in every edition (ADR-0186).
    case templatePush
    // `osmates matrix`, one program in clones of several machines with a JUnit report (ADR-0185).
    case testMatrix
    // `osmates runner`, GitHub Actions and GitLab jobs each in a throwaway clone (ADR-0184).
    case ciRunners
    // `osmates trajectory`, an agent's task in throwaway clones as trajectories, and their export (ADR-0203).
    case trajectories
    // An organization's policy through its MDM, a Team feature; its keys apply in every edition (ADR-0195).
    case managedPolicy
    // `audit export` and the daily export to a folder, a Team feature (ADR-0196).
    case auditExport
    // The organization's images listed for new machines, a Team feature; their keys and signatures apply in every
    // edition (ADR-0197).
    case sharedImages

    // A protection keeps working once set, whatever the Mac runs later; turning it off never needs an edition
    // (ADR-0164 point 9).
    public var keepsWhatIsSet: Bool {
        switch self {
        case .proxyCredentials, .managedPolicy: true
        case .moreMachines, .startAtLogin, .keepMacAwake, .unattendedUpdate, .watchdog, .recordingExport,
            .agentSandbox, .templates, .templatePush, .testMatrix, .ciRunners, .trajectories, .auditExport,
            .sharedImages:
            false
        }
    }

    // As `osmates account` lists it.
    public var title: String {
        switch self {
        case .moreMachines: "More than \(StartWait.count(Entitlement.freeMachineLimit)) at once"
        case .startAtLogin: "Start at Login"
        case .keepMacAwake: "Keep the Mac awake"
        case .unattendedUpdate: "Updates finished without the app"
        case .watchdog: "Watchdog restarts"
        case .recordingExport: "Recording export"
        case .proxyCredentials: "Credentials"
        case .agentSandbox: "Agent sandboxes"
        case .templates: "Making templates"
        case .templatePush: "Pushing templates"
        case .testMatrix: "Test matrix"
        case .ciRunners: "CI runners"
        case .trajectories: "Trajectories"
        case .managedPolicy: "Organization policy"
        case .auditExport: "Audit export"
        case .sharedImages: "Organization images"
        }
    }

    // What a refusal says needs Pro: "Keeping the Mac awake while a machine runs needs OSMates Pro."
    public var activity: String {
        switch self {
        case .moreMachines: "Running more than \(StartWait.count(Entitlement.freeMachineLimit)) at once"
        case .startAtLogin: "Starting machines at login"
        case .keepMacAwake: "Keeping the Mac awake while a machine runs"
        case .unattendedUpdate: "Finishing an update without the app"
        case .watchdog: "Restarting a machine whose guest agent stopped answering"
        case .recordingExport: "Exporting a recording"
        case .proxyCredentials: "Giving a machine a credential"
        case .agentSandbox: "Making an agent sandbox"
        case .templates: "Making a template"
        case .templatePush: "Pushing a template to a registry"
        case .testMatrix: "Running a test matrix"
        case .ciRunners: "Running CI jobs in throwaway clones"
        case .trajectories: "Collecting and exporting agent trajectories"
        case .managedPolicy: "Applying an organization's policy"
        case .auditExport: "Exporting the audit trail"
        case .sharedImages: "Listing your organization's images"
        }
    }

    // The edition that adds it: Team's own, or Pro's, which Team includes.
    public var edition: Edition {
        switch self {
        case .managedPolicy, .auditExport, .sharedImages: .team
        case .moreMachines, .startAtLogin, .keepMacAwake, .unattendedUpdate, .watchdog, .recordingExport,
            .proxyCredentials, .agentSandbox, .templates, .templatePush, .testMatrix, .ciRunners, .trajectories:
            .pro
        }
    }

    // The account service's name for it, in its products and entitlements; spelled out so renaming a case keeps it.
    public var code: String {
        switch self {
        case .moreMachines: "more_machines"
        case .startAtLogin: "start_at_login"
        case .keepMacAwake: "keep_mac_awake"
        case .unattendedUpdate: "unattended_update"
        case .watchdog: "watchdog"
        case .recordingExport: "recording_export"
        case .proxyCredentials: "proxy_credentials"
        case .agentSandbox: "agent_sandbox"
        case .templates: "templates"
        case .templatePush: "template_push"
        case .testMatrix: "test_matrix"
        case .ciRunners: "ci_runners"
        case .trajectories: "trajectories"
        case .managedPolicy: "managed_policy"
        case .auditExport: "audit_export"
        case .sharedImages: "shared_images"
        }
    }

    // Nil for a code this build doesn't know, such as one a later release gates on.
    public init?(code: String) {
        guard let feature = Self.allCases.first(where: { $0.code == code }) else { return nil }
        self = feature
    }

    public static func < (lhs: EditionFeature, rhs: EditionFeature) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

extension MachineSettingChange {
    // The Pro feature a change turns on or takes away; a grant renewed is a change of what is set (ADR-0164 point 9).
    public var editionUse: (feature: EditionFeature, use: FeatureUse)? {
        switch self {
        case .keepsMacAwake(let on): (.keepMacAwake, on ? .add : .remove)
        case .startsAtLogin(let on): (.startAtLogin, on ? .add : .remove)
        case .watchdog(let on): (.watchdog, on ? .add : .remove)
        case .grantCredential: (.proxyCredentials, .add)
        case .revokeCredential, .endCredential: (.proxyCredentials, .remove)
        default: nil
        }
    }
}

// What a gate asks of a feature.
public enum FeatureUse: Sendable, Hashable, CaseIterable {
    // Turning it on, or a new use: a setting switched on, an export, a new grant, a new sandbox.
    case add
    // What is set already, applied again: a start, a login, a restart with the setting on.
    case keep
    // Turning it off or taking it away.
    case remove
}

// Where a Mac's entitlement comes from.
public enum EditionBasis: String, Codable, Hashable, Sendable, CaseIterable {
    // A build without the official app's private package, from 1.0.0, which never has an account.
    case builtFromSource
    // A build without the private package, before 1.0.0, which runs everything without an account (ADR-0164 point 5).
    case beta
    // The official app's account, on any version and channel: signed in or not, Free needs none.
    case account
}

// Why a Mac that had Pro or Team runs Free now. Nothing running stops, and its settings stay for a renewal
// (ADR-0164 point 9).
public enum EditionLapse: Codable, Hashable, Sendable, CustomStringConvertible {
    // The license ended then: a refund, a subscription or a seat that ended.
    case ended(on: Date)
    // The account's last word ran out then, with the Mac offline since.
    case unconfirmed(since: Date)
    // This release came out after the license's year of updates.
    case releaseAfterUpdates(updatesThrough: Date)
    // The account's word on this Mac could not be read.
    case unreadable
    // The account's Macs, by name, hold all its places, so this one holds none.
    case macLimit(holders: [String])
    // The account ended this Mac's sign-in then: the Mac was removed, or the sign-in was used twice.
    case removedFromAccount(on: Date)
    case accountLocked

    public var description: String {
        switch self {
        case .ended(let date): "the license ended on \(date.formatted(.iso8601))"
        case .unconfirmed(let date): "the account's word ran out on \(date.formatted(.iso8601))"
        case .releaseAfterUpdates(let date):
            "this release came out after the updates through \(date.formatted(.iso8601))"
        case .unreadable: "the account's word on this Mac could not be read"
        case .macLimit(let holders): "the account's Macs are all in use (\(holders.count))"
        case .removedFromAccount(let date): "the account signed this Mac out on \(date.formatted(.iso8601))"
        case .accountLocked: "the account is locked"
        }
    }
}

// What renewing Pro's year of updates costs, as the account says; no price is in this repository (ADR-0164 point 19).
public struct RenewalPrice: Codable, Hashable, Sendable {
    public var amount: Decimal
    // ISO 4217, such as USD.
    public var currency: String

    public init(amount: Decimal, currency: String) {
        self.amount = amount
        self.currency = currency
    }
}

// What this Mac may run, which osmatesd decides at each check and its clients read (ADR-0164 point 3).
public struct Entitlement: Codable, Hashable, Sendable, CustomStringConvertible {
    // Machines at once without `moreMachines`.
    public static let freeMachineLimit = 2

    public var edition: Edition
    public var basis: EditionBasis
    // Sorted, each once; the only thing a gate reads.
    public var features: [EditionFeature]
    // Pro's year of updates: Pro stays, for good, on every release dated on or before it (ADR-0164 point 10).
    public var updatesThrough: Date?
    // The account's word holds until then; past it the Mac runs Free until it hears again.
    public var validThrough: Date?
    public var lapse: EditionLapse?
    // Set by the official app's account client along with `updatesThrough`.
    public var renewalPrice: RenewalPrice?

    public init(
        edition: Edition, basis: EditionBasis, features: Set<EditionFeature>, updatesThrough: Date? = nil,
        validThrough: Date? = nil, lapse: EditionLapse? = nil, renewalPrice: RenewalPrice? = nil
    ) {
        self.edition = edition
        self.basis = basis
        self.features = features.sorted()
        self.updatesThrough = updatesThrough
        self.validThrough = validThrough
        self.lapse = lapse
        self.renewalPrice = renewalPrice
    }

    public static func free(_ basis: EditionBasis, lapse: EditionLapse? = nil) -> Entitlement {
        Entitlement(edition: .free, basis: basis, features: [], lapse: lapse)
    }

    // Everything, with no account and no end, in a build without the private package before 1.0.0.
    public static let beta = Entitlement(edition: .pro, basis: .beta, features: Set(EditionFeature.allCases))

    // Nil: any number.
    public var machineLimit: Int? {
        features.contains(.moreMachines) ? nil : Self.freeMachineLimit
    }

    // A new start, while `holding` machines hold a place; the machines that run never lose theirs.
    public func admitsStart(whileHolding holding: Int) -> Bool {
        machineLimit.map { holding < $0 } ?? true
    }

    public func allows(_ feature: EditionFeature, _ use: FeatureUse) -> Bool {
        switch use {
        case .remove: true
        case .add: features.contains(feature)
        case .keep: features.contains(feature) || feature.keepsWhatIsSet
        }
    }

    // A build without a release date, a Debug build or one from source, is covered.
    public func covers(released: Date?) -> Bool {
        guard let updatesThrough, let released else { return true }
        return released <= updatesThrough
    }

    // What holds now for a build released then: Free with its lapse once the account's word ran out or the release
    // is past the year of updates; a lapsed value stays as it is.
    public func inForce(at now: Date, released: Date?) -> Entitlement {
        if let validThrough, now > validThrough {
            return .free(basis, lapse: .unconfirmed(since: validThrough))
        }
        if let updatesThrough, !covers(released: released) {
            return .free(basis, lapse: .releaseAfterUpdates(updatesThrough: updatesThrough))
        }
        return self
    }

    public var description: String {
        let named = "\(edition.rawValue) (\(basis.rawValue))"
        return lapse.map { "\(named): \($0)" } ?? named
    }

    // "This Mac runs OSMates Free: its license ended on 2026-12-01.", as refusals and `osmates account` say it.
    public var standing: String {
        let runs = "This Mac runs OSMates \(edition.title)"
        let day = { (date: Date) in date.formatted(.iso8601.year().month().day()) }
        switch (lapse, basis) {
        case (.ended(let date)?, _): return "\(runs): its license ended on \(day(date))."
        case (.unconfirmed(let since)?, _): return "\(runs): its account couldn't be confirmed since \(day(since))."
        case (.releaseAfterUpdates(let date)?, _):
            return "\(runs): this release came out after its Pro updates ended on \(day(date))."
        case (.unreadable?, _): return "\(runs): its account couldn't be read."
        case (.macLimit(let holders)?, _): return "\(runs): \(Self.inUse(holders.count))."
        case (.removedFromAccount(let date)?, _): return "\(runs): it was signed out by its account on \(day(date))."
        case (.accountLocked?, _): return "\(runs): its account is locked."
        case (nil, .builtFromSource): return "\(runs): this copy is built from source."
        case (nil, .beta): return "\(runs): before 1.0, a copy without account sign-in runs everything."
        case (nil, .account): return "\(runs)."
        }
    }

    private static func inUse(_ macs: Int) -> String {
        switch macs {
        case 0: "the account's Macs are all in use"
        case 1: "the account's Mac is in use"
        default: "the account's \(macs) Macs are in use"
        }
    }
}

// What the running build says of itself for its edition: without the private package, a version before 1.0.0 runs
// everything on either channel (ADR-0164 point 5), and its release date is what Pro's year of updates covers.
public struct EditionBuild: Codable, Hashable, Sendable {
    public var version: String
    public var channel: String?
    public var released: Date?

    public init(version: String, channel: String?, released: Date?) {
        self.version = version
        self.channel = channel
        self.released = released
    }

    // `OSMatesReleaseDate` as `make release` writes it, such as 2026-11-10T08:30:00Z; empty or unreadable is none.
    public init(version: String, channel: String?, releaseDate: String?) {
        self.init(
            version: version, channel: channel, released: releaseDate.flatMap { try? Date($0, strategy: .iso8601) })
    }

    // The version alone: a beta of Sparkle's channel from 1.0.0 on is not before it.
    public var isBeforeOnePointZero: Bool {
        ReleaseStage.isBeforeOnePointZero(version)
    }
}
