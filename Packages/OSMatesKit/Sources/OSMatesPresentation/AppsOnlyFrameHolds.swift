import Foundation

// Which host of app windows gets each of the display's frames (ADR-0249 point 7). A host holds the newest frame it got
// and lets an older one go once a newer one is drawn, so it holds one or two; one that still holds two gets no newer
// frame, which goes at once, and gets the newest again once it lets one go. A host that still holds a frame a second
// after a newer one came is hung or gone and lets go of every frame, whether a frame comes or not, so that the
// display's three surfaces never all stay held.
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
        // When a newer frame came, after which the reader lets this one go.
        var since: ContinuousClock.Instant?
    }

    private var held: [Reader: [Held]] = [:]
    // Readers that did not get the newest frame.
    private var behind: Set<Reader> = []

    public static var longestHold: Duration { .seconds(1) }

    public init() {}

    public mutating func frame(slot: Int, number: UInt64, for reader: Reader, at now: ContinuousClock.Instant)
        -> Decision
    {
        var frames = held[reader] ?? []
        for index in frames.indices where frames[index].since == nil && frames[index].number < number {
            frames[index].since = now
        }
        if Self.isHung(frames, at: now) {
            held[reader] = []
            behind.insert(reader)
            return .reset
        }
        guard frames.count <= 1 else {
            held[reader] = frames
            behind.insert(reader)
            return .skip
        }
        frames.append(Held(slot: slot, number: number))
        held[reader] = frames
        behind.remove(reader)
        return .hand
    }

    // The readers that held a frame a second past a newer one, which now hold nothing; the clock asks while frames go,
    // as a ring whose every surface is held makes no frame to ask at.
    public mutating func hung(at now: ContinuousClock.Instant) -> [Reader] {
        let hung = held.filter { Self.isHung($0.value, at: now) }.map(\.key)
        for reader in hung {
            held[reader] = []
            behind.insert(reader)
        }
        return hung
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

    // True once for a reader that missed the newest frame and can take one now: the display's frame is filled again,
    // so that every host ends on it.
    public mutating func caughtUp(_ reader: Reader) -> Bool {
        guard behind.contains(reader), holds(reader) <= 1 else { return false }
        behind.remove(reader)
        return true
    }

    public mutating func remove(_ reader: Reader) {
        held[reader] = nil
        behind.remove(reader)
    }

    public func holds(_ reader: Reader) -> Int {
        held[reader]?.count ?? 0
    }

    private static func isHung(_ frames: [Held], at now: ContinuousClock.Instant) -> Bool {
        frames.contains { $0.since.map { now - $0 >= longestHold } ?? false }
    }
}
