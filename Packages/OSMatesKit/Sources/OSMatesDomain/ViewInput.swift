import Foundation

// The longest an input's delivery takes while the machine takes input: the handover between the keyboard and the
// pointer, the keyboard's pace, and for text the wait for the guest's layout (ADR-0066, ADR-0115, ADR-0174).
public enum ViewInputAllowance {
    public static let handover = Duration.milliseconds(50)
    public static let layoutWait = InputAction.layoutWait
    // What a view's input may hold out, and wait, on either Mac.
    public static let window = Duration.milliseconds(3000)
    // No input lands later than this after the person made it.
    public static let maximumAge = Duration.seconds(10)

    public static func of(_ input: RemoteInput) -> Duration {
        switch input {
        case .move: handover
        case .keyDown, .keyUp, .buttonDown, .buttonUp, .scroll: handover + InputAction.keyInterval
        case .text(let text):
            handover + InputAction.keyInterval * InputAction.estimatedKeyChanges(typing: text) + layoutWait
        }
    }
}

// A view's input in the worker: it waits in order within its bounds, a move replaces the move at the tail, and one
// item at a time goes to the machine. `doneThrough` says what is delivered, dropped or replaced (ADR-0174).
public struct ViewInputQueue: Sendable {
    public static let maximumAllowance = ViewInputAllowance.window
    public static let maximumItems = 128
    public static let maximumBytes = 16 * 1024

    public enum Admission: Hashable, Sendable {
        case accepted
        // Past one of the bounds: the view ends.
        case overflow
        // A sequence that doesn't follow the last, or an `after` older than the last item's or newer than the newest
        // mark the worker wrote: the view closes.
        case malformed
    }

    private struct Entry: Hashable, Sendable {
        var item: ViewInputItem
        var bytes: Int
        var allowance: Duration
    }

    private var waiting: [Entry] = []
    private var inFlight: Entry?
    private var lastReceived: UInt64 = 0
    private var lastAfter: UInt64 = 0

    public init() {}

    public var isEmpty: Bool { waiting.isEmpty && inFlight == nil }
    public var waitingCount: Int { waiting.count }
    public var hasItemInFlight: Bool { inFlight != nil }

    // Everything up to here is done: one less than the oldest item waiting or in flight, or the last received.
    public var doneThrough: UInt64 {
        let oldest = inFlight?.item.sequence ?? waiting.first?.item.sequence
        return oldest.map { $0 - 1 } ?? lastReceived
    }

    public mutating func receive(_ item: ViewInputItem, bytes: Int, newestMark: UInt64) -> Admission {
        guard item.sequence == lastReceived + 1, item.after >= lastAfter, item.after <= newestMark else {
            return .malformed
        }
        lastReceived = item.sequence
        lastAfter = item.after
        let entry = Entry(item: item, bytes: bytes, allowance: ViewInputAllowance.of(item.input))
        if item.input.isMove, let tail = waiting.last, tail.item.input.isMove {
            waiting[waiting.count - 1] = entry
            return .accepted
        }
        let held = (waiting + [inFlight].compactMap(\.self))
        let allowance = held.reduce(entry.allowance) { $0 + $1.allowance }
        let size = held.reduce(entry.bytes) { $0 + $1.bytes }
        guard held.count < Self.maximumItems, allowance <= Self.maximumAllowance, size <= Self.maximumBytes else {
            return .overflow
        }
        waiting.append(entry)
        return .accepted
    }

    // The next item for the machine, only once the one before is done.
    public mutating func next() -> ViewInputItem? {
        guard inFlight == nil, !waiting.isEmpty else { return nil }
        inFlight = waiting.removeFirst()
        return inFlight?.item
    }

    // The item in flight was delivered or dropped.
    public mutating func finished() {
        inFlight = nil
    }

    // The view ended: nothing waits and nothing more goes.
    public mutating func drop() {
        waiting.removeAll()
        inFlight = nil
    }
}

