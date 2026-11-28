import Foundation
import OSMatesDomain

// ThirdParty/<id>/component.json: the one place for a component's facts (ThirdParty/README.md, ADR-0087).
public struct ComponentManifest: Hashable, Sendable {
    public static let fileName = "component.json"

    // Where the build reads a version it does not pin itself.
    public enum Toolchain: String, Codable, Hashable, Sendable {
        case rust
        case rustLLVM = "rust-llvm"
        case llvmMingwLLVM = "llvm-mingw-llvm"
    }

    public enum Version: Hashable, Sendable {
        case fixed(String)
        case packageResolved(String)
        case toolchain(Toolchain)
    }

    public struct Source: Codable, Hashable, Sendable {
        public var url: URL
        public var sha256: String?
    }

    // The corresponding source each release offers beside its disk image, as GPLv3 6(d) asks (ADR-0087).
    public struct SourceArchive: Codable, Hashable, Sendable {
        public var name: String
        public var url: URL
        public var sha256: String
        public var commit: String
    }

    // OSMates' fork that the component is built from: a branch of upstream plus OSMates' commits (ADR-0183).
    public struct Fork: Codable, Hashable, Sendable {
        public struct Upstream: Codable, Hashable, Sendable {
            // Who the code comes from, which the SBOM names as the component's originator.
            public var supplier: String
            public var repository: URL
            public var branch: String
            // The upstream commit the fork's branch is on.
            public var commit: String
            // Without a version, which the build adds.
            public var purl: String
        }

        public var repository: URL
        public var branch: String
        public var upstream: Upstream
    }

    public enum Notice: Hashable, Sendable {
        case file(String)
        case toolchain(Toolchain)
    }

    public enum Usage: Hashable, Sendable {
        case linkedIntoOSMates
        case loadedByOSMates
        case inOSMates
        case onAnswerDisc
        case downloadedOnFirstUse
        // A version of its own when the agents link it at another than the manifest's, as libunwind from two LLVMs.
        case linkedIntoAgent([GuestOperatingSystem], version: Version?)
    }

    public var id: String
    public var name: String
    public var supplier: String
    public var version: Version?
    public var homepage: URL
    public var source: Source?
    public var sourceArchive: SourceArchive?
    public var fork: Fork?
    public var files: [String: String]
    public var carried: [String: String]
    // Without a version, which the build adds, unless it names one of its own.
    public var purl: String
    public var license: LicenseExpression
    public var licenseComments: String?
    public var copyright: String
    public var notices: [Notice]
    public var usage: [Usage]
    // Linked only through the official app's private package, so a build without it leaves the component out.
    public var officialAppOnly: Bool
    // What it goes into: binary targets of Package.swift, or the frameworks and programs a bundle embeds.
    public var binaryTargets: [String]
    // The toolchain releases, by "rust" and "llvm-mingw", its facts were last checked with.
    public var checkedWith: [String: String]

    public static func load(from thirdParty: URL) throws -> [ComponentManifest] {
        let folders = try FileManager.default.contentsOfDirectory(
            at: thirdParty, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        return try folders.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { folder in
                let url = folder.appending(path: fileName)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw ThirdPartyError.missingManifest(folder.lastPathComponent)
                }
                return try decode(Data(contentsOf: url), id: folder.lastPathComponent)
            }
    }

    public static func decode(_ data: Data, id: String) throws -> ComponentManifest {
        do {
            var manifest = try JSONDecoder().decode(ComponentManifest.self, from: data)
            manifest.id = id
            return manifest
        } catch ThirdPartyError.unknownUsage(_, let usage) {
            throw ThirdPartyError.unknownUsage(id, usage)
        } catch ThirdPartyError.invalidManifest(_, let reason) {
            throw ThirdPartyError.invalidManifest(id, reason)
        } catch let error as ThirdPartyError {
            throw ThirdPartyError.invalidManifest(id, error.description)
        } catch {
            throw ThirdPartyError.invalidManifest(id, String(describing: error))
        }
    }

    public func version(for usage: Usage) -> Version? {
        if case .linkedIntoAgent(_, let own?) = usage { own } else { version }
    }
}

