import AppKit
import OSMatesDomain

// The view sends keys and pointer to the guest on paths of their own, so they are paced as agents' are (ADR-0048).
@MainActor
public final class PersonInput {
    public enum Step {
        // For the view's keyDown, keyUp or flagsChanged, by the event's type.
        case key(NSEvent)
        // The keys and modifiers the guest holds go up there, in the order given.
        case release([UInt16])
        // Something that keeps its place among the keys, such as a menu's key equivalent.
        case perform(@MainActor () -> Void)
    }

    private enum Waiting {
        case key(NSEvent)
        case perform(@MainActor () -> Void)
        case pointer(NSEvent)

        var device: InputState.Device {
            if case .pointer = self { .pointer } else { .keyboard }
        }
    }

    private let view: NSView
    private let post: @MainActor (NSEvent) -> Void
    private var waiting: [Waiting] = []
    private var isDelivering = false
    private var last: (device: InputState.Device, at: ContinuousClock.Instant)?
    // Pointer events posted again, which AppKit dispatches once more.
    private var posted: [(type: NSEvent.EventType, timestamp: TimeInterval)] = []

    public init(view: NSView, post: @escaping @MainActor (NSEvent) -> Void = { NSApp.postEvent($0, atStart: false) }) {
        self.view = view
        self.post = post
    }

    // The steps in order, then `pointer`. Returns `pointer` when nothing waits before it, for AppKit to dispatch now;
    // otherwise it is posted again in its turn.
    public func deliver(_ steps: [Step], then pointer: NSEvent?) -> NSEvent? {
        guard !steps.isEmpty || isDelivering || keyIsHandingOver else { return pointer }
        for step in steps {
            switch step {
            case .key(let event): waiting.append(.key(event))
            case .release(let codes): waiting += releases(codes).map(Waiting.key)
            case .perform(let body): waiting.append(.perform(body))
            }
        }
        if let pointer {
            waiting.append(.pointer(pointer))
        }
        drain()
        return nil
    }

    // A pointer event the window does not route, such as a drag or a button's release, keeps its place too.
    public func passes(_ event: NSEvent) -> NSEvent? {
        deliver([], then: event)
    }

    // Whether AppKit dispatches a pointer event that this posted again, which goes on as it is.
    public func isRedelivered(_ event: NSEvent) -> Bool {
        guard let index = posted.firstIndex(where: { $0.type == event.type && $0.timestamp == event.timestamp })
        else { return false }
        posted.remove(at: index)
        return true
    }

    private var keyIsHandingOver: Bool {
        guard let last, last.device == .keyboard else { return false }
        return ContinuousClock.now < last.at + InputSynthesizer.handoverInterval
    }

    private func drain() {
        guard !isDelivering else { return }
        isDelivering = true
        Task {
            while !waiting.isEmpty {
                let next = waiting.removeFirst()
                if let last {
                    let interval =
                        last.device == next.device
                        ? InputSynthesizer.keystrokeInterval : InputSynthesizer.handoverInterval
                    let wait = last.at + interval - ContinuousClock.now
                    if wait > .zero {
                        try? await Task.sleep(for: wait)
                    }
                }
                switch next {
                case .key(let event): send(event)
                case .perform(let body): body()
                case .pointer(let event):
                    posted.append((event.type, event.timestamp))
                    post(event)
                }
                last = (next.device, ContinuousClock.now)
            }
            isDelivering = false
        }
    }

    private func send(_ event: NSEvent) {
        switch event.type {
        case .keyDown: view.keyDown(with: event)
        case .keyUp: view.keyUp(with: event)
        default: view.flagsChanged(with: Self.withDeviceFlag(event))
        }
    }

    // The view ignores a modifier's press without its key's device-dependent flag (ADR-0011), which hardware events
    // carry and synthesized ones may lack.
    private static func withDeviceFlag(_ event: NSEvent) -> NSEvent {
        guard let key = MacKeyCodes.key(for: event.keyCode), key.modifier != nil,
            event.modifierFlags.rawValue & deviceFlags == 0
        else { return event }
        let flags = InputSynthesizer.flags(key)
        guard event.modifierFlags.contains(flags.intersection(.deviceIndependentFlagsMask)) else { return event }
        return keyEvent(
            .flagsChanged, code: event.keyCode, flags: event.modifierFlags.union(flags), window: event.windowNumber)
            ?? event
    }

    private static let deviceFlags = Key.allCases.compactMap(MacKeyCodes.deviceFlag(of:)).reduce(0, |)

    // A key goes up, and a modifier with the flags of the modifiers still down, as hardware sends them.
    private func releases(_ codes: [UInt16]) -> [NSEvent] {
        var down = codes.compactMap(MacKeyCodes.key(for:)).filter { $0.modifier != nil }
        let window = view.window?.windowNumber ?? 0
        return codes.compactMap { code in
            guard let key = MacKeyCodes.key(for: code) else { return nil }
            guard key.modifier != nil else { return Self.keyEvent(.keyUp, code: code, flags: [], window: window) }
            down.removeAll { $0 == key }
            let flags = down.reduce(NSEvent.ModifierFlags()) { $0.union(InputSynthesizer.flags($1)) }
            return Self.keyEvent(.flagsChanged, code: code, flags: flags, window: window)
        }
    }

    private static func keyEvent(_ type: NSEvent.EventType, code: UInt16, flags: NSEvent.ModifierFlags, window: Int)
        -> NSEvent?
    {
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
            keyCode: code)
    }
}
