import Foundation
import OSMatesApplication

// A client opens the installation file a person names, and osmatesd reads it through the descriptor alone, so that
// neither osmatesd nor a worker reads the person's folders by path (ADR-0047).
public enum HandedFiles {
    public static func open(_ url: URL) throws -> HandedFile {
        HandedFile(handle: try FileHandle(forReadingFrom: url), name: url.lastPathComponent)
    }

    // The file a dropped or opened URL names: a Finder alias and a symlink are followed, as the open panel does
    // (ADR-0122).
    public static func resolved(_ url: URL) -> URL {
        let target = (try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting])) ?? url
        return target.resolvingSymlinksInPath()
    }
}