extension ComponentManifest: Decodable {
    enum CodingKeys: String, CodingKey {
        case name, supplier, version, homepage, source, sourceArchive, fork, files, carried, purl, license
        case licenseComments, copyright, notices, usage, officialAppOnly, binaryTargets, checkedWith
    }

    // `decode(_:id:)` sets the folder's name.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = ""
        name = try container.decode(String.self, forKey: .name)
        supplier = try container.decode(String.self, forKey: .supplier)
        version = try container.decodeIfPresent(Version.self, forKey: .version)
        homepage = try container.decode(URL.self, forKey: .homepage)
        source = try container.decodeIfPresent(Source.self, forKey: .source)
        sourceArchive = try container.decodeIfPresent(SourceArchive.self, forKey: .sourceArchive)
        fork = try container.decodeIfPresent(Fork.self, forKey: .fork)
        if fork != nil {
            guard case .fixed(let commit) = version, commit.wholeMatch(of: /[0-9a-f]{40}/) != nil,
                source?.sha256 != nil
            else {
                throw ThirdPartyError.invalidManifest(
                    "", "a fork needs its commit as the version and the SHA-256 of its archive")
            }
        }
        files = try container.decodeIfPresent([String: String].self, forKey: .files) ?? [:]
        carried = try container.decodeIfPresent([String: String].self, forKey: .carried) ?? [:]
        purl = try container.decode(String.self, forKey: .purl)
        license = try LicenseExpression(parsing: container.decode(String.self, forKey: .license))
        licenseComments = try container.decodeIfPresent(String.self, forKey: .licenseComments)
        copyright = try container.decode(String.self, forKey: .copyright)
        notices = try container.decode([Notice].self, forKey: .notices)
        var usages = try container.nestedUnkeyedContainer(forKey: .usage)
        var usage: [Usage] = []
        while !usages.isAtEnd {
            if let named = try? usages.decode(String.self) {
                let known: [String: Usage] = [
                    "linkedIntoOSMates": .linkedIntoOSMates, "loadedByOSMates": .loadedByOSMates,
                    "inOSMates": .inOSMates, "onAnswerDisc": .onAnswerDisc,
                    "downloadedOnFirstUse": .downloadedOnFirstUse,
                ]
                guard let value = known[named] else { throw ThirdPartyError.unknownUsage("", named) }
                usage.append(value)
            } else {
                let agent = try usages.decode(AgentUsage.self)
                usage.append(.linkedIntoAgent(agent.linkedIntoAgent, version: agent.version))
            }
        }
        guard !usage.isEmpty else { throw ThirdPartyError.invalidManifest("", "it names no usage") }
        self.usage = usage
        officialAppOnly = try container.decodeIfPresent(Bool.self, forKey: .officialAppOnly) ?? false
        binaryTargets = try container.decodeIfPresent([String].self, forKey: .binaryTargets) ?? []
        checkedWith = try container.decodeIfPresent([String: String].self, forKey: .checkedWith) ?? [:]
    }

    private struct AgentUsage: Decodable {
        var linkedIntoAgent: [GuestOperatingSystem]
        var version: Version?
    }
}

extension ComponentManifest.Version: Decodable {
    private enum Reference: String, CodingKey {
        case packageResolved, toolchain
    }

    public init(from decoder: any Decoder) throws {
        if let fixed = try? decoder.singleValueContainer().decode(String.self) {
            self = .fixed(fixed)
            return
        }
        let container = try decoder.container(keyedBy: Reference.self)
        if let identity = try container.decodeIfPresent(String.self, forKey: .packageResolved) {
            self = .packageResolved(identity)
        } else {
            self = .toolchain(try container.decode(ComponentManifest.Toolchain.self, forKey: .toolchain))
        }
    }
}

extension ComponentManifest.Notice: Decodable {
    private enum Reference: String, CodingKey {
        case toolchain
    }

    public init(from decoder: any Decoder) throws {
        if let file = try? decoder.singleValueContainer().decode(String.self) {
            self = .file(file)
        } else {
            let container = try decoder.container(keyedBy: Reference.self)
            self = .toolchain(try container.decode(ComponentManifest.Toolchain.self, forKey: .toolchain))
        }
    }
}
