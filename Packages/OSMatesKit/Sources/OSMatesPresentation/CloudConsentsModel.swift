import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The cloud clients waiting for the person's approval on this Mac, one long read of osmatesd's at a time for the app's
// life (ADR-0194). A new one is announced; one answered or expired is withdrawn.
@MainActor
@Observable
public final class CloudConsentsModel {
    public struct Timing: Sendable {
        public var wait: Duration
        public var retry: Duration

        public init(wait: Duration = .seconds(25), retry: Duration = .seconds(5)) {
            self.wait = wait
            self.retry = retry
        }
    }

    public struct Alerts {
        public var announce: @MainActor (CloudConsent) -> Void
        public var withdraw: @MainActor (CloudConsentID) -> Void

        public init(
            announce: @escaping @MainActor (CloudConsent) -> Void = { _ in },
            withdraw: @escaping @MainActor (CloudConsentID) -> Void = { _ in }
        ) {
            self.announce = announce
            self.withdraw = withdraw
        }
    }

    public private(set) var pending: [CloudConsent] = []
    // The one a link asked for, else the oldest.
    public private(set) var chosen: CloudConsentID?
    // Why the last answer wasn't taken.
    public var failure: (any Error)?
    @ObservationIgnored private let service: any CloudClientService
    @ObservationIgnored private let alerts: Alerts
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private var following: Task<Void, Never>?

    public init(service: any CloudClientService, alerts: Alerts = Alerts(), timing: Timing = Timing()) {
        self.service = service
        self.alerts = alerts
        self.timing = timing
    }

    public var current: CloudConsent? {
        pending.first { $0.id == chosen } ?? pending.first
    }

    // True when the link names one that waits.
    @discardableResult
    public func open(_ url: URL) -> Bool {
        guard let id = CloudConsentID(url: url), pending.contains(where: { $0.id == id }) else { return false }
        chosen = id
        return true
    }

    @discardableResult
    public func follow() -> Task<Void, Never> {
        if let following { return following }
        let task = Task { [weak self] in
            var sequence: UInt64?
            while !Task.isCancelled, let self {
                do {
                    let read = try await service.cloudConsents(after: sequence, waiting: timing.wait)
                    show(read.pending)
                    sequence = read.sequence
                } catch is CancellationError {
                    return
                } catch {
                    show([])
                    sequence = nil
                    try? await Task.sleep(for: timing.retry)
                }
            }
        }
        following = task
        return task
    }

    func show(_ read: [CloudConsent]) {
        let known = Set(pending.map(\.id))
        let now = Set(read.map(\.id))
        for gone in pending where !now.contains(gone.id) {
            alerts.withdraw(gone.id)
        }
        pending = read
        for new in read where !known.contains(new.id) {
            alerts.announce(new)
        }
        if let chosen, !now.contains(chosen) {
            self.chosen = nil
        }
    }

    // Allow issues the client's code; Don't Allow sends it a refusal.
    public func answer(_ consent: CloudConsent, allow: Bool) async {
        do {
            try await service.answerCloudConsent(consent.id, allow: allow)
            show(pending.filter { $0.id != consent.id })
        } catch {
            failure = error
        }
    }
}
