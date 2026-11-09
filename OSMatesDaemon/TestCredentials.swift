#if DEBUG
    import Foundation
    import OSMatesApplication
    import OSMatesCredentialProxy
    import OSMatesDomain
    import Security
    import Synchronization

    // A Debug osmatesd the guest checks run keeps credentials and the authority's key in memory, with the authority's
    // files in a temporary folder, so that nothing they add or grant reaches the login keychain (ADR-0160).
    enum TestCredentials {
        static let defaultKey = "TestCredentialsInMemory"
        static let folder = FileManager.default.temporaryDirectory.appending(
            path: "OSMates-test-credentials", directoryHint: .isDirectory)
    }

    final class TestCredentialStore: CredentialStore {
        private struct NoValue: Error {}

        private let items = Mutex<[CredentialID: (definition: CredentialDefinition, value: Data)]>([:])

        func definitions() async throws -> [CredentialDefinition] {
            items.withLock { $0.values.map(\.definition) }
        }

        func save(_ definition: CredentialDefinition, value: Data?) async throws {
            try items.withLock { items in
                guard let value = value ?? items[definition.id]?.value else { throw NoValue() }
                items[definition.id] = (definition, value)
            }
        }

        func value(of credential: CredentialID) async throws -> Data? {
            items.withLock { $0[credential]?.value }
        }

        func remove(_ credential: CredentialID) async throws {
            _ = items.withLock { $0.removeValue(forKey: credential) }
        }
    }

    struct TestAuthorityKey: AuthorityKeySource {
        private let made = Result { try MemoryAuthorityKey() }

        func key() throws -> SecKey {
            try made.get().key()
        }
    }
#endif
