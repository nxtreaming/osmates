import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesSBOM

// A build's SPDX document with its notices, and a release's around the disk image, both held to the policy (ADR-0087).
public struct SBOMBuilder: Sendable {
    public static let namespacePrefix = "https://osmates.com/spdx/"
    public static let creator = "Tool: osmates-sbom"
    // The official app's license agreement, docs/legal/eula.md (ADR-0164 point 17).
    public static let agreementLicense = "LicenseRef-OSMates-License-Agreement"

    public struct App: Hashable, Sendable {
        public var version: String
        public var commit: String?
        // The source's, which the guest agents keep.
        public var license: String
        public var copyright: String
        // SPDX's "Person: <name>" or "Organization: <name>".
        public var supplier: String
        // The license agreement's text, for a build that carries the official app's private package, which the
        // agreement covers with the app as a whole.
        public var agreement: URL?

        public init(
            version: String, commit: String?, license: String, copyright: String, supplier: String,
            agreement: URL? = nil
        ) {
            self.version = version
            self.commit = commit
            self.license = license
            self.copyright = copyright
            self.supplier = supplier
            self.agreement = agreement
        }

        public var licenseDeclared: String {
            agreement == nil ? license : "\(license) AND \(SBOMBuilder.agreementLicense)"
        }
    }

    public struct Inputs: Sendable {
        public var app: App
        public var manifests: [ComponentManifest]
        public var thirdParty: URL
        public var packageResolved: PackageResolved
        public var agents: GuestAgentManifest
        public var crates: [GuestOperatingSystem: [Crate]]
        public var toolchains: [ComponentManifest.Toolchain: String]
        public var toolchainNotices: [ComponentManifest.Toolchain: URL]

        public init(
            app: App, manifests: [ComponentManifest], thirdParty: URL, packageResolved: PackageResolved,
            agents: GuestAgentManifest, crates: [GuestOperatingSystem: [Crate]],
            toolchains: [ComponentManifest.Toolchain: String], toolchainNotices: [ComponentManifest.Toolchain: URL]
        ) {
            self.app = app
            self.manifests = manifests
            self.thirdParty = thirdParty
            self.packageResolved = packageResolved
            self.agents = agents
            self.crates = crates
            self.toolchains = toolchains
            self.toolchainNotices = toolchainNotices
        }
    }

    // The document and the notice files it names, by their path in the acknowledgments' folder.
    public struct Bundle: Sendable {
        public var document: SPDXDocument
        public var files: [String: URL]

        public func write(to folder: URL) throws {
            let manager = FileManager.default
            if manager.fileExists(atPath: folder.path) {
                try manager.removeItem(at: folder)
            }
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            for (path, source) in files.sorted(by: { $0.key < $1.key }) {
                let destination = folder.appending(path: path)
                try manager.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.copyItem(at: source, to: destination)
            }
            try document.encoded().write(to: folder.appending(path: Acknowledgments.documentName), options: .atomic)
        }
    }

    public let policy: LicensePolicy
    private let uuid: @Sendable () -> UUID
    private let clock: @Sendable () -> Date

    public init(
        policy: LicensePolicy = .osmates, uuid: @escaping @Sendable () -> UUID = { UUID() },
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.policy = policy
        self.uuid = uuid
        self.clock = clock
    }

    public func bundle(_ inputs: Inputs) throws -> Bundle {
        var writer = Writer(app: inputs.app, policy: policy)
        try writer.describeApp()
        for entry in inputs.agents.agents.sorted(by: { $0.system.rawValue < $1.system.rawValue }) {
            writer.addAgent(entry)
        }
        writer.addAnswerDisc()
        for manifest in inputs.manifests where inputs.app.agreement != nil || !manifest.officialAppOnly {
            try writer.add(manifest, inputs: inputs)
        }
        for system in [GuestOperatingSystem.linux, .macOS, .windows] {
            for crate in inputs.crates[system] ?? [] {
                try writer.add(crate, linkedInto: system)
            }
        }
        let document = SPDXDocument(
            name: "OSMates \(inputs.app.version)", namespace: namespace(inputs.app.version),
            creationInfo: .init(created: clock(), creators: [Self.creator], licenseListVersion: "3.29"),
            packages: writer.packages, files: writer.files, relationships: writer.relationships,
            extractedLicenses: writer.extractedLicenses)
        try policy.check(document)
        return Bundle(document: document, files: writer.copies)
    }

