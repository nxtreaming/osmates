import Carbon.HIToolbox
import Foundation
import OSMatesApplication
import OSMatesDomain

// The person's zone, locale and keyboard layouts, and the Mac's copies of Apple's layouts. Text Input Sources and
// UCKeyTranslate run on the main actor, as the header asks of UI apps, which osmatesd's dispatchMain serves too; the
// zone is read again each time (ADR-0115, ADR-0125).
public struct SystemHostLocale: HostLocaleSource {
    public init() {}

    public func current() async -> HostLocale {
        await MainActor.run {
            NSTimeZone.resetSystemTimeZone()
            let locale = Locale.autoupdatingCurrent
            return HostLocale(
                timeZone: TimeZone.current.identifier, language: locale.language.languageCode?.identifier,
                script: locale.language.script?.identifier, region: locale.region?.identifier,
                keyboards: Self.enabledLayouts(), preferredLanguages: Locale.preferredLanguages)
        }
    }

    public func installedKeyboardLayouts() async -> [HostKeyboardLayout] {
        await MainActor.run { Cache.installed() }
    }

    public func keyMap(of layout: String, keyboardType: Int?) async -> MacKeyMap? {
        await MainActor.run { Cache.keyMap(of: layout, keyboardType: keyboardType) }
    }

    // The enabled Apple layouts, the most recently used ASCII-capable one first.
    @MainActor private static func enabledLayouts() -> [HostKeyboardLayout] {
        let current = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
        return HostKeyboardLayout.forNewMachines(
            sources(includingInstalled: false).compactMap(layout), current: current.flatMap(layout)?.id)
    }

    @MainActor static func sources(includingInstalled: Bool, id: String? = nil) -> [TISInputSource] {
        var filter: [String: Any] = [kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String]
        if let id {
            filter[kTISPropertyInputSourceID as String] = id
        }
        return TISCreateInputSourceList(filter as CFDictionary, includingInstalled)?.takeRetainedValue()
            as? [TISInputSource] ?? []
    }

    @MainActor static func layout(_ source: TISInputSource) -> HostKeyboardLayout? {
        guard let id: String = property(source, kTISPropertyInputSourceID) else { return nil }
        let languages: [String] = property(source, kTISPropertyInputSourceLanguages) ?? []
        let ascii: CFBoolean? = property(source, kTISPropertyInputSourceIsASCIICapable)
        return HostKeyboardLayout(
            id: id, languages: languages, isASCIICapable: ascii == kCFBooleanTrue,
            name: property(source, kTISPropertyLocalizedName))
    }

    @MainActor private static func property<Value>(_ source: TISInputSource, _ key: CFString) -> Value? {
        guard let pointer = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue() as? Value
    }

    // The installed list is read once per process. A guest names the layout and keyboard type, so only Apple's
    // installed layouts are read and the last few maps kept: whatever it names, the cache stays this small.
    @MainActor enum Cache {
        static let maximumMaps = 8
        static var installedLayouts: [HostKeyboardLayout]?
        // The most recently used last.
        static var maps: [(key: String, map: MacKeyMap)] = []

        static func installed() -> [HostKeyboardLayout] {
            if let installedLayouts { return installedLayouts }
            let read = sources(includingInstalled: true).compactMap(layout).filter(\.isApple)
            installedLayouts = read
            return read
        }

        static func keyMap(of id: String, keyboardType: Int?) -> MacKeyMap? {
            guard installed().contains(where: { $0.id == id }) else { return nil }
            let type = keyboardType ?? Int(LMGetKbdType())
            let key = "\(id) \(type)"
            if let index = maps.firstIndex(where: { $0.key == key }) {
                let used = maps.remove(at: index)
                maps.append(used)
                return used.map
            }
            guard let map = read(id, keyboardType: type) else { return nil }
            maps.append((key, map))
            if maps.count > maximumMaps {
                maps.removeFirst()
            }
            return map
        }

        private static func read(_ id: String, keyboardType: Int) -> MacKeyMap? {
            guard let source = sources(includingInstalled: true, id: id).first,
                let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
            else { return nil }
            let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
            guard let bytes = CFDataGetBytePtr(data) else { return nil }
            let uchr = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            var entries: [MacKeyMap.Entry] = []
            for code in MacKeyMap.typingCodes {
                for layer in MacKeyMap.Layer.allCases {
                    if let output = translate(uchr, code: code, layer: layer, keyboardType: keyboardType) {
                        entries.append(MacKeyMap.Entry(code: code, layer: layer, text: output.text, dead: output.dead))
                    }
                }
            }
            return MacKeyMap(
                layout: id, kind: MacKeyEvent.kind(ofKeyboardType: Int64(keyboardType)), entries: entries)
        }

        // A dead key gives its spacing form with Space after it, as a person types it.
        private static func translate(
            _ uchr: UnsafePointer<UCKeyboardLayout>, code: UInt16, layer: MacKeyMap.Layer, keyboardType: Int
        ) -> (text: String, dead: Bool)? {
            var deadState: UInt32 = 0
            guard
                let text = characters(uchr, code: code, modifiers: modifiers(of: layer), type: keyboardType, &deadState)
            else { return nil }
            if text.isEmpty, deadState != 0 {
                guard
                    let spacing = characters(uchr, code: MacKeyMap.space, modifiers: 0, type: keyboardType, &deadState),
                    spacing.count == 1
                else { return nil }
                return (spacing, true)
            }
            guard text.count == 1, let scalar = text.unicodeScalars.first,
                scalar.properties.generalCategory != .control
            else { return nil }
            return (text, false)
        }

        private static func characters(
            _ uchr: UnsafePointer<UCKeyboardLayout>, code: UInt16, modifiers: UInt32, type: Int,
            _ deadState: inout UInt32
        ) -> String? {
            var length = 0
            var units = [UniChar](repeating: 0, count: 8)
            let status = UCKeyTranslate(
                uchr, code, UInt16(kUCKeyActionDown), modifiers, UInt32(clamping: type), 0, &deadState, units.count,
                &length, &units)
            guard status == noErr else { return nil }
            return String(utf16CodeUnits: units, count: length)
        }

        // UCKeyTranslate takes the modifier bits of an event record shifted right by 8.
        private static func modifiers(of layer: MacKeyMap.Layer) -> UInt32 {
            let bits =
                switch layer {
                case .plain: 0
                case .shift: shiftKey
                case .option: optionKey
                case .shiftOption: shiftKey | optionKey
                case .command: cmdKey
                }
            return UInt32(bits >> 8) & 0xFF
        }
    }
}
