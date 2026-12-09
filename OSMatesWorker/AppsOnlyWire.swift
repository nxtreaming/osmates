import AppKit
import OSMatesDomain
import OSMatesPlatform
import OSMatesPresentation
import OSMatesSeamlessWire

// What a host of app windows says, as AppsOnlyState takes it, and what the state decides, as the wire carries it
// (ADR-0249 points 9 and 11).
enum AppsOnlyWire {
    static func spec(_ spec: AppWindowSpec) -> HostWindowSpec {
        HostWindowSpec(
            id: spec.id, title: spec.title, frame: rect(spec.frame), content: rect(spec.content),
            crop: WirePixelRect(x: spec.crop.x, y: spec.crop.y, width: spec.crop.width, height: spec.crop.height),
            cornerRadius: min(max(spec.cornerRadius, 0), WireLimits.cornerRadius), canBecomeKey: spec.canBecomeKey,
            ignoresInput: spec.ignoresInput, minimized: spec.minimized, ownedBy: spec.ownedBy, order: spec.order,
            front: spec.front, listed: spec.listed)
    }

    static func rect(_ rect: MacRect) -> WireRect {
        WireRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    static func report(_ state: HostWindowState) -> AppWindowReport {
        AppWindowReport(
            id: state.id, windowNumber: state.windowNumber, isKey: state.isKey, isMain: state.isMain,
            isMiniaturized: state.isMiniaturized, isVisible: state.isVisible,
            frame: state.frame.map { MacRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) })
    }

    static func action(_ action: WireWindowAction) -> AppsOnlyState.WindowAction {
        switch action {
        case .minimize: .minimize
        case .restore: .restore
        case .close: .close
        case .focus: .focus
        }
    }

    // A scroll's phase is its gesture's, or its momentum's after the fingers left.
    static func pointer(_ pointer: WirePointer) -> AppsOnlyState.PointerEvent {
        let phase = NSEvent.Phase(rawValue: pointer.phase)
        let kind: AppsOnlyState.PointerEvent.Kind =
            switch pointer.kind {
            case .move: .move
            case .down: .down
            case .up: .up
            case .drag: .drag
            case .scroll: .scroll
            case .magnify: .magnify
            }
        return AppsOnlyState.PointerEvent(
            kind: kind, button: pointer.button, location: MacPoint(x: pointer.x, y: pointer.y),
            deltaX: pointer.deltaX, deltaY: pointer.deltaY, isPrecise: pointer.precise,
            begins: phase.contains(.began) || phase.contains(.mayBegin),
            ends: phase.contains(.ended) || phase.contains(.cancelled), window: pointer.window)
    }

    // A host's key as the machine window's capture reads an AppKit event: the key by its place on the keyboard it came
    // from, and the modifiers the Mac had down (ADR-0054); nil for a key its menus took that no Key names.
    static func key(_ key: WireKey) -> (event: KeyRouter<UInt64>.Event, macModifiers: Set<Key>)? {
        let flags = NSEvent.ModifierFlags(rawValue: key.modifiers)
        let modifiers = MacKeyEvent.modifierKeys(of: flags)
        let named = MacKeyCodes.key(for: key.keyCode, kind: MacKeyEvent.kind(ofKeyboardType: Int64(key.keyboardType)))
        if key.menusTook {
            return named.map { (.menusTook($0), modifiers) }
        }
        guard let named else { return (.unnamed, modifiers) }
        switch key.kind {
        case .down:
            return (.keyDown(named, isRepeat: key.isRepeat, characters: key.characters), modifiers)
        case .up:
            return (.keyUp(named), modifiers)
        case .flags:
            guard named.modifier != nil || named == .capsLock else { return (.unnamed, modifiers) }
            return (.modifier(named, isDown: isDown(named, keyCode: key.keyCode, flags: flags)), modifiers)
        }
    }

    // As MacKeyEvent tells a flags change's key: by its side when the flags say, else by its kind.
    static func isDown(_ key: Key, keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        if keyCode == MacKeyCodes.capsLock {
            return flags.contains(.capsLock)
        }
        guard let modifier = key.modifier else { return false }
        if let device = MacKeyCodes.deviceFlag(of: key), flags.rawValue & deviceFlags != 0 {
            return flags.rawValue & device != 0
        }
        let flag: NSEvent.ModifierFlags =
            switch modifier {
            case .shift: .shift
            case .control: .control
            case .option: .option
            case .command: .command
            }
        return flags.contains(flag)
    }

    private static let deviceFlags = Key.allCases.compactMap(MacKeyCodes.deviceFlag(of:)).reduce(0, |)
}
