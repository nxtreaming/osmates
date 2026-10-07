import Foundation

/// The OpenPGP keys vendors sign their image checksums with, pinned by fingerprint (ADR-0015). Each key's block is
/// kept as published; the fingerprint is what OSMates trusts, and a key in a block counts only if its fingerprint is
/// pinned here.
public struct VendorKey: Codable, Hashable, Sendable {
    /// The version 4 fingerprint, 40 uppercase hex digits.
    public var fingerprint: String
    /// The ASCII-armored public key block.
    public var armored: String

    public init(fingerprint: String, armored: String) {
        self.fingerprint = fingerprint
        self.armored = armored
    }

    /// "UEC Image Automatic Signing Key", which signs Ubuntu's cloud image checksums. Published on
    /// keyserver.ubuntu.com and in the ubuntu-keyring package.
    public static let ubuntuCloudImages = VendorKey(
        fingerprint: "D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81",
        armored: """
            -----BEGIN PGP PUBLIC KEY BLOCK-----

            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
            l1LWUW7hwHbO2OE=
            =scXX
            -----END PGP PUBLIC KEY BLOCK-----
            """
    )

    /// "Fedora (44)", which signs Fedora 44's checksum files. Published at fedoraproject.org/fedora.gpg, with its
    /// fingerprint at fedoraproject.org/security.
    public static let fedora44 = VendorKey(
        fingerprint: "36F612DCF27F7D1A48A835E4DBFCF71C6D9F90A6",
        armored: """
            -----BEGIN PGP PUBLIC KEY BLOCK-----

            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
            bo/zxUYjUU8r2FmlMak=
            =rt3Y
            -----END PGP PUBLIC KEY BLOCK-----
            """
    )
}
