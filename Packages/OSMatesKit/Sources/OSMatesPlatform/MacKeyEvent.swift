import AppKit
import Carbon.HIToolbox
import OSMatesDomain

// What an AppKit event tells of the person's keyboard: the key by its place, which takes the keyboard's layout kind,
// and the modifier keys the Mac had down at the event (ADR-0054).
public struct MacKeyEvent {
    public let event: NSEvent

    public init(_ event: NSEvent) {
        self.event = event
    }

    // ANSI when the event does not say, as a pointer event does not.
    public var kind: MacKeyboardKind {
        guard [.keyDown, .keyUp, .flagsChanged].contains(event.type), let source = event.cgEvent else { return .ansi }
        return Self.kind(ofKeyboardType: source.getIntegerValueField(.keyboardEventKeyboardType))
    }

    public static func kind(ofKeyboardType type: Int64) -> MacKeyboardKind {
        switch Int(KBGetLayoutType(Int16(truncatingIfNeeded: type))) {
        case kKeyboardISO: .iso
        case kKeyboardJIS: .jis
        default: .ansi
        }
    }

    public var key: Key? {
        MacKeyCodes.key(for: event.keyCode, kind: kind)
    }

    // What the layout types for the key with Command alone, which key equivalents match: with Control down,
    // `characters` is a control character.
    public var commandCharacters: String? {
        guard event.type == .keyDown || event.type == .keyUp else { return nil }
        return event.characters(byApplyingModifiers: .command)
    }

    // A flags change's key is down after it. Hardware events tell the left key from the right one; an event without
    // that says only whether a key of the kind is down.
    public var isDown: Bool {
        let flags = event.modifierFlags
        if event.keyCode == MacKeyCodes.capsLock {
            return flags.contains(.capsLock)
        }
        if event.keyCode == MacKeyCodes.function {
            return flags.contains(.function)
        }
        guard let key, let modifier = key.modifier else { return false }
        if let device = MacKeyCodes.deviceFlag(of: key), flags.rawValue & Self.deviceFlags != 0 {
            return flags.rawValue & device != 0
        }
        return flags.contains(Self.flag(of: modifier))
    }

    // The modifier keys down at the event, by side when its flags tell; both sides of a kind whose flag is set when
    // they do not.
    public var modifierKeys: Set<Key> {
        Self.modifierKeys(of: event.modifierFlags)
    }

    public static func modifierKeys(of flags: NSEvent.ModifierFlags) -> Set<Key> {
        let sided = flags.rawValue & deviceFlags != 0
        return Set(
            modifiers.filter { key in
                guard let modifier = key.modifier, flags.contains(flag(of: modifier)) else { return false }
                guard sided, let device = MacKeyCodes.deviceFlag(of: key) else { return true }
                return flags.rawValue & device != 0
            })
    }

    private static let modifiers: [Key] = Key.allCases.filter { $0.modifier != nil }
    private static let deviceFlags = modifiers.compactMap(MacKeyCodes.deviceFlag(of:)).reduce(0, |)

    private static func flag(of modifier: KeyModifier) -> NSEvent.ModifierFlags {
        switch modifier {
        case .shift: .shift
        case .control: .control
        case .option: .option
        case .command: .command
        }
    }
}
