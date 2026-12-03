import Foundation
import OSMatesApplication
import OSMatesDomain
import Security

// Xcode's designated requirement, checked without hashing its resources, which takes minutes for the whole bundle
// that the guest gets (ADR-0179).
public struct SystemHostXcode: HostXcode {
    static let requirement = #"identifier "com.apple.dt.Xcode" and anchor apple"#

    public init() {}

    public func xcode(at path: String) async throws -> XcodeApp {
        let app = URL(filePath: path, directoryHint: .isDirectory)
        let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: contents.appending(path: "Info.plist").path(percentEncoded: false))
        else {
            throw MachineRequestProblem.Reason.xcodeMissing(path)
        }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: UInt32(kSecCSDoNotValidateResources))
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
            SecRequirementCreateWithString(Self.requirement as CFString, [], &requirement) == errSecSuccess,
            SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
        else {
            throw MachineRequestProblem.Reason.xcodeNotApple(path)
        }
        guard let data = try? Data(contentsOf: contents.appending(path: "version.plist")),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let version = plist["CFBundleShortVersionString"] as? String,
            let build = plist["ProductBuildVersion"] as? String
        else {
            throw MachineRequestProblem.Reason.xcodeNotApple(path)
        }
        return XcodeApp(path: path, version: version, build: build)
    }
}