    // The notices are read inside the image, and each source archive sits beside it at `downloads`.
    public func release(
        of bundle: SPDXDocument, diskImage: URL, sources: [(manifest: ComponentManifest, archive: URL)],
        downloads: URL
    ) throws -> SPDXDocument {
        guard let app = bundle.package(OSMatesElement.app), let version = app.versionInfo else {
            throw ThirdPartyError.missingInput("the app's package in its document")
        }
        var document = bundle
        document.name = diskImage.lastPathComponent
        document.documentNamespace = namespace(version)
        document.creationInfo = .init(created: clock(), creators: [Self.creator], licenseListVersion: "3.29")
        let inBundle = "./OSMates.app/Contents/Resources/Acknowledgments/"
        document.files = bundle.files.map { file in
            var file = file
            file.fileName = inBundle + file.fileName.dropFirst(2)
            return file
        }
        document.packages.append(
            SPDXDocument.Package(
                spdxID: OSMatesElement.diskImage, name: "OSMates disk image", versionInfo: version,
                packageFileName: diskImage.lastPathComponent, supplier: app.supplier,
                downloadLocation: downloads.appending(path: diskImage.lastPathComponent).absoluteString,
                checksums: try Self.checksums(of: diskImage), licenseDeclared: app.licenseDeclared,
                copyrightText: app.copyrightText, primaryPackagePurpose: "ARCHIVE"))
        document.relationships.removeAll {
            $0.spdxElementId == SPDXDocument.identifier && $0.relationshipType == .describes
        }
        document.relationships.insert(
            .init(SPDXDocument.identifier, .describes, OSMatesElement.diskImage), at: 0)
        document.relationships.append(.init(OSMatesElement.diskImage, .contains, OSMatesElement.app))
        for (manifest, archive) in sources {
            guard let archiveFacts = manifest.sourceArchive else {
                throw ThirdPartyError.missingInput("the source archive of \(manifest.id)")
            }
            let component = Writer.componentID(manifest.id, version: nil)
            guard let package = document.package(component) else {
                throw ThirdPartyError.missingInput("\(manifest.name) in the build's document")
            }
            let checksums = try Self.checksums(of: archive)
            guard checksums.contains(.sha256(archiveFacts.sha256)) else {
                throw ThirdPartyError.invalidManifest(
                    manifest.id, "\(archive.lastPathComponent) is not the source archive its SHA-256 names")
            }
            let source = SPDXDocument.identifier("Source", manifest.id)
            document.packages.append(
                SPDXDocument.Package(
                    spdxID: source, name: "\(manifest.name) source", versionInfo: package.versionInfo,
                    packageFileName: archiveFacts.name, supplier: package.supplier,
                    downloadLocation: downloads.appending(path: archiveFacts.name).absoluteString,
                    checksums: checksums, homepage: package.homepage, licenseDeclared: package.licenseDeclared,
                    copyrightText: package.copyrightText,
                    comment: "An archive of commit \(archiveFacts.commit), from \(archiveFacts.url.absoluteString).",
                    primaryPackagePurpose: "SOURCE"))
            document.relationships.append(.init(component, .distributionArtifact, source))
        }
        try policy.check(document)
        return document
    }

    private func namespace(_ version: String) -> String {
        Self.namespacePrefix + "OSMates-\(version)-\(uuid().uuidString.lowercased())"
    }

    static func checksums(of url: URL) throws -> [SPDXDocument.Checksum] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return [.sha1(Insecure.SHA1.hash(data: data).hex), .sha256(SHA256.hash(data: data).hex)]
    }
}

// Collects the packages, files and relationships of a build's document in a fixed order.
private struct Writer {
    let app: SBOMBuilder.App
    let policy: LicensePolicy
    var packages: [SPDXDocument.Package] = []
    var files: [SPDXDocument.File] = []
    var relationships: [SPDXDocument.Relationship] = []
    var extractedLicenses: [SPDXDocument.ExtractedLicense] = []
    var copies: [String: URL] = [:]

    init(app: SBOMBuilder.App, policy: LicensePolicy) {
        self.app = app
        self.policy = policy
    }

    static func componentID(_ id: String, version: String?) -> String {
        if let version {
            SPDXDocument.identifier("Component", id, version)
        } else {
            SPDXDocument.identifier("Component", id)
        }
    }

    mutating func describeApp() throws {
        let source = app.commit.map { "git+https://github.com/osmates/osmates@\($0)" } ?? SPDXDocument.noAssertion
        packages.append(
            .init(
                spdxID: OSMatesElement.app, name: "OSMates", versionInfo: app.version, supplier: app.supplier,
                downloadLocation: source, homepage: "https://osmates.com", licenseDeclared: app.licenseDeclared,
                copyrightText: app.copyright,
                comment: app.commit.map { "From commit \($0)." },
                externalRefs: [.purl("pkg:generic/osmates@\(app.version)")], primaryPackagePurpose: "APPLICATION"))
        relationships.append(.init(SPDXDocument.identifier, .describes, OSMatesElement.app))
        if let agreement = app.agreement {
            guard FileManager.default.fileExists(atPath: agreement.path) else {
                throw ThirdPartyError.missingNotice(agreement.path)
            }
            extractedLicenses.append(
                .init(
                    licenseId: SBOMBuilder.agreementLicense,
                    extractedText: Acknowledgments.Notice.text(try Data(contentsOf: agreement)),
                    name: "OSMates License Agreement"))
        }
    }

