#if DEBUG
    import Foundation

    // AgentAppsUITests' home for the clients' files: the registrar reads and writes there and looks for `claude` only in
    // its .local/bin, so no test touches the person's own files (ADR-0107 point 2).
    enum AgentsTestHome {
        static let key = "TestClientHome"

        static var folder: URL? {
            UserDefaults.standard.string(forKey: key).map { URL(filePath: $0, directoryHint: .isDirectory) }
        }
    }
#endif
