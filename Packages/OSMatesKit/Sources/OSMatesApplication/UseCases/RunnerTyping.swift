import Foundation
import OSMatesDomain

// How the worker types on the guest's layout: Windows' map from its agent (ADR-0115), the Mac's copy of a macOS
// guest's layout with what refuses before any key (ADR-0125), or a Linux guest's US layout, whose others refuse text
// and move only the paste key (ADR-0165).
enum GuestTyping: Sendable {
    case windows(GuestKeyboardLayout)
    case macOS(MacTyping)
    case linux(LinuxTyping)
}

struct LinuxTyping: Hashable, Sendable {
    // Why text is refused: a layout other than US alone, which OSMates has no key map of.
    var text: TypingRefusal?
    var pasteKey: Key = .v
}

struct MacTyping: Hashable, Sendable {
    // Nil types as U.S.
    var map: MacKeyMap?
    // Why text is refused, and why letter and digit shortcuts with Command or Control are.
    var text: TypingRefusal?
    var shortcuts: TypingRefusal?
}

// Text on the guest's keyboard layout, and shortcuts by its letters (ADR-0115, ADR-0125).
extension VirtualMachineRunner {
    // Asked before the input turn so that the request holds nobody: within 2 s, or for osmatesd's own presses within
    // 15 s while the agent connects. Any failure is no answer. A macOS set-up's boot types without asking: provisioning
    // gives U.S. or ABC, and its locale step comes after its keys.
    func guestLayout(for actions: [InputAction], by caller: InputCaller) async -> GuestTyping? {
        guard caller != .window else { return nil }
        switch assignment?.spec.guestSystem {
        case .windows?:
            guard InputAction.needsGuestLayout(actions, holding: heldModifiers(of: caller)) else { return nil }
            return await askGuest(by: caller) { try await $0.keyboardLayout() }.map(GuestTyping.windows)
        case .macOS?:
            guard hostLocale != nil, !setsUpMacOS,
                InputAction.needsGuestLayout(actions, holding: heldModifiers(of: caller), pasting: true)
            else { return nil }
            return .macOS(await macTyping(for: await askGuest(by: caller) { try await $0.locale() }))
        case .linux?:
            guard InputAction.needsGuestLayout(actions, holding: heldModifiers(of: caller), pasting: true) else {
                return nil
            }
            return .linux(linuxTyping(for: await askGuest(by: caller) { try await $0.locale() }))
        // FreeBSD's image types on US, with no agent to ask (ADR-0207).
        case .freeBSD?, nil:
            return nil
        }
    }

    // The system's layouts as systemd-localed gives them, else those its cloud-init was given once it is known to
    // have run; a machine OSMates did not set up, or a disk image's whose agent never answered, types on US when its
    // agent does not say, as before (ADR-0165).
    func linuxTyping(for state: GuestLocaleState?) -> LinuxTyping {
        if let layout = state?.layout {
            return LinuxTyping(
                text: layout == LinuxKeyboards.us ? nil : .linuxLayout(GuestText.escaped(layout)),
                pasteKey: LinuxKeyboards.pasteKey(for: layout))
        }
        guard let spec = assignment?.spec, let installed = spec.guestKeyboards, installed != [LinuxKeyboards.us],
            spec.guestKeyboardsUnconfirmed != true || agentAnsweredInRun
        else {
            return LinuxTyping()
        }
        let layouts = installed.joined(separator: ",")
        return LinuxTyping(
            text: .unknownLayout(installed: .linux(layouts)), pasteKey: LinuxKeyboards.pasteKey(for: layouts))
    }

    private func askGuest<Answer: Sendable>(
        by caller: InputCaller, _ ask: @escaping @Sendable (any GuestAgent) async throws -> Answer
    ) async -> Answer? {
        if caller == .osmatesd {
            let wait = InputAction.signInLayoutWait
            return try? await Self.withTimeout(wait) {
                try await self.withGuestAgent(waiting: wait) { try await ask($0) }
            }
        }
        guard let agent = readyAgent() else { return nil }
        return try? await Self.withTimeout(InputAction.layoutWait) { try await ask(agent) }
    }

