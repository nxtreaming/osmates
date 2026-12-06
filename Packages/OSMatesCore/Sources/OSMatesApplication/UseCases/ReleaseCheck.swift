import Foundation
import OSMatesDomain

// osmatesd's daily look at the appcast: each newer release is told once, and the app's Sparkle installs it (ADR-0240).
public actor ReleaseCheck {
    static let interval: TimeInterval = 24 * 60 * 60
    // After a check that failed, couldn't tell the year of updates, or found checks off.
    static let retry: TimeInterval = 60 * 60

    // The release an earlier osmatesd told, which the notices hold from their start.
    public nonisolated let told: ReleaseOffer?

    private let source: any ReleaseCheckSource
    private let editions: any EditionSource
    // osmatesd's version, which is also its CFBundleVersion (ADR-0083 point 1).
    private let running: String
    private let macOS: MacOSVersion
    private let log: @Sendable (String) -> Void
    private var record: ReleaseCheckRecord
    private var retryFrom: Date?

    public init(
        source: any ReleaseCheckSource, editions: any EditionSource, running: String, macOS: MacOSVersion,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        var record = source.load()
        // Installed since.
        if let offer = record.offer, !UpdateCoverage.isNewer(offer.build, than: running) {
            record.offer = nil
        }
        told = record.offer.flatMap { $0.build == record.told ? $0 : nil }
        self.record = record
        self.source = source
        self.editions = editions
        self.running = running
        self.macOS = macOS
        self.log = log
    }

    public func status() -> UpdateStatus {
        let preferences = source.preferences()
        return UpdateStatus(available: offer(preferences), checked: record.checked, checks: preferences.checks)
    }

    // The continuous clock counts sleep, so a Mac asleep past the day checks as it wakes.
    public func run(telling notices: Notices) async {
        await tell(notices)
        while !Task.isCancelled {
            // A check dated ahead of the clock, as after the clock was set back, counts from now.
            let next =
                retryFrom.map { $0 + Self.retry }
                ?? record.checked.map { min($0, .now) + Self.interval } ?? .distantPast
            let wait = next.timeIntervalSinceNow
            if wait > 0 {
                do {
                    try await Task.sleep(for: .seconds(wait))
                } catch {
                    return
                }
                continue
            }
            await check()
            await tell(notices)
        }
    }

    // Only while checks are on, and never the version the person skipped or one older, as Sparkle's own checks.
    private func offer(_ preferences: UpdatePreferences) -> ReleaseOffer? {
        guard preferences.checks == .on, let offer = record.offer else { return nil }
        if let skipped = preferences.skipped, !UpdateCoverage.isNewer(offer.build, than: skipped) { return nil }
        return offer
    }

    private func check() async {
        retryFrom = .now
        let preferences = source.preferences()
        guard preferences.checks == .on else {
            if record.offer != nil {
                record.offer = nil
                source.save(record)
            }
            return
        }
        guard let entitlement = try? await editions.entitlement(), let coverage = UpdateCoverage(entitlement) else {
            log("osmatesd checks for a newer OSMates once the edition tells its year of updates")
            return
        }
        let data: Data
        do {
            data = try await source.appcast()
        } catch {
            log("The appcast can't be read: \(error)")
            return
        }
        let channels = UpdateChannels.allowed(includesBetaVersions: preferences.includesBetaVersions)
        guard let releases = ReleaseOffer.appcast(data, channels: channels, macOS: macOS) else {
            log("The appcast isn't a feed osmatesd reads")
            return
        }
        retryFrom = nil
        record.offer = coverage.release(in: releases, running: running, build: \.build, released: \.released)
        record.checked = .now
        source.save(record)
        log("osmatesd read the appcast: \(record.offer.map { "OSMates \($0.shown) is available" } ?? "nothing newer")")
    }

    private func tell(_ notices: Notices) async {
        guard let offer = offer(source.preferences()) else {
            await notices.offerUpdate(nil, told: false)
            return
        }
        await notices.offerUpdate(offer, told: record.told == offer.build)
        if record.told != offer.build {
            record.told = offer.build
            source.save(record)
        }
    }
}
