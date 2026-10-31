import Carbon.HIToolbox
import Foundation
import OSMatesApplication
import OSMatesDomain

// The person's zone, locale and keyboard layouts, as osmatesd, their LaunchAgent, reads them: Text Input Sources on
// one serial queue, which it asks of a process without an event loop, and the zone read again each time (ADR-0115).
public struct SystemHostLocale: HostLocaleSource {
    private static let queue = DispatchQueue(label: "com.osmates.host-locale")

    public init() {}

    public func current() async -> HostLocale {
        await withCheckedContinuation { continuation in
            Self.queue.async {
                NSTimeZone.resetSystemTimeZone()
                let locale = Locale.autoupdatingCurrent
                continuation.resume(
                    returning: HostLocale(
                        timeZone: TimeZone.current.identifier, language: locale.language.languageCode?.identifier,
                        script: locale.language.script?.identifier, region: locale.region?.identifier,
                        keyboards: Self.keyboards()))
            }
        }
    }

    // The enabled keyboard layouts, the most recently used ASCII-capable one first.
    private static func keyboards() -> [HostKeyboardLayout] {
        let filter = [kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else {
            return []
        }
        let layouts = list.compactMap(layout)
        let current = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
        return HostKeyboardLayout.ordered(layouts, current: current.flatMap(layout)?.id)
    }

    private static func layout(_ source: TISInputSource) -> HostKeyboardLayout? {
        guard let id: String = property(source, kTISPropertyInputSourceID) else { return nil }
        let languages: [String] = property(source, kTISPropertyInputSourceLanguages) ?? []
        let ascii: CFBoolean? = property(source, kTISPropertyInputSourceIsASCIICapable)
        return HostKeyboardLayout(id: id, languages: languages, isASCIICapable: ascii == kCFBooleanTrue)
    }

    private static func property<Value>(_ source: TISInputSource, _ key: CFString) -> Value? {
        guard let pointer = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue() as? Value
    }
}
