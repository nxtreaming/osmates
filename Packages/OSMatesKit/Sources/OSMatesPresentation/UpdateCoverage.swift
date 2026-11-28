import Foundation
import OSMatesDomain

// Sparkle offers on its own only a release dated within one of Pro's years, as any other runs Free (ADR-0164 point 19).
public enum UpdateCoverage: Equatable, Sendable {
    // osmatesd has not said yet, or could not say since the app started.
    case unread
    // Nothing to keep: no private package, Team, Free, or a release outside the years already.
    case every
    // Oldest first and apart.
    case within([UpdateWindow])

    // Nil when the account's word lapsed, can't be read, or gives this Mac no plan.
    public init?(_ entitlement: Entitlement) {
        switch entitlement.lapse {
        case .unconfirmed?, .unreadable?, .macLimit?, .removedFromAccount?, .accountLocked?: return nil
        case .ended?, .releaseAfterUpdates?, .releaseBetweenUpdates?, .releaseBeforeListedUpdates?, nil: break
        }
        self = entitlement.updateWindows.map(Self.within) ?? .every
    }

    public enum Offer<Item> {
        // Sparkle picks, as without a year of updates.
        case sparklesPick
        case item(Item)
        case nothing
    }

    // Every release's item carries its commit's date, so one without a date is past the years.
    public func lapse(released: Date?) -> EditionLapse? {
        guard case .within(let windows) = self, let last = windows.last else { return nil }
        guard let released else { return .releaseAfterUpdates(updatesThrough: last.until) }
        return UpdateWindow.lapse(released: released, in: windows)
    }

    // `newer` holds Sparkle's candidates newer than the running build; `isNewer(a, b)` is Sparkle's comparison.
    public func offer<Item>(
        _ newer: [Item], released: (Item) -> Date?, isNewer: (Item, Item) -> Bool, anyway: Bool
    ) -> (offer: Offer<Item>, uncovered: Item?) {
        guard case .within = self else { return (.sparklesPick, nil) }
        func covers(_ item: Item) -> Bool { lapse(released: released(item)) == nil }
        let uncovered = newer.max { isNewer($1, $0) }.flatMap { covers($0) ? nil : $0 }
        guard !anyway else { return (.sparklesPick, uncovered) }
        return (newer.filter(covers).max { isNewer($1, $0) }.map(Offer.item) ?? .nothing, uncovered)
    }
}

// A release this Mac's years of updates leave out, which Settings > Updates explains.
public struct UncoveredRelease: Equatable, Sendable {
    public var version: String
    public var released: Date?

    public init(version: String, released: Date?) {
        self.version = version
        self.released = released
    }
}
