import Foundation

// What the worker has yet to write to one view, without blocking: the frames in flight with their streams in order,
// one slot for each small kind, where a newer value replaces one not yet written, and then the end (ADR-0174).
public struct ViewOutput: Sendable {
    public static let maximumFrames = 2

    private enum Slot: Int, CaseIterable, Sendable {
        case inputDone, mark, held, lease, agentPointer
    }

    private var slots: [Slot: ViewMessage] = [:]
    private var media: [ViewMessage] = []
    private var end: ViewMessage?
    private var isEnded = false

    public init() {}

    public var isEmpty: Bool { slots.isEmpty && media.isEmpty && end == nil }
    public var frames: Int { media.count { if case .frame = $0 { true } else { false } } }

    // False for a message of the other direction, a third frame, or anything after the end.
    @discardableResult
    public mutating func put(_ message: ViewMessage) -> Bool {
        guard !isEnded, message.direction == .toViewer else { return false }
        switch message {
        case .inputDone: slots[.inputDone] = message
        case .mark: slots[.mark] = message
        case .held, .resumed: slots[.held] = message
        case .lease: slots[.lease] = message
        case .agentPointer: slots[.agentPointer] = message
        case .stream: media.append(message)
        case .frame:
            guard frames < Self.maximumFrames else { return false }
            media.append(message)
        case .ended:
            slots.removeAll()
            media.removeAll()
            end = message
            isEnded = true
        case .ack, .alive, .keyFrame, .input:
            return false
        }
        return true
    }

    // The small messages first, so answers and marks never wait behind a frame; the end last of all.
    public mutating func next() -> ViewMessage? {
        for slot in Slot.allCases {
            if let message = slots.removeValue(forKey: slot) { return message }
        }
        if !media.isEmpty { return media.removeFirst() }
        defer { end = nil }
        return end
    }
}
