import Foundation

// What Secure Boot trusts in a machine (ADR-0025): the machine's own platform key; Microsoft's key exchange keys;
// and, to run, what signs Windows and what Microsoft signs for others, such as Linux's shim. Each of Microsoft's
// comes as the certificate of 2011 and the one of 2023 that follows it.
public enum SecureBoot {
    public static let keyExchangeKeys: [SecureBootCertificate] = [.microsoftKEK2011, .microsoftKEK2023]
    public static let signatureDatabase: [SecureBootCertificate] = [
        .windowsProductionPCA2011, .microsoftUEFICA2011, .windowsUEFICA2023, .microsoftUEFICA2023,
    ]

    // The owner Microsoft names in the signature lists of its certificates, and the one OSMates names in its own.
    static let microsoft = UUID(
        uuid: (0x77, 0xFA, 0x9A, 0xBD, 0x03, 0x59, 0x4D, 0x32, 0xBD, 0x60, 0x28, 0xF4, 0xE7, 0x8F, 0x78, 0x4B))
    static let osmates = UUID(
        uuid: (0x86, 0xFC, 0xE7, 0x29, 0x3A, 0x3C, 0x47, 0xFB, 0xB1, 0x08, 0x53, 0xD0, 0x53, 0x4B, 0x50, 0xF0))
    // EFI_GLOBAL_VARIABLE, EFI_IMAGE_SECURITY_DATABASE_GUID and EFI_CERT_X509_GUID of the UEFI specification.
    public static let globalVariable = UUID(
        uuid: (0x8B, 0xE4, 0xDF, 0x61, 0x93, 0xCA, 0x11, 0xD2, 0xAA, 0x0D, 0x00, 0xE0, 0x98, 0x03, 0x2B, 0x8C))
    public static let imageSecurityDatabase = UUID(
        uuid: (0xD7, 0x19, 0xB2, 0xCB, 0x3D, 0x3A, 0x45, 0x96, 0xA3, 0xBC, 0xDA, 0xD0, 0x0E, 0x67, 0x65, 0x6F))
    static let x509 = UUID(
        uuid: (0xA5, 0xC0, 0x59, 0xA1, 0x94, 0xE4, 0x4A, 0xA7, 0x87, 0xB5, 0xAB, 0x15, 0x5C, 0x2B, 0xF0, 0x72))

    // An EFI_SIGNATURE_LIST with one X.509 certificate, which is how certificates of different sizes are listed.
    static func signatureList(of certificate: Data, owner: UUID) -> Data {
        var list = x509.efi
        list.append(little: UInt32(28 + 16 + certificate.count))
        list.append(little: UInt32(0))
        list.append(little: UInt32(16 + certificate.count))
        return list + owner.efi + certificate
    }

    // The certificates of a variable that holds signature lists.
    public static func certificates(in variable: Data) -> [Data] {
        let variable = Data(variable)
        var certificates: [Data] = []
        var offset = 0
        while offset + 28 <= variable.count {
            let listSize = Int(variable.little(UInt32.self, at: offset + 16))
            let headerSize = Int(variable.little(UInt32.self, at: offset + 20))
            let signatureSize = Int(variable.little(UInt32.self, at: offset + 24))
            guard listSize >= 28 + headerSize, signatureSize > 16, offset + listSize <= variable.count else { break }
            if UUID(efi: variable[offset..<offset + 16]) == x509 {
                var signature = offset + 28 + headerSize
                while signature + signatureSize <= offset + listSize {
                    certificates.append(variable.subdata(in: signature + 16..<signature + signatureSize))
                    signature += signatureSize
                }
            }
            offset += listSize
        }
        return certificates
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
}

extension FirmwareVariableStore {
    // Makes `platformKey`, an X.509 certificate in DER, the platform key, and enrolls Microsoft's certificates in
    // KEK and db. The store keeps its other variables, the ones that turn Secure Boot on among them.
    public mutating func enrollSecureBoot(platformKey: Data, at date: Date = .now) {
        let attributes =
            Attributes.nonVolatile | Attributes.bootService | Attributes.runtime
            | Attributes.timeBasedAuthenticatedWrite
        let lists = { (certificates: [SecureBootCertificate]) in
            certificates.reduce(Data()) { $0 + SecureBoot.signatureList(of: $1.der, owner: SecureBoot.microsoft) }
        }
        let contents: [(String, UUID, Data)] = [
            ("db", SecureBoot.imageSecurityDatabase, lists(SecureBoot.signatureDatabase)),
            ("KEK", SecureBoot.globalVariable, lists(SecureBoot.keyExchangeKeys)),
            ("PK", SecureBoot.globalVariable, SecureBoot.signatureList(of: platformKey, owner: SecureBoot.osmates)),
        ]
        for (name, vendor, data) in contents {
            set(
                Variable(
                    name: name, vendor: vendor, attributes: attributes, data: data, timestamp: SecureBoot.time(date)))
        }
    }
}
