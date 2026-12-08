import Foundation
import Testing

// make lint reads only literals in code: an escape such as \u{2014} or a word only in the catalog gets past it.
@Suite struct CatalogWordsTests {
    static let catalog = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../Sources/OSMatesInterface/Resources/Localizable.xcstrings").standardizedFileURL

    // The values of a string's localizations and of their plural and device variations.
    static func values(_ object: Any) -> [String] {
        guard let dictionary = object as? [String: Any] else { return [] }
        let own = ((dictionary["stringUnit"] as? [String: Any])?["value"] as? String).map { [$0] } ?? []
        return own + dictionary.filter { $0.key != "stringUnit" }.values.flatMap(values)
    }

    @Test func noWordHasADashOrAMiddleDot() throws {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.catalog))
        let strings = try #require((object as? [String: Any])?["strings"] as? [String: Any])
        let words = Array(strings.keys) + strings.values.flatMap(Self.values)
        #expect(words.count > strings.count, "the catalog's values were read")
        for word in words {
            #expect(!word.contains("\u{2014}") && !word.contains("\u{00B7}"), "\(word)")
        }
    }
}