    // The account's layout when one is signed in, the lock screen included. Without one, nothing reads the login
    // window's layout, which the person can change: only a set-up of U.S. or ABC, or none, types as U.S. there. An
    // account whose layout the agent could not read is no login window.
    func macTyping(for state: GuestLocaleState?) async -> MacTyping {
        let other = (assignment?.spec.guestKeyboards ?? []).first { !MacKeyMap.typesAsUS($0) }
        guard let state, state.user != nil, let layout = state.layout else {
            guard let other else { return MacTyping() }
            let signedOut = state != nil && state?.user == nil
            let refusal: TypingRefusal =
                signedOut ? .loginWindow(installed: other) : .unknownLayout(installed: .macOS(other))
            return MacTyping(text: refusal, shortcuts: refusal)
        }
        var typing = MacTyping()
        if !MacKeyMap.typesAsUS(layout) {
            guard MacKeyMap.isLayoutID(layout),
                let map = await hostLocale?.keyMap(of: layout, keyboardType: state.keyboardType)
            else {
                let refusal = TypingRefusal.layoutNotOnThisMac(GuestText.escaped(layout))
                return MacTyping(text: refusal, shortcuts: refusal)
            }
            typing.map = map
        }
        if let kind = state.inputSourceKind, kind != .layout {
            typing.text = .inputMethod(GuestText.escaped(state.inputSource ?? layout))
        }
        return typing
    }

