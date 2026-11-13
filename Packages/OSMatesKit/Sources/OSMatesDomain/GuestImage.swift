import Foundation

// An operating system image that machines can be created from: a vendor's cloud image (ADR-0015).
public struct GuestImage: Codable, Hashable, Sendable, Identifiable {
    // The name clients use, such as `debian-13`.
    public var id: String
    public var title: String
    public var url: URL
    // The vendor's checksum file that lists `url`; nil when the catalog pins `digest`.
    public var checksums: URL?
    // The file's digest, pinned in the catalog for a vendor that signs the image itself rather than a checksum file.
    public var digest: FileDigest?
    public var digestAlgorithm: DigestAlgorithm
    public var format: ImageFormat
    // How the vendor signs the checksum file; nil when it does not, and the checksums rest on HTTPS.
    public var signature: ChecksumSignature?
    // The keys the signature must come from.
    public var signingKeys: [VendorKey]
    // The system the image holds, which names its template's (ADR-0207).
    public var system: GuestOperatingSystem

    public init(
        id: String,
        title: String,
        url: URL,
        checksums: URL? = nil,
        digest: FileDigest? = nil,
        digestAlgorithm: DigestAlgorithm,
        format: ImageFormat,
        signature: ChecksumSignature? = nil,
        signingKeys: [VendorKey] = [],
        system: GuestOperatingSystem = .linux
    ) {
        self.id = id
        self.system = system
        self.title = title
        self.url = url
        self.checksums = checksums
        self.digest = digest
        self.digestAlgorithm = digestAlgorithm
        self.format = format
        self.signature = signature
        self.signingKeys = signingKeys
    }

    // The name of the downloaded file, as the checksum file lists it.
    public var fileName: String { url.lastPathComponent }

    // An installer's ISO, which machines install from rather than boot as their disk (ADR-0156, ADR-0173).
    public var isInstaller: Bool { format == .iso }
}

public enum DigestAlgorithm: String, Codable, Hashable, Sendable, CaseIterable {
    case sha256, sha512
}

// How a vendor signs its checksum file with OpenPGP.
public enum ChecksumSignature: Codable, Hashable, Sendable {
    // A detached signature of the file, at this URL.
    case detached(URL)
    // The file itself is cleartext-signed.
    case cleartext
}

// Where a machine's disk image comes from when it is not the catalog's (ADR-0090): a file the client hands over, by
// its name, or an https URL with its checksum.
public enum DiskImageSource: Codable, Hashable, Sendable {
    case file(name: String)
    case download(URL, checksum: ImageChecksum)
}

// How a downloaded image holds its disk.
public enum ImageFormat: Codable, Hashable, Sendable {
    case raw
    // An xz-compressed tar archive with a RAW disk image named `member`.
    case tarXZ(member: String)
    // A RAW disk image compressed with xz.
    case xz
    case qcow2
    // An ISO 9660 installer, kept as downloaded (ADR-0156).
    case iso
}

extension GuestImage {
    // The image a request without one takes, and the welcome's first machine (ADR-0106).
    public static let defaultID = "debian-13"

