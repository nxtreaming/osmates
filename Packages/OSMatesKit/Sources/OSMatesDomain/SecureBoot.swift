import Foundation

// Microsoft's key guidance for a PC that runs Linux and option ROMs, with the 2011 certificates kept (ADR-0051).
public enum SecureBoot {
    // Microsoft's, so that Windows can roll the KEK as on an OEM's PC.
    public static let platformKey = SecureBootCertificate.windowsOEMDevicesPK
    public static let keyExchangeKeys: [SecureBootCertificate] = [.microsoftKEK2011, .microsoftKEK2023]
    public static let signatureDatabase: [SecureBootCertificate] = [
        .windowsProductionPCA2011, .microsoftUEFICA2011, .windowsUEFICA2023, .microsoftUEFICA2023,
        .microsoftOptionROMUEFICA2023,
    ]
    // Microsoft's arm64 firmware default, dbx_info_msft_latest.json of secureboot_objects 106458910883 (ADR-0051).
    public static let revokedImages: [String] = [
        "075eea060589548ba060b2feed10da3c20c7fe9b17cd026b94e8a683b8115238",
        "09df5f4e511208ec78b96d12d08125fdb603868de39f6f72927852599b659c26",
        "0d0dbeca6f29eca06f331a7d72e4884b12097fb348983a2a14a0d73f4f10140f",
        "0dc9f3fb99962148c3ca833632758d3ed4fc8d0b0007b95b31e6528f2acd5bfc",
        "18333429ff0562ed9f97033e1148dceee52dbe2e496d5410b5cfd6c864d2d10f",
        "3608edbaf5ad0f41a414a1777abf2faf5e670334675ec3995e6935829e0caad2",
        "6c8854478dd559e29351b826c06cb8bfef2b94ad3538358772d193f82ed1ca11",
        "8bf434b49e00ccf71502a2cd900865cb01ec3b3da03c35be505fdf7bd563f521",
        "a6b5151f3655d3a2af0d472759796be4a4200e5495a7d869754c4848857408a7",
        "afe2030afb7d2cda13f9fa333a02e34f6751afec11b010dbcd441fdf4c4002b3",
        "b8f078d983a24ac433216393883514cd932c33af18e7dd70884c8235f4275736",
        "bc87a668e81966489cb508ee805183c19e6acd24cf17799ca062d2e384da0ea7",
        "cb6b858b40d3a098765815b592c1514a49604fafd60819da88d7a76e9778fef7",
        "ce3bfabe59d67ce8ac8dfd4a16f7c43ef9c224513fbc655957d735fa29f540ce",
        "77dd190fa30d88ff5e3b011a0ae61e6209780c130b535ecb87e6f0888a0b6b2f",
        "c83cb13922ad99f560744675dd37cc94dcad5a1fcba6472fee341171d939e884",
        "62b79fb4a04052fcb498a97f22a3567642d4bc47d1c2ff9a06311c8c6148e907",
        "339c2bcf0445baa7345a02cde505e172d24cc9cea29a92ebee3f3901693fd2c8",
        "a48b5e31477da248680a8935d1e5e630e6fde22277f9635da7d6f7f9aa17e34a",
        "3e828ef5e880fe62b33d36b78f2235f1a314153899ac80469597297b9a9dd22d",
        "b133de42a37376f5d91439af3d61d38201f10377c36dacd9c2610f52aa124a91",
        "f4dc5a40d2a9dbdab210bae0c508e053ae986c4da42d68760a1655d6fbaec051",
        "a1a59cc2784246ad693b1df151454642324e89c898566a59906891f48089ece9",
        "c0530badc4d066d5c4b8b955023e9efa7fb9337ecb7e1298e7cba172d8680485",
        "d465d63b0384f16a1610b0a86c5d73b36a33709828de8fe26dbac6dc6efa007d",
        "ab311e737112e4d34abf545836bc671637663e93738cefa37405214ce8c92a58",
    ]

    // What Virtualization.framework's enrollDefaultSecureBootSignatures() writes on macOS 27, as a new store reads it
    // back: Microsoft's KEKs and UEFI CAs, and revokedImages as dbx (ADR-0167).
    public static let virtualizationKeyExchangeKeys: [SecureBootCertificate] = [.microsoftKEK2011, .microsoftKEK2023]
    public static let virtualizationSignatureDatabase: [SecureBootCertificate] = [
        .microsoftUEFICA2011, .microsoftUEFICA2023,
    ]

