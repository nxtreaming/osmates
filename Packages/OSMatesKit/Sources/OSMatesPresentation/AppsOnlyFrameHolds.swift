import Foundation

// Which host of app windows gets each of the display's frames (ADR-0249 point 7). A host holds the newest frame it got
// and lets an older one go once a newer one is drawn, so it holds one or two; one that still holds an older frame gets
// no newer one, which goes at once, and one that held it for a second is hung or gone and lets go of every frame, so
// that the display's three surfaces never all stay held.
public struct AppsOnlyFrameHolds<Reader: Hashable> {
    public enum Decision: Equatable, Sendable {
        case hand
        case skip
        // The reader lets go of every frame it held, and gets this one no more than the ring holds it for it.
        case reset
    }

    private struct Held: Equatable {
        var slot: Int
        var number: UInt64
        var at: ContinuousClock.Instant
    }

    private var held: [Reader: [Held]] = [:]

    public static var longestHold: Duration { .seconds(1) }

    public init() {}

    public mutating func frame(slot: Int, number: UInt64, for reader: Reader, at now: ContinuousClock.Instant)
        -> Decision
    {
        var frames = held[reader] ?? []
        if frames.count > 1, let oldest = frames.first, now - oldest.at >= Self.longestHold {
            held[reader] = []
            return .reset
        }
        guard frames.count <= 1 else { return .skip }
        frames.append(Held(slot: slot, number: number, at: now))
        held[reader] = frames
        return .hand
    }

    // False for a frame the reader does not hold.
    public mutating func released(slot: Int, number: UInt64, by reader: Reader) -> Bool {
        guard var frames = held[reader],
            let index = frames.firstIndex(where: { $0.slot == slot && $0.number == number })
        else { return false }
        frames.remove(at: index)
        held[reader] = frames
        return true
    }

    public mutating func remove(_ reader: Reader) {
        held[reader] = nil
    }

    public func holds(_ reader: Reader) -> Int {
        held[reader]?.count ?? 0
    }
}
