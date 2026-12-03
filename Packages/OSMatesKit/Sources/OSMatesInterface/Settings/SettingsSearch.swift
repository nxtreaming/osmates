import Foundation

// The sidebar's results: each pane with what it holds that the query finds, in sidebar order (ADR-0217).
public struct SettingsResults<Entry: SettingsIndexEntry>: Hashable, Sendable {
    public let pane: Entry.Pane
    public let items: [Entry]
}

public struct SettingsSearch<Entry: SettingsIndexEntry>: Sendable {
    // In index order: every entry of the app's Settings, or those a machine shows in its own (ADR-0219).
    public var entries: [Entry]
    // Names only known at run time, such as the agent apps `osmates mcp install` knows.
    public var extraWords: [Entry: [String]]
    public var locale: Locale

    public init(entries: [Entry], extraWords: [Entry: [String]] = [:], locale: Locale = .current) {
        self.entries = entries
        self.extraWords = extraWords
        self.locale = locale
    }

    // Each word of the query begins a word of the item's title, its keywords or its pane's title, so a pane's name lists
    // everything the pane holds.
    public func results(for query: String) -> [SettingsResults<Entry>] {
        let words = Self.words(query)
        guard !words.isEmpty else { return [] }
        let found = entries.filter { item in
            let own = itemWords(item)
            let pane = Self.words(item.pane.title)
            return words.allSatisfy { begins($0, any: own) || begins($0, any: pane) }
        }
        return Entry.Pane.allCases.compactMap { pane in
            let items = found.filter { $0.pane == pane }
            return items.isEmpty ? nil : SettingsResults(pane: pane, items: items)
        }
    }

    func itemWords(_ item: Entry) -> [String] {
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

extension SettingsSearch where Entry == SettingsItem {
    public init(extraWords: [SettingsItem: [String]] = [:], locale: Locale = .current) {
        self.init(entries: Array(SettingsItem.allCases), extraWords: extraWords, locale: locale)
    }
}
