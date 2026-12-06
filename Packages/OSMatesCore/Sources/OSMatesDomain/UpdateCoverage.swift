import Foundation

// Which release OSMates offers, for Sparkle's delegate and osmatesd's check alike (ADR-0164 point 19, ADR-0240).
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
        // Sparkle picks the newest, as without a year of updates.
        case sparklesPick
        case item(Item)
        case nothing
    }

    // Sparkle compares CFBundleVersion, which is the release's three integers (ADR-0083 point 1).
    public static func isNewer(_ build: String, than other: String) -> Bool {
        build.compare(other, options: .numeric) == .orderedDescending
    }

    // Every release's item carries its commit's date, so one without a date is past the years.
    public func lapse(released: Date?) -> EditionLapse? {
        guard case .within(let windows) = self, let last = windows.last else { return nil }
        guard let released else { return .releaseAfterUpdates(updatesThrough: last.until) }
        return UpdateWindow.lapse(released: released, in: windows)
    }

    // `items` holds the appcast's items on the allowed channels; only those past `running` count.
    public func offer<Item>(
        _ items: [Item], running: String, build: (Item) -> String, released: (Item) -> Date?, anyway: Bool
    ) -> (offer: Offer<Item>, uncovered: Item?) {
        let newer = items.filter { Self.isNewer(build($0), than: running) }
        guard case .within = self else { return (.sparklesPick, nil) }
        func covers(_ item: Item) -> Bool { lapse(released: released(item)) == nil }
        let uncovered = Self.newest(newer, build: build).flatMap { covers($0) ? nil : $0 }
        guard !anyway else { return (.sparklesPick, uncovered) }
        return (Self.newest(newer.filter(covers), build: build).map(Offer.item) ?? .nothing, uncovered)
    }

    // What osmatesd tells of: the release Sparkle would offer.
    public func release<Item>(in items: [Item], running: String, build: (Item) -> String, released: (Item) -> Date?)
        -> Item?
    {
        switch offer(items, running: running, build: build, released: released, anyway: false).offer {
        case .sparklesPick: Self.newest(items.filter { Self.isNewer(build($0), than: running) }, build: build)
        case .item(let item): item
        case .nothing: nil
        }
    }

    private static func newest<Item>(_ items: [Item], build: (Item) -> String) -> Item? {
        items.max { isNewer(build($1), than: build($0)) }
    }
}
