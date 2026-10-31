#if DEBUG
    import Foundation

    // The UI tests' home, so that no test touches the person's agents' files, link or PATH lines (ADR-0107, ADR-0127).
    enum TestClientHome {
        static let key = "TestClientHome"

        static var folder: URL? {
            UserDefaults.standard.string(forKey: key).map { URL(filePath: $0, directoryHint: .isDirectory) }
        }
    }
#endif
