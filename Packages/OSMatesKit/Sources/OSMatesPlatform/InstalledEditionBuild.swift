import Foundation
import OSMatesDomain

extension EditionBuild {
    // The app osmatesd runs from, as its Info.plist says; `version`, osmatesd's own, stands in for an unreadable one
    // (ADR-0164 point 5).
    public static func installed(at app: URL, version: String) -> EditionBuild {
        let bundle = Bundle(url: app)
        return EditionBuild(
            version: bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? version,
            channel: bundle?.object(forInfoDictionaryKey: "OSMatesReleaseChannel") as? String,
            releaseDate: bundle?.object(forInfoDictionaryKey: "OSMatesReleaseDate") as? String)
    }
}