// A view's input on the viewing Mac: what is out within the worker's window, what waits behind it, and how old the
// oldest is. Past any bound the view ends as `inputStalled` (ADR-0174).
public struct ViewerInput: Sendable {
    public static let window = ViewInputAllowance.window
    public static let windowBytes = 8 * 1024
    public static let unsentAllowance = ViewInputAllowance.window
    public static let unsentBytes = 8 * 1024

    public enum Outcome: Hashable, Sendable {
        case accepted
        // No mark came yet, so the view takes no input.
        case notReady
        // Past what may wait, or older than may land: the view ends.
        case stalled
    }

    private struct Made: Hashable, Sendable {
        var input: RemoteInput
        var after: UInt64
        var madeAt: Duration
        var bytes: Int
        var allowance: Duration
    }

    private struct Sent: Hashable, Sendable {
        var sequence: UInt64
        var madeAt: Duration
        var bytes: Int
        var allowance: Duration
    }

    private var mark: UInt64?
    private var nextSequence: UInt64 = 1
    private var sent: [Sent] = []
    private var unsent: [Made] = []

    public init() {}

    public var isReady: Bool { mark != nil }
    public var outstanding: Int { sent.count }
    public var waiting: Int { unsent.count }

    // A mark from the worker; an older one than the last is the worker's fault and closes the view.
    public mutating func read(mark milliseconds: UInt64) -> Bool {
        guard milliseconds >= (mark ?? 0) else { return false }
        mark = milliseconds
        return true
    }

    // The person made input at `now`, on the viewer's clock since the view opened.
    public mutating func make(_ input: RemoteInput, at now: Duration) -> Outcome {
        guard let mark else { return .notReady }
        let made = Made(
            input: input, after: mark, madeAt: now, bytes: Self.bytes(of: input),
            allowance: ViewInputAllowance.of(input))
        if input.isMove, let tail = unsent.last, tail.input.isMove {
            unsent[unsent.count - 1] = made
            return isStalled(at: now) ? .stalled : .accepted
        }
        let allowance = unsent.reduce(made.allowance) { $0 + $1.allowance }
        let size = unsent.reduce(made.bytes) { $0 + $1.bytes }
        guard allowance <= Self.unsentAllowance, size <= Self.unsentBytes else { return .stalled }
        unsent.append(made)
        return isStalled(at: now) ? .stalled : .accepted
    }

    // What fits the window now, numbered in order.
    public mutating func sendable() -> [ViewInputItem] {
        var items: [ViewInputItem] = []
        while let first = unsent.first {
            let allowance = sent.reduce(first.allowance) { $0 + $1.allowance }
            let size = sent.reduce(first.bytes) { $0 + $1.bytes }
            guard sent.isEmpty || (allowance <= Self.window && size <= Self.windowBytes) else { break }
            unsent.removeFirst()
            let item = ViewInputItem(sequence: nextSequence, after: first.after, input: first.input)
            sent.append(
                Sent(sequence: nextSequence, madeAt: first.madeAt, bytes: first.bytes, allowance: first.allowance))
            nextSequence += 1
            items.append(item)
        }
        return items
    }

    // The worker's cumulative answer; one past what was sent closes the view.
    public mutating func done(through sequence: UInt64) -> Bool {
        guard sequence < nextSequence else { return false }
        sent.removeAll { $0.sequence <= sequence }
        return true
    }

    // Input older than may land without its answer, sent or not.
    public func isStalled(at now: Duration) -> Bool {
        let oldest = [sent.first?.madeAt, unsent.first?.madeAt].compactMap(\.self).min()
        return oldest.map { now - $0 > ViewInputAllowance.maximumAge } ?? false
    }

    public mutating func drop() {
        sent.removeAll()
        unsent.removeAll()
    }

    static func bytes(of input: RemoteInput) -> Int {
        ViewMessage.input(ViewInputItem(sequence: 1, after: 0, input: input)).encoded.count
    }
}
