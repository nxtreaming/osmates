import OSMatesApplication
import OSMatesDomain
import Synchronization

// The Mac this repository is made on: en-VN and vi-VN, en_VN in Asia/Ho_Chi_Minh, with the ABC layout alone, and the
// key maps recorded from it (ADR-0125).
public final class FakeHostLocale: HostLocaleSource {
    public static let vietnam = HostLocale(
        timeZone: "Asia/Ho_Chi_Minh", language: "en", region: "VN", keyboards: [HostKeyboardLayout.abc],
        preferredLanguages: ["en-VN", "vi-VN"])

    // What the suite's base sets, resolved: each value other than this Mac's (ADR-0125).
    public static let london = MacOSLocale(
        languages: ["en-US", "en-GB"], region: "GB", timeZone: "Europe/London",
        keyboardLayouts: ["com.apple.keylayout.Dvorak"], systemLanguage: "en")

    private struct State {
        var locale: HostLocale
        var installed: [HostKeyboardLayout]
        var maps: [MacKeyMap]
        var asked: [String] = []
    }

    private let state: Mutex<State>

    public init(
        _ locale: HostLocale = vietnam, installed: [HostKeyboardLayout] = MacKeyMapSamples.layouts,
        maps: [MacKeyMap] = MacKeyMapSamples.all
    ) {
        state = Mutex(State(locale: locale, installed: installed, maps: maps))
    }

    public func set(_ locale: HostLocale) {
        state.withLock { $0.locale = locale }
    }

    // The layouts whose key maps were asked for, in order.
    public var askedMaps: [String] {
        state.withLock { $0.asked }
    }

    public func current() async -> HostLocale {
        state.withLock { $0.locale }
    }

    public func installedKeyboardLayouts() async -> [HostKeyboardLayout] {
        state.withLock { $0.installed }
    }

    // German's ISO table for an ISO keyboard type; the ANSI tables otherwise.
    public func keyMap(of layout: String, keyboardType: Int?) async -> MacKeyMap? {
        state.withLock { state in
            state.asked.append(layout)
            if keyboardType == MacKeyMapSamples.iso, layout == MacKeyMapSamples.germanISO.layout {
                return MacKeyMapSamples.germanISO
            }
            return state.maps.first { $0.layout == layout }
        }
    }
}
