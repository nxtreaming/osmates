import AppKit
import OSMatesDomain
import Virtualization

// The person's keys take the keyboard's turns with agents' keys (ADR-0066), and input waits when it moves between the
// keyboard and the pointer, which the view sends on paths of their own (ADR-0048). A macOS guest gets the person's own
// key events; another gets events made from the window's key transitions, in the ANSI codes the framework's USB
// keyboard takes, carrying the modifiers the person and agents hold (ADR-0054).
@MainActor
public final class PersonInput {
    public enum Step {
        // A key for the guest, with the person's own event when it is that transition.
        case key(KeyTransition, NSEvent?)
        // A key no Key names, which only a guest that takes the person's own events gets.
        case event(NSEvent)
        // Something that keeps its place among the keys, such as a menu's key equivalent.
        case perform(@MainActor () -> Void)
    }

    private enum Waiting {
        case key(KeyTransition, NSEvent?)
        case event(NSEvent)
        case perform(@MainActor () -> Void)
        case pointer(NSEvent)

        var device: InputState.Device {
            if case .pointer = self { .pointer } else { .keyboard }
        }
    }

    public let view: NSView
    private let state: InputState
    private let passesEvents: Bool
    private let post: @MainActor (NSEvent) -> Void
    private var waiting: [Waiting] = []
    private var isDelivering = false
    private var last: (device: InputState.Device, at: ContinuousClock.Instant)?
    // Pointer events posted again, which AppKit dispatches once more.
    private var posted: [(type: NSEvent.EventType, timestamp: TimeInterval)] = []
    // The person's key-downs the guest holds: a release made for one names the key as its press did, since an ISO
    // keyboard's code and type differ from the ANSI ones of the key's place.
    private var presses: [Key: NSEvent] = [:]

    init(
        view: NSView, state: InputState, passesEvents: Bool,
        post: @escaping @MainActor (NSEvent) -> Void = { NSApp.postEvent($0, atStart: false) }
    ) {
        self.view = view
        self.state = state
        self.passesEvents = passesEvents
        self.post = post
    }

    // The framework's own way to the Mac's system shortcuts, for a guest that takes keys as they are (ADR-0054).
    public func capturesSystemKeys(_ captures: Bool) {
        (view as? VZVirtualMachineView)?.capturesSystemKeys = captures
    }

    // The steps in order, then `pointer`. Returns `pointer` when nothing waits before it, for AppKit to dispatch now;
    // otherwise it is posted again in its turn.
    public func deliver(_ steps: [Step], then pointer: NSEvent?) -> NSEvent? {
        guard !steps.isEmpty || isDelivering || keyIsHandingOver else { return pointer }
        for step in steps {
            switch step {
            case .key(let transition, let event): waiting.append(.key(transition, event))
            case .event(let event): waiting.append(.event(event))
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
                if let last, last.device != next.device {
                    let wait = last.at + InputSynthesizer.handoverInterval - ContinuousClock.now
                    if wait > .zero {
                        try? await Task.sleep(for: wait)
                    }
                }
                switch next {
                case .key(let transition, let event):
                    try? await state.changeKeyboard { send(transition, event) }
                case .event(let event):
                    if passesEvents {
                        try? await state.changeKeyboard { send(event) }
                    }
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

    private func send(_ transition: KeyTransition, _ event: NSEvent?) {
        let key = transition.key
        if key.modifier != nil {
            if transition.isDown {
                state.personModifiers.insert(key)
            } else {
                state.personModifiers.remove(key)
            }
        }
        if passesEvents, let event {
            switch event.type {
            case .keyDown: presses[key] = event
            case .keyUp: presses[key] = nil
            default: break
            }
            send(event)
        } else if let event = made(transition) {
            send(event)
        }
    }

    private func send(_ event: NSEvent) {
        switch event.type {
        case .keyDown: view.keyDown(with: event)
        case .keyUp: view.keyUp(with: event)
        default: view.flagsChanged(with: withDeviceFlag(event))
        }
    }

    // The event hardware sends for the transition, in the ANSI code of the key's place unless the person pressed it,
    // carrying the modifiers the person and agents hold.
    private func made(_ transition: KeyTransition) -> NSEvent? {
        let key = transition.key
        if !transition.isDown, let press = presses.removeValue(forKey: key), let release = release(of: press) {
            return release
        }
        guard let code = MacKeyCodes.code(of: key) else { return nil }
        if key == .capsLock {
            guard transition.isDown else { return nil }
            // Each change of the Caps Lock flag is a press of the key.
            state.flags.formSymmetricDifference(.capsLock)
            return keyEvent(.flagsChanged, code: code, flags: state.combinedFlags)
        }
        if key.modifier != nil {
            return keyEvent(.flagsChanged, code: code, flags: state.combinedFlags)
        }
        return keyEvent(
            transition.isDown ? .keyDown : .keyUp, code: code, flags: state.combinedFlags,
            characters: InputSynthesizer.characters(key))
    }

    private func release(of press: NSEvent) -> NSEvent? {
        guard let release = press.cgEvent?.copy() else { return nil }
        release.type = .keyUp
        release.flags = CGEventFlags(rawValue: UInt64(state.combinedFlags.rawValue))
        return NSEvent(cgEvent: release)
    }

    // The view ignores a modifier's press without its key's device-dependent flag (ADR-0011), which hardware events
    // carry and synthesized ones may lack.
    private func withDeviceFlag(_ event: NSEvent) -> NSEvent {
        guard let key = MacKeyCodes.key(for: event.keyCode), key.modifier != nil,
            event.modifierFlags.rawValue & Self.deviceFlags == 0
        else { return event }
        let flags = InputSynthesizer.flags(key)
        guard event.modifierFlags.contains(flags.intersection(.deviceIndependentFlagsMask)) else { return event }
        return keyEvent(.flagsChanged, code: event.keyCode, flags: event.modifierFlags.union(flags)) ?? event
    }

    private static let deviceFlags = Key.allCases.compactMap(MacKeyCodes.deviceFlag(of:)).reduce(0, |)

    private func keyEvent(
        _ type: NSEvent.EventType, code: UInt16, flags: NSEvent.ModifierFlags, characters: String = ""
    ) -> NSEvent? {
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window?.windowNumber ?? 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
    }
}
