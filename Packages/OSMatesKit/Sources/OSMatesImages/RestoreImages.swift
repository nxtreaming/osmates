import Foundation
import OSMatesApplication
import OSMatesDomain
import Virtualization

// Loading a restore image needs the com.apple.security.virtualization entitlement, which osmatesd has.
public struct RestoreImages: RestoreImageCatalog {
    public init() {}

    public func latest() async throws -> RestoreImage {
        try Self.describe(await VZMacOSRestoreImage.latestSupported)
    }

    public func image(at file: URL) async throws -> RestoreImage {
        try Self.describe(await VZMacOSRestoreImage.image(from: file))
    }

    private static func describe(_ image: VZMacOSRestoreImage) throws -> RestoreImage {
        guard let requirements = image.mostFeaturefulSupportedConfiguration, requirements.hardwareModel.isSupported
        else { throw ImageError.unsupportedRestoreImage(image.buildVersion) }
        let version = image.operatingSystemVersion
        return RestoreImage(
            url: image.url,
            build: image.buildVersion,
            version: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            minimumCPUCount: requirements.minimumSupportedCPUCount,
            minimumMemorySize: requirements.minimumSupportedMemorySize
        )
    }
}
