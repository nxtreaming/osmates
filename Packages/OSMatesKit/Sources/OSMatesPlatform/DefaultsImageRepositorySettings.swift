import Foundation
import OSMatesApplication
import OSMatesDomain

// The person's image repositories in osmatesd's own defaults, as their names: one that no longer parses is left out
// (ADR-0197).
extension DefaultsLibrarySettings: ImageRepositorySettings {
    public static let imageRepositoriesKey = "ImageRepositories"

    public func repositories() -> [RegistryReference] {
        (defaults?.stringArray(forKey: Self.imageRepositoriesKey) ?? []).compactMap { name in
            try? ImageRepository.parse(name).get()
        }
    }

    public func setRepositories(_ repositories: [RegistryReference]) {
        if repositories.isEmpty {
            defaults?.removeObject(forKey: Self.imageRepositoriesKey)
        } else {
            defaults?.set(repositories.map(\.description), forKey: Self.imageRepositoriesKey)
        }
    }
}
