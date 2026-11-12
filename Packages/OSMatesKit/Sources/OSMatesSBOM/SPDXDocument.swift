import Foundation
import OSMatesDomain

// The part of SPDX 2.3's JSON that OSMates writes and reads (spdx.github.io/spdx-spec/v2.3.1, ADR-0087).
public struct SPDXDocument: Codable, Hashable, Sendable {
    public static let version = "SPDX-2.3"
    public static let identifier = "SPDXRef-DOCUMENT"
    public static let noAssertion = "NOASSERTION"

    public var spdxVersion: String
    public var dataLicense: String
    public var spdxID: String
    public var name: String
    public var documentNamespace: String
    public var creationInfo: CreationInfo
    public var packages: [Package]
    public var files: [File]
    public var relationships: [Relationship]
    public var hasExtractedLicensingInfos: [ExtractedLicense]

    public init(
        name: String, namespace: String, creationInfo: CreationInfo, packages: [Package], files: [File],
        relationships: [Relationship], extractedLicenses: [ExtractedLicense]
    ) {
        spdxVersion = Self.version
        dataLicense = "CC0-1.0"
        spdxID = Self.identifier
        self.name = name
        documentNamespace = namespace
        self.creationInfo = creationInfo
        self.packages = packages
        self.files = files
        self.relationships = relationships
        hasExtractedLicensingInfos = extractedLicenses
    }

    enum CodingKeys: String, CodingKey {
        case spdxVersion, dataLicense, name, documentNamespace, creationInfo, packages, files, relationships
        case hasExtractedLicensingInfos
        case spdxID = "SPDXID"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        spdxVersion = try container.decode(String.self, forKey: .spdxVersion)
        guard spdxVersion == Self.version else { throw AcknowledgmentsError.unsupportedVersion(spdxVersion) }
        dataLicense = try container.decode(String.self, forKey: .dataLicense)
        spdxID = try container.decode(String.self, forKey: .spdxID)
        name = try container.decode(String.self, forKey: .name)
        documentNamespace = try container.decode(String.self, forKey: .documentNamespace)
        creationInfo = try container.decode(CreationInfo.self, forKey: .creationInfo)
        packages = try container.decodeIfPresent([Package].self, forKey: .packages) ?? []
        files = try container.decodeIfPresent([File].self, forKey: .files) ?? []
        relationships = try container.decodeIfPresent([Relationship].self, forKey: .relationships) ?? []
        hasExtractedLicensingInfos =
            try container.decodeIfPresent([ExtractedLicense].self, forKey: .hasExtractedLicensingInfos) ?? []
    }

    // Sorted keys and dates in UTC without fractions, so the same document always gives the same bytes.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decoded(from data: Data) throws -> SPDXDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SPDXDocument.self, from: data)
    }

    public func package(_ identifier: String) -> Package? {
        packages.first { $0.spdxID == identifier }
    }

    // An SPDX identifier is `SPDXRef-` and letters, digits, dots and hyphens.
    public static func identifier(_ parts: String...) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        let joined = parts.joined(separator: "-")
        return "SPDXRef-" + String(joined.map { allowed.contains($0) ? $0 : "-" })
    }
}

extension SPDXDocument {
    public struct CreationInfo: Codable, Hashable, Sendable {
        public var created: Date
        public var creators: [String]
        public var licenseListVersion: String?

        public init(created: Date, creators: [String], licenseListVersion: String? = nil) {
            self.created = created
            self.creators = creators
            self.licenseListVersion = licenseListVersion
        }
    }

    public struct Checksum: Codable, Hashable, Sendable {
        public var algorithm: String
        public var checksumValue: String

        public static func sha1(_ value: String) -> Checksum {
            Checksum(algorithm: "SHA1", checksumValue: value)
        }

        public static func sha256(_ value: String) -> Checksum {
            Checksum(algorithm: "SHA256", checksumValue: value)
        }
    }

    public struct ExternalReference: Codable, Hashable, Sendable {
        public var referenceCategory: String
        public var referenceType: String
        public var referenceLocator: String

        public static func purl(_ locator: String) -> ExternalReference {
            ExternalReference(referenceCategory: "PACKAGE-MANAGER", referenceType: "purl", referenceLocator: locator)
        }

        public var purl: String? {
            referenceType == "purl" ? referenceLocator : nil
        }
    }

    public struct Package: Codable, Hashable, Sendable {
        public var spdxID: String
        public var name: String
        public var versionInfo: String?
        public var packageFileName: String?
        public var supplier: String?
        // Where the code came from, when that is not its supplier, as for a fork.
        public var originator: String?
        public var downloadLocation: String
        public var filesAnalyzed: Bool
        public var checksums: [Checksum]?
        public var homepage: String?
        public var licenseConcluded: String?
        public var licenseDeclared: String?
        public var licenseComments: String?
        public var copyrightText: String?
        public var comment: String?
        public var externalRefs: [ExternalReference]?
        public var primaryPackagePurpose: String?

