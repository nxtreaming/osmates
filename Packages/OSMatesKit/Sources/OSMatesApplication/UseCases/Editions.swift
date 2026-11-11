import Foundation
import OSMatesDomain

// A build from source: Free, with no account and nothing sent (ADR-0164 point 4).
public struct FreeEdition: EditionSource {
    public init() {}

    public func entitlement() -> Entitlement {
        .free(.builtFromSource)
    }
}

// The beta is free for everyone and nothing is sold during it: every build before 1.0.0, on either channel, gives
// everyone everything, without an account (ADR-0164 point 5).
public struct BetaEdition: EditionSource {
    public init() {}

    public func entitlement() -> Entitlement {
        .beta
    }
}

// What osmatesd decides with: the beta's rule first, then the official app's account, then Free.
public enum EditionSources {
    public static func choose(for build: EditionBuild, official: (any EditionSource)?) -> any EditionSource {
        if build.isBeforeOnePointZero {
            return BetaEdition()
        }
        return official ?? FreeEdition()
    }
}

extension EditionSource {
    // The refusal of what this Mac's edition leaves out, read now (ADR-0164 point 9).
    public func require(_ feature: EditionFeature, _ use: FeatureUse) async throws {
        let entitlement = try await entitlement()
        guard entitlement.allows(feature, use) else { throw ServiceError.editionRequired(feature, entitlement) }
    }
}

// osmatesd's decision at each check: the source's word, as it holds now for this build (ADR-0164 points 9 and 10).
public struct Editions: EditionSource {
    private let source: any EditionSource
    private let build: EditionBuild
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    // What a part made without one runs, as a build before 1.0.0 does: every feature, no limit.
    public static let everything = Editions(
        source: BetaEdition(), build: EditionBuild(version: "0.0.0", channel: nil, released: nil))

    public init(
        source: any EditionSource, build: EditionBuild, now: @escaping @Sendable () -> Date = { .now },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.source = source
        self.build = build
        self.now = now
        self.log = log
    }

    // A source that fails leaves the Mac Free until it answers again; nothing that runs stops.
    public func entitlement() async -> Entitlement {
        do {
            return try await source.entitlement().inForce(at: now(), released: build.released)
        } catch {
            log("The edition's source failed, so this Mac runs Free: \(error)")
            return .free(.account, lapse: .unreadable)
        }
    }
}
