import Foundation
import OSMatesDomain

extension AppFacts {
    // The app at `app`, which the app and the command line inside it read alike (ADR-0100 point 8).
    public static func installed(at app: URL, build: AppBuild?) -> AppFacts {
        let bundle = app.resolvingSymlinksInPath().standardizedFileURL
        var path = bundle.path(percentEncoded: false)
        if path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        let manifest = try? GuestAgentPackages.manifest(in: bundle.appending(path: "Contents/Resources"))
        return AppFacts(
            build: build, path: path,
            channel: Bundle(url: bundle)?.object(forInfoDictionaryKey: "OSMatesReleaseChannel") as? String,
            agents: manifest?.agents ?? [])
    }
}
