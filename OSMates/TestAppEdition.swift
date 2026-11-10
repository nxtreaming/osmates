#if DEBUG
    import Foundation
    import OSMatesApplication
    import OSMatesDomain

    // The UI tests' edition: a Debug app whose default TestAppEdition names a JSON Entitlement reads that file at each
    // refresh in place of osmatesd's edition. osmatesd's own TestEdition is in com.osmates.OSMates.Daemon's defaults.
    struct TestAppEdition: EditionSource {
        static let defaultKey = "TestAppEdition"

        let file: URL

        static func named() -> TestAppEdition? {
            UserDefaults.standard.string(forKey: defaultKey).map { TestAppEdition(file: URL(filePath: $0)) }
        }

        func entitlement() throws -> Entitlement {
            try JSONDecoder().decode(Entitlement.self, from: Data(contentsOf: file))
        }
    }
#endif
