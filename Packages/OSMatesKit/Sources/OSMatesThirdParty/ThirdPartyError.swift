import Foundation

public enum ThirdPartyError: Error, Equatable, CustomStringConvertible {
    case invalidManifest(String, String)
    case missingManifest(String)
    case unknownUsage(String, String)
    case malformedLicense(String, String)
    case missingLicenseFile(String)
    case licenseOutsidePolicy(package: String, expression: String, relationship: String)
    case licenseWithoutText(package: String, license: String)
    case missingNotice(String)
    case missingVersion(String)
    case missingInput(String)

    public var description: String {
        switch self {
        case .invalidManifest(let component, let reason):
            "ThirdParty/\(component)/component.json is not valid: \(reason)"
        case .missingManifest(let component):
            "ThirdParty/\(component) has no component.json."
        case .unknownUsage(let component, let usage):
            "ThirdParty/\(component)/component.json names an unknown usage, \(usage)."
        case .malformedLicense(let expression, let reason):
            "'\(expression)' is not an SPDX license expression: \(reason)."
        case .missingLicenseFile(let crate):
            "The crate \(crate) has no license file beside its Cargo.toml."
        case .licenseOutsidePolicy(let package, let expression, let relationship):
            "\(package) is under '\(expression)', which the license policy does not allow for \(relationship) (ADR-0087)."
        case .licenseWithoutText(let package, let license):
            "\(package) names \(license), which the document has no text for."
        case .missingNotice(let path):
            "The notice \(path) is missing."
        case .missingVersion(let component):
            "\(component) has no version: its manifest, Package.resolved or the toolchain must give one."
        case .missingInput(let input):
            "The document needs \(input)."
        }
    }
}
