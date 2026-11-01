import Foundation

// What a new machine's languages, region, keyboards and time zone start from: the person's Mac (ADR-0115, ADR-0125).
public struct HostLocale: Codable, Hashable, Sendable {
    // An IANA zone, such as Asia/Ho_Chi_Minh.
    public var timeZone: String
    public var language: String?
    public var script: String?
    public var region: String?
    // The enabled Apple keyboard layouts, the most recently used ASCII-capable one first, then the others in the
    // system's order.
    public var keyboards: [HostKeyboardLayout]
    // BCP 47 tags in the person's order, such as en-VN.
    public var preferredLanguages: [String]

    public init(
        timeZone: String, language: String?, script: String? = nil, region: String?, keyboards: [HostKeyboardLayout],
        preferredLanguages: [String] = []
    ) {
        self.timeZone = timeZone
        self.language = language
        self.script = script
        self.region = region
        self.keyboards = keyboards
        self.preferredLanguages = preferredLanguages
    }

    // A Mac with no locale of its own: UTC, no language, region or layout, for checks the Mac's values cannot fail.
    public static let anywhere = HostLocale(timeZone: "Etc/UTC", language: nil, region: nil, keyboards: [])
}

public struct HostKeyboardLayout: Codable, Hashable, Sendable {
    // Text Input Sources' identifier, such as com.apple.keylayout.ABC.
    public var id: String
    public var languages: [String]
    public var isASCIICapable: Bool
    // The Mac's localized name, such as "ABC".
    public var name: String?

    public init(id: String, languages: [String], isASCIICapable: Bool, name: String? = nil) {
        self.id = id
        self.languages = languages
        self.isASCIICapable = isASCIICapable
        self.name = name
    }

    public static let applePrefix = "com.apple.keylayout."
    public static let abc = HostKeyboardLayout(
        id: "com.apple.keylayout.ABC", languages: ["en"], isASCIICapable: true, name: "ABC")
    public static let maximumCount = 8

    // A layout macOS ships, which a new guest has too; input methods and the person's own layouts are not.
    public var isApple: Bool {
        id.hasPrefix(Self.applePrefix) && id.count > Self.applePrefix.count
    }

    // The most recently used ASCII-capable layout first, the others after it in the order given, without repeats.
    public static func ordered(_ layouts: [HostKeyboardLayout], current: String?) -> [HostKeyboardLayout] {
        var seen = Set<String>()
        let unique = layouts.filter { seen.insert($0.id).inserted }
        guard let current, let first = unique.first(where: { $0.id == current }) else { return unique }
        return [first] + unique.filter { $0.id != current }
    }

    // The Mac's enabled layouts a new machine takes: Apple's, ordered, at most 8, and ABC when none is left.
    public static func forNewMachines(_ enabled: [HostKeyboardLayout], current: String?) -> [HostKeyboardLayout] {
        let kept = ordered(enabled.filter(\.isApple), current: current).prefix(maximumCount)
        return kept.isEmpty ? [abc] : Array(kept)
    }
}
