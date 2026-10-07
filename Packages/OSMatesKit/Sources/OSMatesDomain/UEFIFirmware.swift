import Foundation

// EDK2 as Debian packages it, for the Hypervisor.framework engine until OSMates builds its own (ADR-0018).
public struct FirmwarePackage: Codable, Hashable, Sendable {
    // Names the variant in the image cache.
    public var id: String
    public var mirror: URL
    public var suite: String
    public var component: String
    public var package: String
    // Paths of the firmware's code and its variable store template inside the package.
    public var code: String
    public var variables: String
    public var signingKeys: [VendorKey]

    public var dists: URL { mirror.appending(path: "dists/\(suite)", directoryHint: .isDirectory) }
    public var release: URL { dists.appending(path: "InRelease") }

    // Without Secure Boot or a TPM driver, with the UEFI shell.
    public static let edk2 = debian(
        id: "edk2", code: "usr/share/AAVMF/AAVMF_CODE.no-secboot.fd", variables: "usr/share/AAVMF/AAVMF_VARS.fd")

    // With Secure Boot on and Microsoft's 2011 keys enrolled, and the TPM 2.0 driver; without the shell.
    public static let edk2SecureBoot = debian(
        id: "edk2-secure-boot", code: "usr/share/AAVMF/AAVMF_CODE.secboot.fd",
        variables: "usr/share/AAVMF/AAVMF_VARS.ms.fd")

    private static func debian(id: String, code: String, variables: String) -> FirmwarePackage {
        FirmwarePackage(
            id: id, mirror: URL(string: "https://deb.debian.org/debian") ?? URL(filePath: "/"), suite: "trixie",
            component: "main", package: "qemu-efi-aarch64", code: code, variables: variables,
            signingKeys: [.debianArchive13, .debianArchive12])
    }
}

public struct UEFIFirmware: Codable, Hashable, Sendable {
    public var code: URL
    public var variables: URL
    public var version: String

    public init(code: URL, variables: URL, version: String) {
        self.code = code
        self.variables = variables
        self.version = version
    }
}
