import Foundation
import OSMatesDomain

// osmatesd's daily look at the appcast: each newer release is told once, and the app's Sparkle installs it (ADR-0240).
public actor ReleaseCheck {
    public struct Timing: Sendable {
        public var interval: Duration
        // After a check that failed, couldn't tell the year of updates, or found checks off.
        public var retry: Duration

        public init(interval: Duration = .seconds(24 * 60 * 60), retry: Duration = .seconds(60 * 60)) {
            self.interval = interval
            self.retry = retry
        }
    }

    // The release an earlier osmatesd told, which the notices hold from their start.
    public nonisolated let told: ReleaseOffer?

    private let source: any ReleaseCheckSource
    private let editions: any EditionSource
    // osmatesd's version, which is also its CFBundleVersion (ADR-0083 point 1).
    private let running: String
    private let macOS: MacOSVersion
    private let timing: Timing
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private var record: ReleaseCheckRecord
    private var retryFrom: Date?

    public init(
        source: any ReleaseCheckSource, editions: any EditionSource, running: String, macOS: MacOSVersion,
        timing: Timing = Timing(), clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> Date = { .now }, log: @escaping @Sendable (String) -> Void = { _ in }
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
        self.timing = timing
        self.clock = clock
        self.now = now
        self.log = log
    }

    public func status() -> UpdateStatus {
        let checks = source.preferences().checks
        return UpdateStatus(available: checks == .on ? record.offer : nil, checked: record.checked, checks: checks)
    }

    // The continuous clock counts sleep, so a Mac asleep past the day checks as it wakes.
    public func run(telling notices: Notices) async {
        await tell(notices)
        while !Task.isCancelled {
            let next =
                retryFrom.map { $0 + timing.retry.timeInterval }
                ?? record.checked.map { $0 + timing.interval.timeInterval } ?? .distantPast
            let wait = next.timeIntervalSince(now())
            if wait > 0 {
                do {
                    try await clock.sleep(for: .seconds(wait))
                } catch {
                    return
                }
                continue
            }
            await check()
            await tell(notices)
        }
    }

    private func check() async {
        retryFrom = now()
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
        record.checked = now()
        source.save(record)
        log("osmatesd read the appcast: \(record.offer.map { "OSMates \($0.shown) is available" } ?? "nothing newer")")
    }

    private func tell(_ notices: Notices) async {
        guard let offer = record.offer else {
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