    // The owner Microsoft names in the signature lists of its templates.
    static let microsoft = UUID(
        uuid: (0x77, 0xFA, 0x9A, 0xBD, 0x03, 0x59, 0x4D, 0x32, 0xBD, 0x60, 0x28, 0xF4, 0xE7, 0x8F, 0x78, 0x4B))
    // EFI_GLOBAL_VARIABLE, EFI_IMAGE_SECURITY_DATABASE_GUID, EFI_CERT_X509_GUID and EFI_CERT_SHA256_GUID.
    public static let globalVariable = UUID(
        uuid: (0x8B, 0xE4, 0xDF, 0x61, 0x93, 0xCA, 0x11, 0xD2, 0xAA, 0x0D, 0x00, 0xE0, 0x98, 0x03, 0x2B, 0x8C))
    public static let imageSecurityDatabase = UUID(
        uuid: (0xD7, 0x19, 0xB2, 0xCB, 0x3D, 0x3A, 0x45, 0x96, 0xA3, 0xBC, 0xDA, 0xD0, 0x0E, 0x67, 0x65, 0x6F))
    static let x509 = UUID(
        uuid: (0xA5, 0xC0, 0x59, 0xA1, 0x94, 0xE4, 0x4A, 0xA7, 0x87, 0xB5, 0xAB, 0x15, 0x5C, 0x2B, 0xF0, 0x72))
    static let sha256 = UUID(
        uuid: (0xC1, 0xC4, 0x16, 0x26, 0x50, 0x4C, 0x40, 0x92, 0xAC, 0xA9, 0x41, 0xF9, 0x36, 0x93, 0x43, 0x28))

    // An EFI_SIGNATURE_LIST with one X.509 certificate, which is how certificates of different sizes are listed.
    static func signatureList(of certificate: Data, owner: UUID) -> Data {
        var list = x509.efi
        list.append(little: UInt32(28 + 16 + certificate.count))
        list.append(little: UInt32(0))
        list.append(little: UInt32(16 + certificate.count))
        return list + owner.efi + certificate
    }

    static func hashList(_ digests: [Data], owner: UUID) -> Data {
        var list = sha256.efi
        list.append(little: UInt32(28 + digests.count * 48))
        list.append(little: UInt32(0))
        list.append(little: UInt32(48))
        for digest in digests {
            list.append(owner.efi + digest)
        }
        return list
    }

    public static func certificates(in variable: Data) -> [Data] {
        signatures(of: x509, in: variable).map(\.data)
    }

    public static func digests(in variable: Data) -> [(owner: UUID, digest: Data)] {
        signatures(of: sha256, in: variable).filter { $0.data.count == 32 }.map { ($0.owner, $0.data) }
    }

    private static func signatures(of type: UUID, in variable: Data) -> [(owner: UUID, data: Data)] {
        let variable = Data(variable)
        var signatures: [(owner: UUID, data: Data)] = []
        var offset = 0
        while offset + 28 <= variable.count {
            let listSize = Int(variable.little(UInt32.self, at: offset + 16))
            let headerSize = Int(variable.little(UInt32.self, at: offset + 20))
            let signatureSize = Int(variable.little(UInt32.self, at: offset + 24))
            guard listSize >= 28 + headerSize, signatureSize > 16, offset + listSize <= variable.count else { break }
            if UUID(efi: variable[offset..<offset + 16]) == type {
                var signature = offset + 28 + headerSize
                while signature + signatureSize <= offset + listSize {
                    signatures.append(
                        (
                            UUID(efi: variable[signature..<signature + 16]),
                            variable.subdata(in: signature + 16..<signature + signatureSize)
                        ))
                    signature += signatureSize
                }
            }
            offset += listSize
        }
        return signatures
    }

    static func time(_ date: Date) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        var time = Data()
        time.append(little: UInt16(parts.year ?? 0))
        for part in [parts.month, parts.day, parts.hour, parts.minute, parts.second] {
            time.append(UInt8(part ?? 0))
        }
        return time + Data(count: 9)
    }

    static func bytes(ofHex hex: String) -> Data {
        let digits = Array(hex.utf8)
        return Data(
            stride(from: 0, to: digits.count - 1, by: 2).compactMap {
                UInt8(String(decoding: digits[$0...$0 + 1], as: UTF8.self), radix: 16)
            })
    }
}

extension FirmwareVariableStore {
    // Windows' later updates are appends, which EDK2 takes with an older time than the creation's.
    public mutating func enrollSecureBoot(at date: Date = .now) {
        let attributes =
            Attributes.nonVolatile | Attributes.bootService | Attributes.runtime
            | Attributes.timeBasedAuthenticatedWrite
        let lists = { (certificates: [SecureBootCertificate]) in
            certificates.reduce(Data()) { $0 + SecureBoot.signatureList(of: $1.der, owner: SecureBoot.microsoft) }
        }
        let contents: [(String, UUID, Data)] = [
            ("db", SecureBoot.imageSecurityDatabase, lists(SecureBoot.signatureDatabase)),
            (
                "dbx", SecureBoot.imageSecurityDatabase,
                SecureBoot.hashList(SecureBoot.revokedImages.map(SecureBoot.bytes(ofHex:)), owner: SecureBoot.microsoft)
            ),
            ("KEK", SecureBoot.globalVariable, lists(SecureBoot.keyExchangeKeys)),
            ("PK", SecureBoot.globalVariable, lists([SecureBoot.platformKey])),
        ]
        for (name, vendor, data) in contents {
            set(
                Variable(
                    name: name, vendor: vendor, attributes: attributes, data: data, timestamp: SecureBoot.time(date)))
        }
    }
}
