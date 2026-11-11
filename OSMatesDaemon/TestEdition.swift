#if DEBUG
    import Foundation
    import OSMatesApplication
    import OSMatesDomain

    // A Debug osmatesd whose default TestEdition names a JSON Entitlement at its launch takes that file as its source,
    // read at each check, so tests run Free, Pro or a lapse without an account; a build before 1.0.0 without the
    // private package runs everything otherwise (ADR-0164).
    struct TestEdition: EditionSource {
        static let defaultKey = "TestEdition"

        let file: URL

        static func named() -> TestEdition? {
            UserDefaults.standard.string(forKey: defaultKey).map { TestEdition(file: URL(filePath: $0)) }
        }

        func entitlement() throws -> Entitlement {
            try JSONDecoder().decode(Entitlement.self, from: Data(contentsOf: file))
        }
    }
#endif