        public init(
            spdxID: String, name: String, versionInfo: String? = nil, packageFileName: String? = nil,
            supplier: String? = nil, originator: String? = nil, downloadLocation: String = SPDXDocument.noAssertion,
            checksums: [Checksum]? = nil, homepage: String? = nil, licenseDeclared: String? = nil,
            licenseComments: String? = nil, copyrightText: String? = nil, comment: String? = nil,
            externalRefs: [ExternalReference]? = nil, primaryPackagePurpose: String? = nil
        ) {
            self.spdxID = spdxID
            self.name = name
            self.versionInfo = versionInfo
            self.packageFileName = packageFileName
            self.supplier = supplier
            self.originator = originator
            self.downloadLocation = downloadLocation
            filesAnalyzed = false
            self.checksums = checksums
            self.homepage = homepage
            licenseConcluded = SPDXDocument.noAssertion
            self.licenseDeclared = licenseDeclared
            self.licenseComments = licenseComments
            self.copyrightText = copyrightText
            self.comment = comment
            self.externalRefs = externalRefs
            self.primaryPackagePurpose = primaryPackagePurpose
        }

        enum CodingKeys: String, CodingKey {
            case name, versionInfo, packageFileName, supplier, originator, downloadLocation, filesAnalyzed, checksums
            case homepage, licenseConcluded, licenseDeclared, licenseComments, copyrightText, comment, externalRefs
            case primaryPackagePurpose
            case spdxID = "SPDXID"
        }

        public var purl: String? {
            externalRefs?.lazy.compactMap(\.purl).first
        }

        public func checksum(_ algorithm: String) -> String? {
            checksums?.first { $0.algorithm == algorithm }?.checksumValue
        }
    }

    public struct File: Codable, Hashable, Sendable {
        public var spdxID: String
        // Relative to the document's folder, starting with "./".
        public var fileName: String
        public var checksums: [Checksum]
        public var fileTypes: [String]
        public var licenseConcluded: String
        public var copyrightText: String

        public init(spdxID: String, fileName: String, checksums: [Checksum]) {
            self.spdxID = spdxID
            self.fileName = fileName
            self.checksums = checksums
            fileTypes = ["DOCUMENTATION", "TEXT"]
            licenseConcluded = SPDXDocument.noAssertion
            copyrightText = SPDXDocument.noAssertion
        }

        enum CodingKeys: String, CodingKey {
            case fileName, checksums, fileTypes, licenseConcluded, copyrightText
            case spdxID = "SPDXID"
        }

        public func checksum(_ algorithm: String) -> String? {
            checksums.first { $0.algorithm == algorithm }?.checksumValue
        }
    }

    public struct Relationship: Codable, Hashable, Sendable {
        public var spdxElementId: String
        public var relationshipType: RelationshipType
        public var relatedSpdxElement: String

        public init(_ element: String, _ type: RelationshipType, _ related: String) {
            spdxElementId = element
            relationshipType = type
            relatedSpdxElement = related
        }
    }

    public struct RelationshipType: RawRepresentable, Codable, Hashable, Sendable {
        public var rawValue: String

        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        public init(from decoder: any Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }

        public static let describes = Self(rawValue: "DESCRIBES")
        public static let contains = Self(rawValue: "CONTAINS")
        public static let generates = Self(rawValue: "GENERATES")
        public static let staticLink = Self(rawValue: "STATIC_LINK")
        public static let dynamicLink = Self(rawValue: "DYNAMIC_LINK")
        public static let runtimeDependencyOf = Self(rawValue: "RUNTIME_DEPENDENCY_OF")
        public static let documentationOf = Self(rawValue: "DOCUMENTATION_OF")
        public static let distributionArtifact = Self(rawValue: "DISTRIBUTION_ARTIFACT")
        public static let descendantOf = Self(rawValue: "DESCENDANT_OF")
    }

    public struct ExtractedLicense: Codable, Hashable, Sendable {
        public var licenseId: String
        public var extractedText: String
        public var name: String?

        public init(licenseId: String, extractedText: String, name: String? = nil) {
            self.licenseId = licenseId
            self.extractedText = extractedText
            self.name = name
        }
    }
}

// The elements every document OSMates writes has, by these identifiers, which the reader finds them by.
public enum OSMatesElement {
    public static let app = "SPDXRef-OSMates"
    public static let answerDisc = "SPDXRef-WindowsAnswerDisc"
    public static let diskImage = "SPDXRef-DiskImage"

    public static func agent(_ system: GuestOperatingSystem) -> String {
        "SPDXRef-Agent-\(system.rawValue)"
    }

    public static func agentSystem(_ identifier: String) -> GuestOperatingSystem? {
        [GuestOperatingSystem.linux, .macOS, .windows].first { agent($0) == identifier }
    }
}