    // A macOS package's SHA-256 changes with every pkgbuild, so only an executable is named as a file (ADR-0040).
    mutating func addAgent(_ entry: GuestAgentManifest.Entry) {
        let system =
            switch entry.system {
            case .linux: "Linux"
            case .macOS: "macOS"
            case .windows: "Windows"
            case .freeBSD: "FreeBSD"
            }
        let identifier = OSMatesElement.agent(entry.system)
        packages.append(
            .init(
                spdxID: identifier, name: "OSMates guest agent for \(system)", versionInfo: entry.version,
                packageFileName: entry.sha256 == entry.agentSHA256.hex ? entry.file : nil, supplier: app.supplier,
                checksums: [.sha256(entry.agentSHA256.hex)],
                licenseDeclared: app.license, copyrightText: app.copyright,
                comment: "The checksum is the agent executable's, its build.", primaryPackagePurpose: "APPLICATION"))
        relationships.append(.init(OSMatesElement.app, .contains, identifier))
        if entry.system == .windows {
            relationships.append(.init(OSMatesElement.answerDisc, .contains, identifier))
        }
    }

    mutating func addAnswerDisc() {
        packages.append(
            .init(
                spdxID: OSMatesElement.answerDisc, name: "Windows answer disc", supplier: app.supplier,
                comment: "The disc OSMates writes for each new Windows machine's setup.", primaryPackagePurpose: "OTHER"
            ))
        relationships.append(.init(OSMatesElement.app, .generates, OSMatesElement.answerDisc))
    }

    mutating func add(_ manifest: ComponentManifest, inputs: SBOMBuilder.Inputs) throws {
        var versions: [String?] = []
        var usages: [String?: [ComponentManifest.Usage]] = [:]
        for usage in manifest.usage {
            let version = try resolve(manifest.version(for: usage), of: manifest, inputs: inputs)
            if !versions.contains(version) {
                versions.append(version)
            }
            usages[version, default: []].append(usage)
        }
        let notices = try manifest.notices.map { notice -> (path: String, source: URL) in
            switch notice {
            case .file(let name):
                return ("\(manifest.id)/\(name)", inputs.thirdParty.appending(path: "\(manifest.id)/\(name)"))
            case .toolchain(let toolchain):
                guard let source = inputs.toolchainNotices[toolchain] else {
                    throw ThirdPartyError.missingInput("the \(toolchain.rawValue) toolchain's notice")
                }
                return ("\(manifest.id)/\(source.lastPathComponent)", source)
            }
        }
        let fileIDs = try notices.map { try addFile($0.path, from: $0.source) }
        let license = policy.canonical(manifest.license)
        try addTexts(for: license, name: manifest.name, notices: notices.map(\.source))
        let upstream = manifest.fork.map { addUpstream(of: manifest, $0, license: license) }
        for version in versions {
            let identifier = Self.componentID(manifest.id, version: versions.count > 1 ? version : nil)
            packages.append(
                .init(
                    spdxID: identifier, name: manifest.name, versionInfo: version,
                    packageFileName: manifest.source?.sha256 == nil ? nil : manifest.source?.url.lastPathComponent,
                    supplier: manifest.supplier, originator: manifest.fork?.upstream.supplier,
                    downloadLocation: (manifest.source?.url ?? manifest.homepage).absoluteString,
                    checksums: manifest.source?.sha256.map { [.sha256($0)] },
                    homepage: manifest.homepage.absoluteString,
                    licenseDeclared: license.description, licenseComments: manifest.licenseComments,
                    copyrightText: manifest.copyright,
                    comment: manifest.fork.map {
                        "OSMates' fork: branch \($0.branch) of \($0.repository.absoluteString), on \($0.upstream.branch) "
                            + "at \($0.upstream.commit) with OSMates' commits."
                    },
                    externalRefs: [.purl(Self.purl(manifest.purl, version: version))]))
            if let upstream {
                relationships.append(.init(identifier, .descendantOf, upstream))
            }
            for fileID in fileIDs {
                relationships.append(.init(fileID, .documentationOf, identifier))
            }
            for usage in usages[version] ?? [] {
                switch usage {
                case .linkedIntoOSMates: relationships.append(.init(OSMatesElement.app, .staticLink, identifier))
                case .loadedByOSMates: relationships.append(.init(OSMatesElement.app, .dynamicLink, identifier))
                case .inOSMates: relationships.append(.init(OSMatesElement.app, .contains, identifier))
                case .onAnswerDisc: relationships.append(.init(OSMatesElement.answerDisc, .contains, identifier))
                case .downloadedOnFirstUse:
                    relationships.append(.init(identifier, .runtimeDependencyOf, OSMatesElement.app))
                case .linkedIntoAgent(let systems, _):
                    for system in systems {
                        relationships.append(.init(OSMatesElement.agent(system), .staticLink, identifier))
                    }
                }
            }
        }
    }

