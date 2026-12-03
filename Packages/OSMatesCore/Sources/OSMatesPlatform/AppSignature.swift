import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Security

// The build of the OSMates.app a process runs from, and whether an update replaced it (ADR-0093 points 1 and 2).
// Security follows a moved bundle to the running code, so only the launch path and the code's own path tell.
public struct AppSignature: InstalledApp {
    public static let engineRevisionKey = "OSMatesEngineRevision"
    // Sparkle's legacy install has a moment with no bundle at the path.
    static let readAttempts = 3
    static let readPause = Duration.seconds(1)

    public let launchPath: URL
    public let own: OwnBuild

    public init(launchPath: URL) {
        self.launchPath = launchPath
        own = Self.ownBuild(launchedFrom: launchPath)
    }

    // osmatesd and osmates are OSMates.app/Contents/Helpers/<executable>, links resolved.
    public static func launchPath(executable: URL) -> URL {
        executable.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // The worker is OSMates.app/Contents/Helpers/OSMatesWorker.app.
    public static func launchPath(workerBundle: URL) -> URL {
        workerBundle.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    // The app at the path, then this process's code under it and valid, then the app again: a swap between the reads
    // makes the process replaced from its start.
    public static func ownBuild(launchedFrom path: URL) -> OwnBuild {
        guard let first = build(ofApp: path), isOwnCode(under: path), let second = build(ofApp: path), first == second
        else { return .replaced }
        return .build(first)
    }

    public func isReplaced() async -> Bool {
        guard case .build(let build) = own else { return true }
        for attempt in 1...Self.readAttempts {
            if let onDisk = Self.build(ofApp: launchPath) {
                return onDisk != build || !Self.isOwnCode(under: launchPath)
            }
            if attempt < Self.readAttempts {
                try? await Task.sleep(for: Self.readPause)
            }
        }
        return true
    }

    public func onDisk() -> AppBuild? {
        Self.build(ofApp: launchPath)
    }

    // A mounted disk image or a translocated app (ADR-0083).
    public var isOnReadOnlyVolume: Bool {
        (try? launchPath.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
    }

    public var location: AppLocation {
        AppLocation(path: launchPath.path(percentEncoded: false), isOnReadOnlyVolume: isOnReadOnlyVolume)
    }

    // From the signed Info.plist, so that the version and the engine revision are the signature's; an app without a
    // signature is the build `unsigned`.
    public static func build(ofApp url: URL) -> AppBuild? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation))
        guard SecCodeCopySigningInformation(code, flags, &information) == errSecSuccess,
            let info = information as? [String: Any]
        else { return nil }
        guard let unique = info[kSecCodeInfoUnique as String] as? Data else {
            return unsignedBuild(of: url)
        }
        let plist = (info[kSecCodeInfoPList as String] as? [String: Any]) ?? [:]
        return AppBuild(
            version: plist["CFBundleShortVersionString"] as? String ?? "unknown",
            signature: unique.hexText,
            engine: plist[engineRevisionKey] as? String)
    }

    // What the app's signature claims in com.apple.developer.associated-domains, which macOS holds to its profile at
    // launch; none for a build without the claim.
    public static func associatedDomains(ofApp url: URL) -> [String] {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return [] }
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: UInt32(kSecCSRequirementInformation))
        guard SecCodeCopySigningInformation(code, flags, &information) == errSecSuccess,
            let info = information as? [String: Any],
            let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        else { return [] }
        return entitlements["com.apple.developer.associated-domains"] as? [String] ?? []
    }

    private static func unsignedBuild(of url: URL) -> AppBuild? {
        let file = url.appending(path: "Contents/Info.plist")
        guard let data = try? Data(contentsOf: file),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return .unsigned(
            version: plist["CFBundleShortVersionString"] as? String ?? "unknown",
            engine: plist[engineRevisionKey] as? String)
    }

    // This process's code is in the app at `path` and still valid: after a swap it is in the folder the old bundle
    // moved to, and after a removal it cannot be read.
    static func isOwnCode(under path: URL) -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        return isValid(code, under: path)
    }

    private static func isValid(_ code: SecCode, under path: URL) -> Bool {
        var staticCode: SecStaticCode?
        var location: CFURL?
        // Code without a signature has no seal to check, as in a build made without signing.
        let validity = SecCodeCheckValidity(code, [], nil)
        guard validity == errSecSuccess || validity == errSecCSUnsigned,
            SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
            SecCodeCopyPath(staticCode, [], &location) == errSecSuccess, let location = location as URL?
        else { return false }
        let folder = path.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        let own = location.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        return own.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }
}
