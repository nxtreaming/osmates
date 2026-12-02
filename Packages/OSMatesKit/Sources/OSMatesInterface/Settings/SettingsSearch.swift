import Foundation

// The sidebar's results: each pane with what it holds that the query finds, in sidebar order (ADR-0217).
public struct SettingsResults: Hashable, Sendable {
    public let pane: SettingsPane
    public let items: [SettingsItem]
}

public struct SettingsSearch: Sendable {
    // Names only known at run time, such as the agent apps `osmates mcp install` knows.
    public var extraWords: [SettingsItem: [String]]
    public var locale: Locale

    public init(extraWords: [SettingsItem: [String]] = [:], locale: Locale = .current) {
        self.extraWords = extraWords
        self.locale = locale
    }

    // Each word of the query begins a word of the item's title, its keywords or its pane's title. A query that names a
    // pane lists the pane's sections, its outline, beside the items found by their own words.
    public func results(for query: String) -> [SettingsResults] {
        let words = Self.words(query)
        guard !words.isEmpty else { return [] }
        let found = SettingsItem.allCases.filter { item in
            let own = itemWords(item)
            let pane = Self.words(item.pane.title)
            if words.allSatisfy({ begins($0, any: pane) }) {
                return item.kind == .section || words.allSatisfy { begins($0, any: own) }
            }
            return words.allSatisfy { begins($0, any: own) || begins($0, any: pane) }
        }
        return SettingsPane.allCases.compactMap { pane in
            let items = found.filter { $0.pane == pane }
            return items.isEmpty ? nil : SettingsResults(pane: pane, items: items)
        }
    }

    func itemWords(_ item: SettingsItem) -> [String] {
        let texts =
            [String(localized: item.title)] + item.keywords.map { String(localized: $0) }
            + (extraWords[item] ?? [])
        return texts.flatMap(Self.words)
    }

    private func begins(_ word: String, any words: [String]) -> Bool {
        words.contains {
            $0.range(of: word, options: [.anchored, .caseInsensitive, .diacriticInsensitive], locale: locale) != nil
        }
    }

    static func words(_ text: String) -> [String] {
        var words: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .byWords) { word, _, _, _ in
            if let word {
                words.append(word)
            }
        }
        return words
    }
}
