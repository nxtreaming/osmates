import Foundation
import OSMatesDomain

// The worker hands these to each engine for the guests that take files across the window (ADR-0043).
public typealias FileDropHandler = @MainActor ([URL], DisplayPoint) -> Void

public struct FileDragOut: Sendable {
    public typealias Nudge = @MainActor @Sendable () -> Void

    // None on failure; `nudge` comes once the helper's window waits, which a macOS drag finds only as it moves.
    public var take: @MainActor (DisplayPoint, _ nudge: @escaping Nudge) async -> [DraggedFile]
    public var copy: @Sendable (GuestDraggedFile, URL) async throws -> Void

    public init(
        take: @escaping @MainActor (DisplayPoint, _ nudge: @escaping Nudge) async -> [DraggedFile],
        copy: @escaping @Sendable (GuestDraggedFile, URL) async throws -> Void
    ) {
        self.take = take
        self.copy = copy
    }
}

extension FileDragOut {
    // How far a step moves the guest's pointer for its drag to find the window under it, in guest pixels.
    public static let step = 4

    public static func aside(of point: DisplayPoint) -> DisplayPoint {
        DisplayPoint(x: point.x >= step ? point.x - step : point.x + step, y: point.y)
    }
}
