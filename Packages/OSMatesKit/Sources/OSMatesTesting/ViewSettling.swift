import AppKit

@MainActor
public enum ViewSettling {
    public struct Unsettled: Error, CustomStringConvertible {
        public let turns: Int
        public let limit: Duration

        public var description: String {
            "The view still changed after \(turns) turns of the main run loop, its limit of \(limit)"
        }
    }

    // Lays the view out and gives the main run loop a turn, on which SwiftUI hands over preferences and a view's tasks
    // go on, until what `state` reads stays the same for `quiet` turns in a row. A view still changing at `limit`
    // throws, and so does a cancel.
    @discardableResult
    public static func settle<State: Equatable>(
        _ view: NSView, quiet: Int = 3, within limit: Duration = .seconds(30), watching state: () -> State
    ) async throws -> State {
        let deadline = ContinuousClock.now + limit
        view.layoutSubtreeIfNeeded()
        var last = state()
        var turns = 0
        var still = 0
        while still < quiet {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Unsettled(turns: turns, limit: limit) }
            // A main-actor job that yields waits for one turn of the main run loop.
            await Task.yield()
            view.layoutSubtreeIfNeeded()
            turns += 1
            let now = state()
            still = now == last ? still + 1 : 0
            last = now
        }
        return last
    }

    // Until the frames of the view and every view in it stay the same.
    public static func settle(_ view: NSView, quiet: Int = 3, within limit: Duration = .seconds(30)) async throws {
        try await settle(view, quiet: quiet, within: limit) { frames(in: view) }
    }

    static func frames(in view: NSView) -> [NSRect] {
        [view.frame] + view.subviews.flatMap { frames(in: $0) }
    }
}