    // The upstream commit a fork is on, which OSMates does not carry, so the window does not list it (ADR-0183).
    private mutating func addUpstream(
        of manifest: ComponentManifest, _ fork: ComponentManifest.Fork, license: LicenseExpression
    ) -> String {
        let identifier = SPDXDocument.identifier("Upstream", manifest.id)
        let upstream = fork.upstream
        packages.append(
            .init(
                spdxID: identifier, name: manifest.name, versionInfo: upstream.commit, supplier: upstream.supplier,
                downloadLocation: "git+\(upstream.repository.absoluteString)@\(upstream.commit)",
                homepage: manifest.homepage.absoluteString, licenseDeclared: license.description,
                copyrightText: manifest.copyright,
                externalRefs: [.purl(Self.purl(upstream.purl, version: upstream.commit))],
                primaryPackagePurpose: "SOURCE"))
        return identifier
    }

    mutating func add(_ crate: Crate, linkedInto system: GuestOperatingSystem) throws {
        let identifier = SPDXDocument.identifier("Crate", crate.name, crate.version)
        if !packages.contains(where: { $0.spdxID == identifier }) {
            let folder = "crates/\(crate.name)-\(crate.version)"
            let fileIDs = try crate.notices.map { try addFile("\(folder)/\($0.lastPathComponent)", from: $0) }
            let license = policy.canonical(crate.license)
            try addTexts(for: license, name: crate.name, notices: crate.notices)
            packages.append(
                .init(
                    spdxID: identifier, name: crate.name, versionInfo: crate.version,
                    supplier: SPDXDocument.noAssertion,
                    downloadLocation:
                        "https://static.crates.io/crates/\(crate.name)/\(crate.name)-\(crate.version).crate",
                    homepage: "https://crates.io/crates/\(crate.name)", licenseDeclared: license.description,
                    copyrightText: SPDXDocument.noAssertion,
                    externalRefs: [.purl("pkg:cargo/\(crate.name)@\(crate.version)")]))
            for fileID in fileIDs {
                relationships.append(.init(fileID, .documentationOf, identifier))
            }
        }
        relationships.append(.init(OSMatesElement.agent(system), .staticLink, identifier))
    }

    private func resolve(
        _ version: ComponentManifest.Version?, of manifest: ComponentManifest, inputs: SBOMBuilder.Inputs
    ) throws -> String? {
        switch version {
        case nil: return nil
        case .fixed(let fixed): return fixed
        case .packageResolved(let identity):
            guard let pin = inputs.packageResolved.pin(identity), let version = pin.state.version ?? pin.state.revision
            else { throw ThirdPartyError.missingVersion(manifest.name) }
            return version
        case .toolchain(let toolchain):
            guard let version = inputs.toolchains[toolchain], !version.isEmpty else {
                throw ThirdPartyError.missingInput("the \(toolchain.rawValue) version")
            }
            return version
        }
    }

    // One SPDX File per notice, which every package of its component documents.
    private mutating func addFile(_ path: String, from source: URL) throws -> String {
        let identifier = SPDXDocument.identifier("File", path)
        if files.contains(where: { $0.spdxID == identifier }) {
            return identifier
        }
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw ThirdPartyError.missingNotice(source.path)
        }
        files.append(.init(spdxID: identifier, fileName: "./\(path)", checksums: try SBOMBuilder.checksums(of: source)))
        copies[path] = source
        return identifier
    }

    // A LicenseRef's text is the component's notices, as SPDX 2.3 annex D takes custom terms whole.
    private mutating func addTexts(for license: LicenseExpression, name: String, notices: [URL]) throws {
        for reference in license.licenseReferences.sorted()
        where !extractedLicenses.contains(where: { $0.licenseId == reference }) {
            let text = try notices.map { Acknowledgments.Notice.text(try Data(contentsOf: $0)) }
                .joined(separator: "\n\n")
            extractedLicenses.append(.init(licenseId: reference, extractedText: text, name: "\(name) license"))
        }
    }

    // The version goes before any qualifier or subpath, unless the manifest's package URL names one already.
    static func purl(_ base: String, version: String?) -> String {
        guard let version, !base.contains("@") else { return base }
        let end = base.firstIndex { $0 == "?" || $0 == "#" } ?? base.endIndex
        return base[..<end] + "@\(version)" + base[end...]
    }
}

extension Digest {
    fileprivate var hex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