    // The images OSMates creates machines from (ADR-0015).
    public static let catalog: [GuestImage] = [
        // `generic`, not `genericcloud`: its kernel drives the display, the USB keyboard and pointer, and without a
        // driver for their USB controller Virtualization.framework does not load the machine's saved memory (ADR-0079).
        GuestImage(
            id: "debian-13",
            title: "Debian 13 (trixie)",
            url: webURL("https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-arm64.tar.xz"),
            checksums: webURL("https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS"),
            digestAlgorithm: .sha512,
            format: .tarXZ(member: "disk.raw")
        ),
        GuestImage(
            id: "ubuntu-26.04",
            title: "Ubuntu 26.04 LTS",
            url: webURL(
                "https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-arm64.img"),
            checksums: webURL("https://cloud-images.ubuntu.com/releases/26.04/release/SHA256SUMS"),
            digestAlgorithm: .sha256,
            format: .qcow2,
            signature: .detached(webURL("https://cloud-images.ubuntu.com/releases/26.04/release/SHA256SUMS.gpg")),
            signingKeys: [.ubuntuCloudImages]
        ),
        GuestImage(
            id: "fedora-44",
            title: "Fedora 44 Cloud",
            url: webURL(
                "https://dl.fedoraproject.org/pub/fedora/linux/releases/44/Cloud/aarch64/images/"
                    + "Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2"),
            checksums: webURL(
                "https://dl.fedoraproject.org/pub/fedora/linux/releases/44/Cloud/aarch64/images/"
                    + "Fedora-Cloud-44-1.7-aarch64-CHECKSUM"),
            digestAlgorithm: .sha256,
            format: .qcow2,
            signature: .cleartext,
            signingKeys: [.fedora44]
        ),
        // Omarchy signs the ISO, not a checksum file: the digest is of the file its signature verified (ADR-0156).
        GuestImage(
            id: "omarchy",
            title: "Omarchy 4.5",
            url: webURL("https://iso.omarchy.org/omarchy-4.5.0-aarch64.iso"),
            digest: FileDigest(
                algorithm: .sha256, hex: "c9a9dd1107c10924eeb1e885226f9884080b1ffbf227d1f7f9ad255e4cebfb17"),
            digestAlgorithm: .sha256,
            format: .iso
        ),
        // Ubuntu signs SHA256SUMS, which lists every point release: the digest is of 26.04.1's arm64 server ISO there,
        // whose signature verified on 2026-11-10 (ADR-0173).
        GuestImage(
            id: "ubuntu-26.04-server-iso",
            title: "Ubuntu Server 26.04.1 LTS",
            url: webURL(
                "https://cdimage.ubuntu.com/ubuntu/releases/26.04/release/ubuntu-26.04.1-live-server-arm64.iso"),
            digest: FileDigest(
                algorithm: .sha256, hex: "af78753c94b924c85c4964c670692a853f7c80299a4064e317edad95462e3168"),
            digestAlgorithm: .sha256,
            format: .iso
        ),
        // Fedora signs its CHECKSUM file with the Fedora 44 key: the digest is of the Server DVD there, whose signature
        // verified on 2026-11-10. The DVD holds the Server environment's packages, so it installs with no network
        // (ADR-0173).
        GuestImage(
            id: "fedora-44-server-iso",
            title: "Fedora Server 44",
            url: webURL(
                "https://dl.fedoraproject.org/pub/fedora/linux/releases/44/Server/aarch64/iso/"
                    + "Fedora-Server-dvd-aarch64-44-1.7.iso"),
            digest: FileDigest(
                algorithm: .sha256, hex: "ba8372682294d0d76f79427cae1273d36891b192ac9bf0f0f9de4e97a7cbe218"),
            digestAlgorithm: .sha256,
            format: .iso
        ),
        // Fedora signs the network install ISO's CHECKSUM with the Fedora 44 key: the digest is of the ISO there, whose
        // signature verified on 2026-11-13. Anaconda installs Workstation's environment from Fedora's mirrors, since
        // Workstation's own ISO is a live system whose installer reads no kickstart (ADR-0204).
        GuestImage(
            id: "fedora-44-workstation-iso",
            title: "Fedora Workstation 44",
            url: webURL(
                "https://dl.fedoraproject.org/pub/fedora/linux/releases/44/Everything/aarch64/iso/"
                    + "Fedora-Everything-netinst-aarch64-44-1.7.iso"),
            digest: FileDigest(
                algorithm: .sha256, hex: "814801fbdda7492d9ee24dab8426c72b29f1635fe98d4ba675ede7e81189d57e"),
            digestAlgorithm: .sha256,
            format: .iso
        ),
        // CentOS Stream replaces its ISO every few weeks and keeps only the newest on its mirror, under a fixed
        // `latest` name, with an unsigned checksum file beside it: the digest comes from that file over HTTPS at each
        // download (ADR-0204).
        GuestImage(
            id: "centos-stream-10-iso",
            title: "CentOS Stream 10",
            url: webURL(
                "https://mirror.stream.centos.org/10-stream/BaseOS/aarch64/iso/"
                    + "CentOS-Stream-10-latest-aarch64-boot.iso"),
            checksums: webURL(
                "https://mirror.stream.centos.org/10-stream/BaseOS/aarch64/iso/"
                    + "CentOS-Stream-10-latest-aarch64-boot.iso.SHA256SUM"),
            digestAlgorithm: .sha256,
            format: .iso
        ),
        // openSUSE signs each ISO's SHA-512 file with its project key: the digest is of Leap 16.0's offline installer
        // there, whose signature verified on 2026-11-13. It holds Leap's packages, so it installs with no network
        // (ADR-0204).
        GuestImage(
            id: "opensuse-leap-16.0-iso",
            title: "openSUSE Leap 16.0",
            url: webURL(
                "https://download.opensuse.org/distribution/leap/16.0/offline/"
                    + "Leap-16.0-offline-installer-aarch64-Build178.27.install.iso"),
            digest: FileDigest(
                algorithm: .sha512,
                hex: "a6328f07434875bd62ab57400829429ad0a908a0b2085a2323faf657bd7fecc6"
                    + "e1b7852531e562302a57e861c90b92935085d8352ebfa7d33a2cda5b96e577d4"),
            digestAlgorithm: .sha512,
            format: .iso
        ),
        // FreeBSD's release engineer signs one checksum file for the release's arm64 VM images; the BASIC-CLOUDINIT
        // image runs nuageinit at its first boot, which reads the seed (ADR-0207).
        GuestImage(
            id: freeBSDID,
            title: "FreeBSD 15.1",
            url: webURL(
                "https://download.freebsd.org/releases/VM-IMAGES/15.1-RELEASE/aarch64/Latest/"
                    + "FreeBSD-15.1-RELEASE-arm64-aarch64-BASIC-CLOUDINIT-ufs.raw.xz"),
            checksums: webURL(
                "https://www.freebsd.org/releases/15.1R/checksums/"
                    + "CHECKSUM.SHA512-FreeBSD-15.1-RELEASE-arm64-aarch64-vm.asc"),
            digestAlgorithm: .sha512,
            format: .xz,
            signature: .cleartext,
            signingKeys: [.freeBSD15],
            system: .freeBSD
        ),
    ]

