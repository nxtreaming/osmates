import Foundation
import OSMatesApplication
import OSMatesDomain

// The person's image repositories as osmatesd keeps them, for a test.
public final class FakeImageRepositorySettings: ImageRepositorySettings {
    private let state: Locked<[RegistryReference]>

    public init(_ repositories: [RegistryReference] = []) {
        state = Locked(repositories)
    }

    public func repositories() -> [RegistryReference] {
        state.value
    }

    public func setRepositories(_ repositories: [RegistryReference]) {
        state.withLock { $0 = repositories }
    }
}
