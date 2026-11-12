import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// This Mac's edition as osmatesd decides it, for Settings > Account and the controls a gate would refuse
// (ADR-0164 points 13 and 18). It reads at each refresh: a renewal or a lapse shows the next time a view asks.
@MainActor
@Observable
public final class AccountModel {
    public enum Reading: Equatable, Sendable {
        case reading
        case read(Entitlement)
        // The first read failed; a later failure keeps what was read.
        case failed(String)
    }

    public private(set) var reading = Reading.reading

    // What a refusal's Account Settings… opens from a machine's window: Settings > Account in the app. It shares the
    // app's scheme under a host of its own, as the update's link does (ADR-0164 point 18).
    public nonisolated static let settingsLink: URL = {
        var components = URLComponents()
        components.scheme = ApprovalID.scheme
        components.host = settingsLinkHost
        guard let url = components.url else { preconditionFailure("The account's link is made of known parts.") }
        return url
    }()
    nonisolated static let settingsLinkHost = "account"

    public nonisolated static func isSettingsLink(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return components.scheme?.lowercased() == ApprovalID.scheme && components.host == settingsLinkHost
            && components.path.isEmpty && components.query == nil && components.fragment == nil
            && components.user == nil && components.password == nil && components.port == nil
    }

    @ObservationIgnored private let source: any EditionSource
    @ObservationIgnored private let updater: SoftwareUpdater?

    // `updater` takes the year of updates Sparkle's offers follow, and reads through this model while it has none.
    public init(source: any EditionSource, updater: SoftwareUpdater? = nil) {
        self.source = source
        self.updater = updater
        updater?.readsEdition = { [weak self] in await self?.refresh() }
    }

    public var entitlement: Entitlement? {
        guard case .read(let entitlement) = reading else { return nil }
        return entitlement
    }

    public func refresh() async {
        do {
            let entitlement = try await source.entitlement()
            reading = .read(entitlement)
            updater?.cover(entitlement)
        } catch {
            if entitlement == nil {
                reading = .failed((error as? any LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }
    }

    // A control that turns `feature` on: disabled while the edition leaves it out. One already on stays enabled, so it
    // can always be turned off, and an edition not read yet disables nothing, as osmatesd's gate still decides.
    public func requirement(for feature: EditionFeature, isOn: Bool) -> EditionRequirement? {
        guard !isOn, let entitlement, !entitlement.allows(feature, .add) else { return nil }
        return EditionRequirement(feature: feature, entitlement: entitlement)
    }

    // The features no control may turn on now; none before the first read.
    public var leftOut: Set<EditionFeature> {
        Set(EditionFeature.allCases.filter { requirement(for: $0, isOn: false) != nil })
    }

    // What Pro adds, more machines first, each with whether this Mac has it.
    public var features: [(feature: EditionFeature, isIncluded: Bool)] {
        EditionFeature.allCases.map { (feature: $0, isIncluded: entitlement?.features.contains($0) ?? false) }
    }
}

// Why a control is off, with what a refusal of osmatesd offers: See Plans and Account Settings, the account first on a
// Mac whose Pro or Team lapsed (ADR-0164 point 13).
public struct EditionRequirement: Equatable, Sendable {
    public var feature: EditionFeature
    public var actions: [RecoveryAction]

    public init(feature: EditionFeature, entitlement: Entitlement) {
        self.feature = feature
        actions = ServiceError.editionActions(entitlement)
    }
}