    // In the input turn, before the first send: each text as one action of runs on the layout, or as US keystrokes
    // where US is the guest's, or nothing at all; letter and digit shortcuts by the layout's letters. The worker
    // checks the bound on what it maps, but for its own presses (ADR-0066 point 8).
    func mapped(_ actions: [InputAction], on typing: GuestTyping?, by caller: InputCaller) throws -> [InputAction] {
        guard caller != .window else { return actions }
        // The caller's modifiers from earlier requests, and this request's key downs and ups.
        var holding = heldModifiers(of: caller)
        var mapped: [InputAction] = []
        // Kept only once the whole request maps; a mapped key counts as down while this request or the caller holds it.
        var keys = shortcutKeys[caller] ?? [:]
        var pressedHere = Set<Key>()
        let held = heldByCallers.keys(heldBy: caller)
        for action in actions {
            switch action {
            case .type(let text):
                mapped.append(try typed(text, on: typing))
            case .press(var keystroke):
                if let shortcut = try Self.shortcutKey(
                    keystroke.key, holding: keystroke.modifiers.union(holding), on: typing)
                {
                    keystroke.key = shortcut
                }
                mapped.append(.press(keystroke))
            case .keyDown(let key):
                if let modifier = key.modifier {
                    holding.insert(modifier)
                    mapped.append(action)
                } else if let pressed = try Self.shortcutKey(key, holding: holding, on: typing) {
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
            case .paste:
                if case .macOS(let mac)? = typing, let refusal = mac.shortcuts {
                    throw ServiceError.notTypeable(refusal)
                }
                mapped.append(action)
            default:
                mapped.append(action)
            }
        }
        if caller != .osmatesd, mapped.contains(where: { if case .keystrokes = $0 { true } else { false } }) {
            let duration = InputAction.typingDuration(of: mapped) + InputAction.approach(of: mapped)
            if duration > InputAction.maximumTypingDuration {
                throw ServiceError.notTypeable(.tooLong(duration, layout: typing?.layout))
            }
        }
        shortcutKeys[caller] = keys.isEmpty ? nil : keys
        return mapped
    }

    private func typed(_ text: String, on typing: GuestTyping?) throws -> InputAction {
        switch typing {
        case .windows(let layout)?:
            do {
                return .keystrokes(try layout.runs(typing: text))
            } catch {
                throw ServiceError.notTypeable(error)
            }
        case .macOS(let mac)?:
            if let refusal = mac.text {
                throw ServiceError.notTypeable(refusal)
            }
            if let map = mac.map {
                do {
                    return .keystrokes(try map.runs(typing: text))
                } catch {
                    throw ServiceError.notTypeable(error)
                }
            }
        case .linux(let linux)?:
            if let refusal = linux.text {
                throw ServiceError.notTypeable(refusal)
            }
        case nil:
            // Without a map, only a Windows guest installed with US, or one OSMates did not install, takes US
            // keystrokes.
            if assignment?.spec.guestSystem == .windows, let installed = assignment?.spec.guestKeyboards?.first,
                installed.caseInsensitiveCompare(WindowsKeyboards.us) != .orderedSame
            {
                throw ServiceError.notTypeable(.unknownLayout(installed: .windows(installed)))
            }
        }
        if let character = text.first(where: { !USKeyboardLayout.canType(String($0)) }) {
            throw ServiceError.notTypeable(.character(String(character), layout: nil))
        }
        return .type(text)
    }

    // The key a letter or digit goes to, held with a shortcut's modifier: on Windows by its virtual key with Control,
    // Alt or the Windows key; on macOS by the character with Command or Control, as menus match it. Nil leaves it.
    private static func shortcutKey(_ key: Key, holding: Set<KeyModifier>, on typing: GuestTyping?) throws -> Key? {
        guard key.isLetterOrDigit else { return nil }
        switch typing {
        case .windows(let layout)?:
            guard !holding.isDisjoint(with: [.control, .option, .command]) else { return nil }
            return GuestKeyboardLayout.virtualKey(of: key).flatMap(layout.key(forVirtualKey:)) ?? key
        case .macOS(let mac)?:
            guard !holding.isDisjoint(with: [.control, .command]) else { return nil }
            if let refusal = mac.shortcuts {
                throw ServiceError.notTypeable(refusal)
            }
            return mac.map.map { $0.shortcutKey(for: key, command: holding.contains(.command)) ?? key }
        case .linux?, nil:
            return nil
        }
    }

    private func heldModifiers(of caller: InputCaller) -> Set<KeyModifier> {
        Set(heldByCallers.keys(heldBy: caller).compactMap(\.modifier))
    }

    // In the caller's input turn. A macOS guest pastes with the key that gives v under Command on its layout, a Linux
    // guest with Control and the key that gives v on its first layout: what the request asked, else what the guest says
    // now within the layout's wait, as for the window's Edit > Paste.
    func pressPasteShortcut(on typing: GuestTyping? = nil) async throws {
        guard case .macOS = assignment?.spec.boot else {
            var key = Key.v
            if case .linux(let linux)? = typing {
                key = linux.pasteKey
            } else if assignment?.spec.guestSystem == .linux {
                key = linuxTyping(for: await askGuest(by: .window) { try await $0.locale() }).pasteKey
            }
            return try await send([.press(Keystroke(key, modifiers: [.control]))])
        }
        var key = Key.v
        var mac: MacTyping?
        if case .macOS(let asked)? = typing {
            mac = asked
        } else if hostLocale != nil, !setsUpMacOS {
            mac = await macTyping(for: await askGuest(by: .window) { try await $0.locale() })
        }
        if let mac {
            if let refusal = mac.shortcuts {
                throw ServiceError.notTypeable(refusal)
            }
            key = mac.map?.shortcutKey(for: .v, command: true) ?? .v
        }
        try await send([.press(Keystroke(key, modifiers: [.command]))])
    }

    // The keys a macOS set-up presses on a Resume, as its guest's layout gives them; nil when that layout cannot be
    // read or the Mac lacks it (ADR-0125).
    func setUpShortcuts(_ keystrokes: [Keystroke], through agent: any GuestAgent) async -> [Keystroke]? {
        guard let state = try? await Self.withTimeout(InputAction.layoutWait, { try await agent.locale() }),
            let layout = state.layout
        else { return nil }
        guard !MacKeyMap.typesAsUS(layout) else { return keystrokes }
        guard MacKeyMap.isLayoutID(layout),
            let map = await hostLocale?.keyMap(of: layout, keyboardType: state.keyboardType)
        else { return nil }
        return keystrokes.map { keystroke in
            var mapped = keystroke
            mapped.key =
                map.shortcutKey(for: keystroke.key, command: keystroke.modifiers.contains(.command)) ?? keystroke.key
            return mapped
        }
    }
}

extension GuestTyping {
    var layout: TypingLayout? {
        switch self {
        case .windows(let layout): .windows(layout.layout)
        case .macOS(let mac): mac.map.map { .macOS($0.layout) }
        case .linux: nil
        }
    }
}
