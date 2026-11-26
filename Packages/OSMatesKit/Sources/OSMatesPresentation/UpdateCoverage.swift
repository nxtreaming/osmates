import Foundation
import OSMatesDomain

// Which releases Sparkle offers this Mac: Pro stays on every release dated within its year of updates, and one past it
// comes only when the person asks for it, as it runs Free (ADR-0164 point 19).
public enum UpdateCoverage: Equatable, Sendable {
    // osmatesd has not said yet, or could not say since the app started.
    case unread
    // A build without the private package, Team, Free, or a release past the year already, which has nothing left to
    // lose.
    case every
    case through(Date)

    // Nil when the account's word lapsed, can't be read, or gives this Mac no plan.
    public init?(_ entitlement: Entitlement) {
        switch entitlement.lapse {
        case .unconfirmed?, .unreadable?, .macLimit?, .removedFromAccount?, .accountLocked?: return nil
        case .ended?, .releaseAfterUpdates?, nil: break
        }
        self = entitlement.updatesThrough.map(Self.through) ?? .every
    }

    public enum Offer<Item> {
        // Sparkle picks, as without a year of updates.
        case sparklesPick
        case item(Item)
        case nothing
    }

    // `newer` holds Sparkle's candidates newer than the running build; `isNewer(a, b)` is Sparkle's comparison. An item
    // without a date is not covered: every release's item carries its commit's date.
    public func offer<Item>(
        _ newer: [Item], released: (Item) -> Date?, isNewer: (Item, Item) -> Bool, anyway: Bool
    ) -> (offer: Offer<Item>, uncovered: Item?) {
        guard case .through(let end) = self else { return (.sparklesPick, nil) }
        let covered = newer.filter { released($0).map { $0 <= end } ?? false }
        let uncovered = newer.filter { released($0).map { $0 > end } ?? true }.max { isNewer($1, $0) }
        guard !anyway else { return (.sparklesPick, uncovered) }
        return (covered.max { isNewer($1, $0) }.map(Offer.item) ?? .nothing, uncovered)
    }
}

// A release this Mac's year of updates leaves out, which Settings > Updates explains.
public struct UncoveredRelease: Equatable, Sendable {
    public var version: String
    public var released: Date?

    public init(version: String, released: Date?) {
        self.version = version
        self.released = released
    }
}
