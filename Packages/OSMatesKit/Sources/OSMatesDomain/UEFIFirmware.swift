import Foundation

// UEFI firmware for machines the Hypervisor.framework engine runs (ADR-0018). Until OSMates builds its own, it is
// EDK2 as Debian packages it, from Debian's signed archive.
public struct FirmwarePackage: Codable, Hashable, Sendable {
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

    public static let edk2 = FirmwarePackage(
        mirror: URL(string: "https://deb.debian.org/debian") ?? URL(filePath: "/"),
        suite: "trixie",
        component: "main",
        package: "qemu-efi-aarch64",
        code: "usr/share/AAVMF/AAVMF_CODE.no-secboot.fd",
        variables: "usr/share/AAVMF/AAVMF_VARS.fd",
        signingKeys: [.debianArchive13, .debianArchive12]
    )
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