    public static let freeBSDID = "freebsd-15.1"

    // A URL written in the catalog, where a malformed one is a programming error.
    private static func webURL(_ text: String) -> URL {
        guard let url = URL(string: text) else { preconditionFailure("\(text) is not a URL") }
        return url
    }
}

// A digest written as `<algorithm>:<lowercase hex>`, such as `sha512:51dc…`.
public struct FileDigest: Codable, Hashable, Sendable, CustomStringConvertible {
    public var algorithm: DigestAlgorithm
    public var hex: String

    public init(algorithm: DigestAlgorithm, hex: String) {
        self.algorithm = algorithm
        self.hex = hex.lowercased()
    }

    public var description: String { "\(algorithm.rawValue):\(hex)" }

    // Finds the digest of `fileName` in a checksum file. It reads the `sha256sum` format (a hex digest, a space, a
    // space or `*`, and the file name) and the BSD format (`SHA256 (name) = digest`). A file named after the image may
    // hold the digest alone, as its only line besides comments, when `acceptingDigestAlone`.
    public static func find(
        _ fileName: String, in checksums: String, algorithm: DigestAlgorithm, acceptingDigestAlone: Bool = false
    ) -> FileDigest? {
        let bsdPrefix = "\(algorithm.rawValue.uppercased()) (\(fileName)) = "
        if acceptingDigestAlone {
            let lines = checksums.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            if lines.count == 1, isHex(lines[0], of: algorithm, allowingUppercase: true) {
                return FileDigest(algorithm: algorithm, hex: lines[0])
            }
        }
        for line in checksums.split(whereSeparator: \.isNewline) {
            if line.hasPrefix(bsdPrefix) {
                let hex = line.dropFirst(bsdPrefix.count).trimmingCharacters(in: .whitespaces)
                guard isHex(hex, of: algorithm, allowingUppercase: true) else { continue }
                return FileDigest(algorithm: algorithm, hex: hex)
            }
            let fields = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard fields.count == 2 else { continue }
            let rest = fields[1].drop { $0 == " " }
            let name = rest.hasPrefix("*") ? rest.dropFirst() : rest
            let hex = fields[0]
            guard name == fileName, isHex(hex, of: algorithm, allowingUppercase: true) else { continue }
            return FileDigest(algorithm: algorithm, hex: String(hex))
        }
        return nil
    }

    static func isHex(_ text: some StringProtocol, of algorithm: DigestAlgorithm, allowingUppercase: Bool) -> Bool {
        text.isASCIIHex(count: algorithm == .sha256 ? 64 : 128, allowingUppercase: allowingUppercase)
    }
}
