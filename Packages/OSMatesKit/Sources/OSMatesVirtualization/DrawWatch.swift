import Foundation

// Whether macOS draws a machine's window, from the newest frame the display stream or a capture gave, and how often
// a stream start or a capture that failed or ran out of time is tried again (ADR-0071).
@MainActor
final class DrawWatch {
    typealias Instant = ContinuousClock.Instant

    // A window macOS draws gives a sample at least once a second, still or not: 2 Hz with at most 1.02 s between
    // samples in the day-0 probe.
    nonisolated static let drawnWithin = Duration.seconds(2)
    nonisolated static let retryEvery = Duration.seconds(5)

    private let machine: String
    private let readings: @MainActor () -> HostDisplays.Readings
    private let drawnWithin: Duration
    private let retryEvery: Duration
    private(set) var undrawnSince: Instant?
    private var lastFailure: Instant?
    private var woke = false

    init(
        machine: String, readings: @escaping @MainActor () -> HostDisplays.Readings = HostDisplays.read,
        drawnWithin: Duration = DrawWatch.drawnWithin, retryEvery: Duration = DrawWatch.retryEvery
    ) {
        self.machine = machine
        self.readings = readings
        self.drawnWithin = drawnWithin
        self.retryEvery = retryEvery
    }

    // Drawn while a frame came within `drawnWithin` and no blank one after it.
    func isDrawn(drawnAt: Instant?, blankAt: Instant?, at now: Instant) -> Bool {
        let isDrawn =
            drawnAt.map { drawn in now - drawn < drawnWithin && blankAt.map { $0 < drawn } != false } ?? false
        if isDrawn {
            undrawnSince = nil
            lastFailure = nil
        } else if undrawnSince == nil {
            undrawnSince = now
        }
        return isDrawn
    }

    // A start or a capture goes at most every `retryEvery` after one failed, or at once after the Mac woke.
    func mayTry(at now: Instant) -> Bool {
        woke || lastFailure.map { now - $0 >= retryEvery } ?? true
    }

    func failed(at now: Instant) {
        lastFailure = now
        woke = false
        if undrawnSince == nil {
            undrawnSince = now
        }
    }

    // The displays woke or the session came back to the console.
    func wake() {
        woke = true
    }

    func reason(at now: Instant) -> String {
        HostDisplays.whyUndrawn(machine, for: now - (undrawnSince ?? now), readings: readings())
    }
}
