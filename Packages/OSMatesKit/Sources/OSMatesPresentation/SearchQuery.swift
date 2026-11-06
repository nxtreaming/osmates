import Foundation

// What a person types in a search field: its words, each of which must be in one of the fields the list names, compared
// as Finder compares them, without regard to case or diacritics.
public struct SearchQuery: Hashable, Sendable {
    public let words: [String]

    public init(_ text: String) {
        words = text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    public var isEmpty: Bool {
        words.isEmpty
    }

    // A field that is nil is one the row does not show.
    public func matches(_ fields: [String?]) -> Bool {
        let shown = fields.compactMap { $0 }
        return words.allSatisfy { word in shown.contains { $0.localizedStandardContains(word) } }
    }
}
