import Foundation
import OSMatesDomain

extension Bundle {
    public var releaseVersion: String {
        object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    // `make release CHANNEL=beta` writes the channel into the app's and the worker's Info.plist.
    public var releaseStage: ReleaseStage {
        ReleaseStage(version: releaseVersion, channel: object(forInfoDictionaryKey: "OSMatesReleaseChannel") as? String)
    }
}
