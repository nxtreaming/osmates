import Foundation

// What a new Windows machine's region, keyboards and time zone start from: the person's Mac (ADR-0115).
public struct HostLocale: Codable, Hashable, Sendable {
    // An IANA zone, such as Asia/Ho_Chi_Minh.
    public var timeZone: String
    public var language: String?
    public var script: String?
    public var region: String?
    // The enabled keyboard layouts, the most recently used ASCII-capable one first, then the others in the system's
    // order.
    public var keyboards: [HostKeyboardLayout]

    public init(
        timeZone: String, language: String?, script: String? = nil, region: String?, keyboards: [HostKeyboardLayout]
    ) {
        self.timeZone = timeZone
        self.language = language
        self.script = script
        self.region = region
        self.keyboards = keyboards
    }
}

public struct HostKeyboardLayout: Codable, Hashable, Sendable {
    // Text Input Sources' identifier, such as com.apple.keylayout.ABC.
    public var id: String
    public var languages: [String]
    public var isASCIICapable: Bool

    public init(id: String, languages: [String], isASCIICapable: Bool) {
        self.id = id
        self.languages = languages
        self.isASCIICapable = isASCIICapable
    }

    // The most recently used ASCII-capable layout first, the others after it in the order given, without repeats.
    public static func ordered(_ layouts: [HostKeyboardLayout], current: String?) -> [HostKeyboardLayout] {
        var seen = Set<String>()
        let unique = layouts.filter { seen.insert($0.id).inserted }
        guard let current, let first = unique.first(where: { $0.id == current }) else { return unique }
        return [first] + unique.filter { $0.id != current }
    }
}
