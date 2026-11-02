import Foundation
import OSMatesDomain

// A machine's last element reads, which a read with `since` compares with, and how a read is made from the guest's
// tree (ADR-0142). The worker is an actor whose guest call awaits, so a read begins and finishes in two synchronous
// steps: what reset the reads meanwhile keeps the read from being kept.
public struct AccessibilityReads: Sendable {
    struct Kept: Sendable {
        var id: String
        // As asked, a skeleton's depth the one it shows; a region's ref the one the guest gave it last.
        var request: AccessibilityTreeRequest
        var mode: AccessibilityReadMode
        // In its mode, with the refs its reader holds.
        var tree: AccessibilityTree
    }

    public struct Pending: Sendable {
        // What the guest is asked: a skeleton one level deeper than it shows.
        public let request: AccessibilityTreeRequest
        let asked: AccessibilityTreeRequest
        let mode: AccessibilityReadMode
        let since: Kept?
        let generation: UInt64
    }

    public struct Finished: Sendable {
        public var read: AccessibilityRead
        // The earlier ref of each element a changes read paired, by which an agent may still name it.
        public var earlierRefs: [String: String]
    }

    private var kept: [Kept] = []
    private var generation: UInt64 = 0
    private var lastRequest: SuspendingClock.Instant?
    private let makeID: @Sendable () -> String

    public init(makeID: @escaping @Sendable () -> String = AccessibilityReadLimits.randomReadID) {
        self.makeID = makeID
    }

    // Oldest first.
    public var ids: [String] {
        kept.map(\.id)
    }

    // A new epoch, whose guest refs are new; also the worker's end.
    public mutating func reset() {
        kept = []
        generation += 1
    }

    // An element request of any kind, which the guest's refs live after as these reads do.
    public mutating func touch(now: SuspendingClock.Instant) {
        if let lastRequest, now - lastRequest >= AccessibilityReadLimits.idle {
            reset()
        }
        lastRequest = now
    }

    public mutating func begin(_ request: AccessibilityReadRequest, now: SuspendingClock.Instant) throws -> Pending {
        touch(now: now)
        switch request {
        case .tree(let asked, let mode):
            return Pending(
                request: Self.guestRequest(asked, mode), asked: asked, mode: mode, since: nil, generation: generation)
        case .changes(let since, let timeout):
            guard let base = kept.first(where: { $0.id == since }) else {
                throw ServiceError.noSuchElementRead(since)
            }
            var asked = base.request
            asked.timeout = timeout
            return Pending(
                request: Self.guestRequest(asked, base.mode), asked: asked, mode: base.mode, since: base,
                generation: generation)
        }
    }

    // Compares with the copy `begin` took, so a base dropped meanwhile still compares.
    public mutating func finish(_ pending: Pending, tree: AccessibilityTree, now: SuspendingClock.Instant) throws
        -> Finished
    {
        let shown: AccessibilityTree =
            switch pending.mode {
            case .full: tree
            case .interactive: tree.interactive()
            case .skeleton: tree.skeleton(depth: pending.asked.maximumDepth)
            }
        var id = makeID()
        while kept.contains(where: { $0.id == id }) {
            id = makeID()
        }
        var request = pending.asked
        if request.scope == .element, let region = tree.elements.first {
            request.ref = region.ref
        }
        let read: AccessibilityRead
        var held = shown
        var earlierRefs: [String: String] = [:]
        if let base = pending.since {
            // Boxes are pixels of another display, so the reads of another size go.
            guard tree.displayWidth == base.tree.displayWidth, tree.displayHeight == base.tree.displayHeight else {
                kept.removeAll {
                    $0.tree.displayWidth != tree.displayWidth || $0.tree.displayHeight != tree.displayHeight
                }
                throw ServiceError.noSuchElementRead(base.id)
            }
            let comparison = shown.compared(with: base.tree, since: base.id)
            held.elements = comparison.held
            earlierRefs = comparison.earlierRefs
            read = AccessibilityRead(id: id, mode: pending.mode, changes: comparison.changes)
        } else {
            read = AccessibilityRead(id: id, mode: pending.mode, tree: shown)
        }
        touch(now: now)
        if generation == pending.generation {
            kept.append(Kept(id: id, request: request, mode: pending.mode, tree: held))
            if kept.count > AccessibilityReadLimits.kept {
                kept.removeFirst(kept.count - AccessibilityReadLimits.kept)
            }
        }
        return Finished(read: read, earlierRefs: earlierRefs)
    }

    private static func guestRequest(_ asked: AccessibilityTreeRequest, _ mode: AccessibilityReadMode)
        -> AccessibilityTreeRequest
    {
        var request = asked
        if mode == .skeleton {
            request.maximumDepth += 1
        }
        return request
    }
}
