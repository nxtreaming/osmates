import Foundation
import OSMatesDomain

// Text on the guest's keyboard layout, and Windows shortcuts by its letters (ADR-0115).
extension VirtualMachineRunner {
    // A Windows guest's layout, asked before the input turn so that the request holds nobody: within 2 s, or for
    // osmatesd's own presses within 15 s while the agent connects. Any failure is no map.
    func guestLayout(for actions: [InputAction], by caller: InputCaller) async -> GuestKeyboardLayout? {
        guard caller != .window, assignment?.spec.guestSystem == .windows, InputAction.needsGuestLayout(actions) else {
            return nil
        }
        if caller == .osmatesd {
            let wait = InputAction.signInLayoutWait
            return try? await Self.withTimeout(wait) {
                try await self.withGuestAgent(waiting: wait) { try await $0.keyboardLayout() }
            }
        }
        guard let agent = readyAgent() else { return nil }
        return try? await Self.withTimeout(InputAction.layoutWait) { try await agent.keyboardLayout() }
    }

    // In the input turn, before the first send: each text as one action of runs on the layout, or as US keystrokes
    // where US is the guest's, or nothing at all; letter and digit shortcuts by the layout's virtual keys. The worker
    // checks the bound on what it maps, but for its own presses (ADR-0066 point 8).
    func mapped(_ actions: [InputAction], on layout: GuestKeyboardLayout?, by caller: InputCaller) throws
        -> [InputAction]
    {
        guard caller != .window else { return actions }
        var holding = Set<KeyModifier>()
        var mapped: [InputAction] = []
        // Kept only once the whole request maps; a mapped key counts as down while this request or the caller holds it.
        var keys = shortcutKeys[caller] ?? [:]
        var pressedHere = Set<Key>()
        let held = heldByCallers.keys(heldBy: caller)
        for action in actions {
            switch action {
            case .type(let text):
                mapped.append(try typed(text, on: layout))
            case .press(var keystroke):
                if let layout, !keystroke.modifiers.isDisjoint(with: Self.shortcutModifiers) {
                    keystroke.key = Self.shortcutKey(keystroke.key, on: layout)
                }
                mapped.append(.press(keystroke))
            case .keyDown(let key):
                if let modifier = key.modifier {
                    holding.insert(modifier)
                    mapped.append(action)
                } else if let layout, key.isLetterOrDigit,
                    !holding.union(heldModifiers(of: caller)).isDisjoint(with: Self.shortcutModifiers)
                {
                    let pressed = Self.shortcutKey(key, on: layout)
                    keys[key] = pressed
                    pressedHere.insert(pressed)
                    mapped.append(.keyDown(pressed))
                } else {
                    mapped.append(action)
                }
            case .keyUp(let key):
                if let modifier = key.modifier {
                    holding.remove(modifier)
                }
                // The key its keyDown pressed, whatever the layout is now, while it is still down.
                if let pressed = keys.removeValue(forKey: key), pressedHere.contains(pressed) || held.contains(pressed)
                {
                    mapped.append(.keyUp(pressed))
                } else {
                    mapped.append(action)
                }
            default:
                mapped.append(action)
            }
        }
        if caller != .osmatesd, mapped.contains(where: { if case .keystrokes = $0 { true } else { false } }) {
            let duration = InputAction.typingDuration(of: mapped) + InputAction.approach(of: mapped)
            if duration > InputAction.maximumTypingDuration {
                throw ServiceError.notTypeable(.tooLong(duration, layout: layout?.layout))
            }
        }
        shortcutKeys[caller] = keys.isEmpty ? nil : keys
        return mapped
    }

    private func typed(_ text: String, on layout: GuestKeyboardLayout?) throws -> InputAction {
        if let layout {
            do {
                return .keystrokes(try layout.runs(typing: text))
            } catch {
                throw ServiceError.notTypeable(error)
            }
        }
        // Without a map, only a guest installed with US, or one OSMates did not install, takes US keystrokes.
        if assignment?.spec.guestSystem == .windows, let installed = assignment?.spec.guestKeyboard,
            installed.caseInsensitiveCompare(WindowsKeyboards.us) != .orderedSame
        {
            throw ServiceError.notTypeable(.unknownLayout(installed: installed))
        }
        if let character = text.first(where: { !USKeyboardLayout.canType(String($0)) }) {
            throw ServiceError.notTypeable(.character(String(character), layout: nil))
        }
        return .type(text)
    }

    private static let shortcutModifiers: Set<KeyModifier> = [.control, .option, .command]

    private static func shortcutKey(_ key: Key, on layout: GuestKeyboardLayout) -> Key {
        GuestKeyboardLayout.virtualKey(of: key).flatMap(layout.key(forVirtualKey:)) ?? key
    }

    private func heldModifiers(of caller: InputCaller) -> Set<KeyModifier> {
        Set(heldByCallers.keys(heldBy: caller).compactMap(\.modifier))
    }
}
