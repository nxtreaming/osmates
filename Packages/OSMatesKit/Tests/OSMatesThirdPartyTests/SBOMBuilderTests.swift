import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesSBOM
import OSMatesThirdParty
import Testing

// The repository's manifests and Package.resolved, with fixture crates, agents and Rust notice.
@Suite struct SBOMBuilderTests {
    static let created = Date(timeIntervalSince1970: 1_793_001_600)
    static let identifier = UUID(uuidString: "6F1C1F4E-0F1D-4A43-9D35-1F0A35A5B0A1") ?? UUID()

    static func fixture(_ path: String) throws -> URL {
        try #require(Bundle.module.url(forResource: "Fixtures/\(path)", withExtension: nil))
    }

    static func crate(_ name: String, _ version: String, _ license: String) throws -> Crate {
        let folder = try fixture("crates/\(name)-\(version)")
        return Crate(
            name: name, version: version, license: try LicenseExpression(cargo: license),
            notices: try CargoMetadata.licenseFiles(in: folder, licenseFile: nil, crate: name))
    }

    static func inputs(crates extra: [Crate] = []) throws -> SBOMBuilder.Inputs {
        let repository = ComponentManifestTests.repository
        let serde = try crate("serde", "1.0.229", "MIT OR Apache-2.0")
        let memchr = try crate("memchr", "2.8.3", "Unlicense/MIT")
        return SBOMBuilder.Inputs(
            app: .init(
                version: "0.1.0", commit: "fafaafd", license: "MIT", copyright: "Copyright © 2026 TablePro",
                supplier: "Organization: TablePro"),
            manifests: try ComponentManifest.load(from: repository.appending(path: "ThirdParty")),
            thirdParty: repository.appending(path: "ThirdParty"),
            packageResolved: try PackageResolved.decoded(
                from: Data(contentsOf: repository.appending(path: PackageResolved.path))),
            agents: try JSONDecoder().decode(
                GuestAgentManifest.self, from: Data(contentsOf: fixture("GuestAgents.json"))),
            crates: [
                .linux: [memchr, serde] + extra, .macOS: [serde],
                .windows: [serde, try crate("windows-link", "0.2.1", "MIT OR Apache-2.0")],
            ],
            toolchains: [.rust: "1.98.1", .rustLLVM: "22.1.8", .llvmMingwLLVM: "23.1.2"],
            toolchainNotices: [.rust: try fixture("COPYRIGHT-library.txt")])
    }

    // The official app's, with the pins only the private package brings, which a checkout without it lacks.
    static func officialInputs() throws -> SBOMBuilder.Inputs {
        var inputs = try Self.inputs()
        inputs.app.agreement = ComponentManifestTests.repository.appending(path: "docs/legal/eula.md")
        let missing = try PackageResolved.decoded(from: Data(contentsOf: fixture("PrivatePackage.resolved"))).pins
            .filter { inputs.packageResolved.pin($0.identity) == nil }
        inputs.packageResolved.pins += missing
        return inputs
    }

    static let builder = SBOMBuilder(uuid: { identifier }, clock: { created })

    static func bundle() throws -> SBOMBuilder.Bundle {
        try builder.bundle(inputs())
    }

    static func related(_ document: SPDXDocument, _ element: String, _ type: SPDXDocument.RelationshipType) -> Set<
        String
    > {
        Set(
            document.relationships.filter { $0.spdxElementId == element && $0.relationshipType == type }.map(
                \.relatedSpdxElement))
    }

    @Test func describesOSMatesAndItsAgents() throws {
        let document = try Self.bundle().document
        let app = try #require(document.package(OSMatesElement.app))
        let macOS = try #require(document.package(OSMatesElement.agent(.macOS)))

        #expect(Self.related(document, SPDXDocument.identifier, .describes) == [OSMatesElement.app])
        #expect(app.versionInfo == "0.1.0" && app.downloadLocation == "git+https://github.com/osmates/osmates@fafaafd")
        #expect(app.comment == "From commit fafaafd.")
        #expect(macOS.versionInfo == "0.2.0")
        // The executable's SHA-256, not the package's, which changes with every pkgbuild, so no file name.
        #expect(macOS.checksum("SHA256") == String(repeating: "4", count: 64))
        #expect(macOS.packageFileName == nil)
        let linux = try #require(document.package(OSMatesElement.agent(.linux)))
        #expect(linux.checksum("SHA256") == String(repeating: "1", count: 64))
        #expect(linux.packageFileName == "osmates-agent-linux-arm64")
        #expect(
            Self.related(document, OSMatesElement.app, .contains).isSuperset(of: [
                OSMatesElement.agent(.linux), OSMatesElement.agent(.macOS), OSMatesElement.agent(.windows),
            ]))
    }

    @Test func linksAreStaticOrDynamic() throws {
        let document = try Self.bundle().document

        #expect(
            Self.related(document, OSMatesElement.app, .staticLink)
                == [
                    "SPDXRef-Component-openssl", "SPDXRef-Component-libtpms", "SPDXRef-Component-swift-argument-parser",
                    "SPDXRef-Component-cldr", "SPDXRef-Component-swift-nio",
                    "SPDXRef-Component-swift-nio-transport-services",
                    "SPDXRef-Component-swift-atomics", "SPDXRef-Component-swift-collections",
                    "SPDXRef-Component-swift-system", "SPDXRef-Component-swift-certificates",
                    "SPDXRef-Component-swift-asn1", "SPDXRef-Component-swift-crypto", "SPDXRef-Component-boringssl",
                    "SPDXRef-Component-virglrenderer", "SPDXRef-Component-libepoxy", "SPDXRef-Component-musl",
                    "SPDXRef-Component-venus-protocol", "SPDXRef-Component-directx-native",
                    "SPDXRef-Component-hummingbird",
                    "SPDXRef-Component-swift-async-algorithms",
                    "SPDXRef-Component-swift-distributed-tracing",
                    "SPDXRef-Component-swift-http-structured-headers",
                    "SPDXRef-Component-swift-http-types",
                    "SPDXRef-Component-swift-log",
                    "SPDXRef-Component-swift-metrics",
                    "SPDXRef-Component-swift-nio-extras",
                    "SPDXRef-Component-swift-openapi-hummingbird",
                    "SPDXRef-Component-swift-openapi-runtime",
                    "SPDXRef-Component-swift-service-context",
                    "SPDXRef-Component-swift-service-lifecycle",
                ])
        #expect(
            Self.related(document, OSMatesElement.app, .dynamicLink)
                == [
                    "SPDXRef-Component-sparkle", "SPDXRef-Component-angle", "SPDXRef-Component-mesa",
                    "SPDXRef-Component-vulkan-loader", "SPDXRef-Component-dxmt", "SPDXRef-Component-llvm",
                    "SPDXRef-Component-directx-native",
                ])
        #expect(
            Self.related(document, OSMatesElement.agent(.linux), .staticLink) == [
                "SPDXRef-Component-rust-std", "SPDXRef-Component-musl", "SPDXRef-Component-llvm-libunwind-22.1.8",
                "SPDXRef-Component-llvm-compiler-rt-22.1.8", "SPDXRef-Crate-memchr-2.8.3",
                "SPDXRef-Crate-serde-1.0.229", "SPDXRef-Component-zmij", "SPDXRef-Component-glibc",
                "SPDXRef-Component-pipewire",
            ])
        #expect(
            Self.related(document, OSMatesElement.agent(.windows), .staticLink) == [
                "SPDXRef-Component-rust-std", "SPDXRef-Component-mingw-w64-runtime",
                "SPDXRef-Component-llvm-libunwind-23.1.2", "SPDXRef-Component-llvm-compiler-rt-22.1.8",
                "SPDXRef-Component-llvm-compiler-rt-23.1.2", "SPDXRef-Crate-serde-1.0.229",
                "SPDXRef-Crate-windows-link-0.2.1", "SPDXRef-Component-zmij",
            ])
        #expect(
            Self.related(document, OSMatesElement.agent(.macOS), .staticLink) == [
                "SPDXRef-Component-rust-std", "SPDXRef-Component-llvm-compiler-rt-22.1.8",
                "SPDXRef-Crate-serde-1.0.229", "SPDXRef-Component-zmij",
            ])
        let libunwind = document.packages.filter { $0.name == "LLVM libunwind" }
        #expect(libunwind.map(\.versionInfo) == ["22.1.8", "23.1.2"])
        #expect(document.package("SPDXRef-Component-rust-std")?.versionInfo == "1.98.1")
        let mingw = try #require(document.package("SPDXRef-Component-mingw-w64-runtime"))
        #expect(mingw.versionInfo == "57b595039040eaa15bece85b7cc71d952281b269")
        #expect(mingw.purl == "pkg:github/mingw-w64/mingw-w64@57b595039040eaa15bece85b7cc71d952281b269")
        #expect(
            document.package("SPDXRef-Component-sparkle")?.purl == "pkg:swift/github.com/sparkle-project/Sparkle@2.11.1"
        )
        #expect(document.package("SPDXRef-Crate-memchr-2.8.3")?.licenseDeclared == "Unlicense OR MIT")
    }

    @Test func theAnswerDiscIsGeneratedAndContainsItsComponents() throws {
        let document = try Self.bundle().document

        #expect(Self.related(document, OSMatesElement.app, .generates) == [OSMatesElement.answerDisc])
        #expect(
            Self.related(document, OSMatesElement.answerDisc, .contains)
                == ["SPDXRef-Component-virtio-win", "SPDXRef-Component-winfsp", OSMatesElement.agent(.windows)])
    }

    @Test func edk2IsARuntimeDependencyWithoutAVersion() throws {
        let document = try Self.bundle().document
        let edk2 = try #require(document.package("SPDXRef-Component-edk2"))

        #expect(edk2.versionInfo == nil)
        #expect(edk2.purl == "pkg:deb/debian/qemu-efi-aarch64?arch=all&distro=debian-13")
        #expect(
            document.relationships.contains(.init("SPDXRef-Component-edk2", .runtimeDependencyOf, OSMatesElement.app)))
    }

    // OSMates supplies the fork it builds, which comes from upstream and descends from upstream's commit; the window
    // lists the fork alone (ADR-0183).
    @Test(arguments: [
        ("mesa", "https://gitlab.freedesktop.org/mesa/mesa"),
        ("virglrenderer", "https://gitlab.freedesktop.org/virgl/virglrenderer"),
    ])
    func aForkDescendsFromItsUpstreamCommit(id: String, upstreamRepository: String) throws {
        let document = try Self.bundle().document
        let manifest = try ComponentManifestTests.manifest(id)
        let fork = try #require(manifest.fork)
        guard case .fixed(let commit) = manifest.version else {
            Issue.record("\(id)'s manifest names no commit")
            return
        }
        let package = try #require(document.package("SPDXRef-Component-\(id)"))
        let upstream = try #require(document.package("SPDXRef-Upstream-\(id)"))

        #expect(package.versionInfo == commit && package.purl == "pkg:github/osmates/\(id)@\(commit)")
        #expect(package.supplier == "Organization: TablePro" && package.originator == "Organization: freedesktop.org")
        #expect(package.downloadLocation == "https://github.com/osmates/\(id)/archive/\(commit).tar.gz")
        #expect(package.checksum("SHA256") == manifest.source?.sha256)
        #expect(package.comment?.contains(fork.upstream.commit) == true)
        #expect(Self.related(document, package.spdxID, .descendantOf) == [upstream.spdxID])
        #expect(upstream.versionInfo == fork.upstream.commit && upstream.supplier == "Organization: freedesktop.org")
        #expect(upstream.originator == nil && upstream.primaryPackagePurpose == "SOURCE")
        #expect(upstream.downloadLocation == "git+\(upstreamRepository)@\(fork.upstream.commit)")
        #expect(upstream.purl == "pkg:generic/\(id)@\(fork.upstream.commit)")
        #expect(upstream.licenseDeclared == package.licenseDeclared)
        #expect(document.relationships.filter { $0.relatedSpdxElement == upstream.spdxID }.count == 1)
        #expect(
            Set(document.packages.filter { $0.originator != nil }.map(\.spdxID))
                == ["SPDXRef-Component-dxmt", "SPDXRef-Component-mesa", "SPDXRef-Component-virglrenderer"])
        let listed = Acknowledgments(document: document, folder: FileManager.default.temporaryDirectory).components
        #expect(listed.contains { $0.id == package.spdxID } && !listed.contains { $0.id == upstream.spdxID })
    }

    @Test func everyPackageHasFilesAnalyzedFalse() throws {
        let document = try Self.bundle().document

        #expect(!document.packages.isEmpty)
        #expect(document.packages.allSatisfy { !$0.filesAnalyzed })
    }

    @Test func noticesDocumentTheirPackages() throws {
        let bundle = try Self.bundle()
        let document = bundle.document

        for file in document.files {
            let path = String(file.fileName.dropFirst(2))
            let data = try Data(contentsOf: try #require(bundle.files[path]))
            #expect(file.checksum("SHA1") == Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined())
            #expect(file.checksum("SHA256") == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
            #expect(!Self.related(document, file.spdxID, .documentationOf).isEmpty, "\(file.fileName)")
        }
        #expect(
            Self.related(document, "SPDXRef-File-llvm-libunwind-LICENSE.TXT", .documentationOf) == [
                "SPDXRef-Component-llvm-libunwind-22.1.8", "SPDXRef-Component-llvm-libunwind-23.1.2",
            ])
        #expect(bundle.files["rust-std/COPYRIGHT-library.txt"] != nil)
        #expect(bundle.files["crates/memchr-2.8.3/UNLICENSE"] != nil)
        #expect(
            document.hasExtractedLicensingInfos.map(\.licenseId).sorted() == [
                "LicenseRef-Unicode-ConvertUTF", "LicenseRef-edk2-debian", "LicenseRef-libtpms-TCG",
                "LicenseRef-mingw-w64-runtime",
            ])
    }

    @Test func eachBuildGetsANewNamespace() throws {
        let inputs = try Self.inputs()
        let first = try SBOMBuilder().bundle(inputs).document
        let second = try SBOMBuilder().bundle(inputs).document

        #expect(first.documentNamespace != second.documentNamespace)
        #expect(first.packages == second.packages && first.relationships == second.relationships)
        #expect(try Self.builder.bundle(inputs).document.encoded() == Self.builder.bundle(inputs).document.encoded())
        #expect(
            try Self.bundle().document.documentNamespace
                == "https://osmates.com/spdx/OSMates-0.1.0-6f1c1f4e-0f1d-4a43-9d35-1f0a35a5b0a1")
    }

    @Test func usesTheLicenseOfDecisionOne() throws {
        let document = try Self.bundle().document

        #expect(document.package(OSMatesElement.app)?.licenseDeclared == "MIT")
        #expect(document.package(OSMatesElement.app)?.copyrightText == "Copyright © 2026 TablePro")
    }

    // The official app carries the private package, which its license agreement covers with the app as a whole; the
    // guest agents stay MIT, and the release's disk image declares what the app does (ADR-0164 point 17).
    @Test func theOfficialAppDeclaresItsLicenseAgreement() throws {
        var inputs = try Self.officialInputs()
        let agreement = try #require(inputs.app.agreement)
        let document = try Self.builder.bundle(inputs).document

        let declared = "MIT AND LicenseRef-OSMates-License-Agreement"
        #expect(document.package(OSMatesElement.app)?.licenseDeclared == declared)
        #expect(document.package(OSMatesElement.agent(.linux))?.licenseDeclared == "MIT")
        let text = try #require(
            document.hasExtractedLicensingInfos.first { $0.licenseId == SBOMBuilder.agreementLicense })
        #expect(text.extractedText == (try String(contentsOf: agreement, encoding: .utf8)))
        #expect(text.extractedText.hasPrefix("# OSMates License Agreement"))

        let folder = FileManager.default.temporaryDirectory.appending(path: "release-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let dmg = folder.appending(path: "OSMates-1.0.0.dmg")
        try Data("a disk image".utf8).write(to: dmg)
        let release = try Self.builder.release(
            of: document, diskImage: dmg, sources: [],
            downloads: try #require(URL(string: "https://github.com/osmates/osmates/releases/download/v1.0.0/")))
        #expect(release.package(OSMatesElement.diskImage)?.licenseDeclared == declared)

        inputs.app.agreement = folder.appending(path: "missing.md")
        #expect(throws: ThirdPartyError.self) { try Self.builder.bundle(inputs) }
    }

    // Only the official app's private package links the account client's transport (ADR-0212).
    @Test func officialAppOnlyComponentsNeedTheAgreement() throws {
        let only: Set = ["SPDXRef-Component-swift-openapi-urlsession"]
        let folder = "swift-openapi-urlsession/"
        let fromSource = try Self.bundle()
        let official = try Self.builder.bundle(Self.officialInputs())

        #expect(Set(fromSource.document.packages.map(\.spdxID)).isDisjoint(with: only))
        #expect(!fromSource.files.keys.contains { $0.hasPrefix(folder) })
        let linked = Self.related(official.document, OSMatesElement.app, .staticLink)
        #expect(linked.isSuperset(of: only))
        #expect(linked.subtracting(only) == Self.related(fromSource.document, OSMatesElement.app, .staticLink))
        #expect(official.files["\(folder)LICENSE.txt"] != nil && official.files["\(folder)NOTICE.txt"] != nil)
        let transport = official.document.package("SPDXRef-Component-swift-openapi-urlsession")
        #expect(transport?.licenseDeclared == "Apache-2.0")
    }

    @Test func theMacsDocumentLeavesOutWhatOnlyThePhonesAppLinks() throws {
        let id = "swift-http-structured-headers"
        var inputs = try Self.officialInputs()
        #expect(try Self.builder.bundle(inputs).document.package("SPDXRef-Component-\(id)") != nil)

        let index = try #require(inputs.manifests.firstIndex { $0.id == id })
        inputs.manifests[index].usage = [.linkedIntoMobileApp]
        let bundle = try Self.builder.bundle(inputs)
        #expect(bundle.document.package("SPDXRef-Component-\(id)") == nil)
        #expect(!bundle.files.keys.contains { $0.hasPrefix("\(id)/") })
    }

    // A checkout without the private package resolves none of the pins only that package brings.
    @Test func aBuildFromSourceNeedsNoPinOfThePrivatePackage() throws {
        var inputs = try Self.inputs()
        let officialOnly = Set(
            inputs.manifests.filter(\.officialAppOnly).compactMap(ComponentManifestTests.pinIdentity))
        inputs.packageResolved.pins.removeAll { officialOnly.contains($0.identity) }

        #expect(try Self.builder.bundle(inputs).document == Self.bundle().document)
        inputs.app.agreement = ComponentManifestTests.repository.appending(path: "docs/legal/eula.md")
        #expect(throws: ThirdPartyError.missingVersion("Swift OpenAPI URLSession Transport")) {
            try Self.builder.bundle(inputs)
        }
    }

    @Test func refusesAComponentOutsideThePolicy() throws {
        let gpl = Crate(
            name: "copyleft", version: "1.0.0", license: try LicenseExpression(parsing: "GPL-3.0-only"),
            notices: try Self.crate("serde", "1.0.229", "MIT").notices)

        #expect(
            throws: ThirdPartyError.licenseOutsidePolicy(
                package: "copyleft 1.0.0", expression: "GPL-3.0-only", relationship: "STATIC_LINK")
        ) {
            try Self.builder.bundle(Self.inputs(crates: [gpl]))
        }
    }

    @Test func refusesAnEmptyToolchainVersion() throws {
        var inputs = try Self.inputs()
        inputs.toolchains[.llvmMingwLLVM] = ""

        #expect(throws: ThirdPartyError.missingInput("the llvm-mingw-llvm version")) {
            try Self.builder.bundle(inputs)
        }
    }

    @Test func spellsLicensesAsThePolicyDoes() throws {
        let lower = Crate(
            name: "lower", version: "1.0.0", license: try LicenseExpression(cargo: "mit/apache-2.0"),
            notices: try Self.crate("serde", "1.0.229", "MIT").notices)

        let document = try Self.builder.bundle(Self.inputs(crates: [lower])).document

        #expect(document.package("SPDXRef-Crate-lower-1.0.0")?.licenseDeclared == "MIT OR Apache-2.0")
    }

    @Test func roundTripsThroughTheReader() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "acknowledgments-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let inputs = try Self.inputs()
        try Self.builder.bundle(inputs).write(to: folder)

        let acknowledgments = try Acknowledgments(contentsOf: folder)
        let byName = Dictionary(grouping: acknowledgments.components, by: \.name)

        #expect(byName["OpenSSL libcrypto"]?.first?.usages == [.linkedIntoOSMates])
        #expect(byName["Sparkle"]?.first?.usages == [.loadedByOSMates])
        #expect(byName["Microsoft Secure Boot objects"]?.first?.usages == [.inOSMates])
        #expect(byName["WinFsp"]?.first?.usages == [.onAnswerDisc])
        #expect(byName["virtio-win"]?.first?.section == .answerDisc)
        #expect(byName["EDK2 (Debian trixie's qemu-efi-aarch64)"]?.first?.usages == [.downloadedOnFirstUse])
        #expect(byName["musl"]?.first?.usages == [.linkedIntoOSMates, .linkedIntoAgent(.linux)])
        #expect(byName["LLVM libunwind"]?.count == 2)
        #expect(
            byName["serde"]?.first?.usages == [
                .linkedIntoAgent(.linux), .linkedIntoAgent(.macOS), .linkedIntoAgent(.windows),
            ])
        #expect(
            Set(acknowledgments.components.map(\.name)).isSuperset(
                of: inputs.manifests.filter { !$0.officialAppOnly && $0.usage != [.linkedIntoMobileApp] }.map(
                    \.name)))
        for component in acknowledgments.components {
            #expect(!(try acknowledgments.notices(of: component)).isEmpty, "\(component.name)")
        }
        let winFsp = try #require(byName["WinFsp"]?.first)
        #expect(winFsp.copyright == "WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos")
        #expect(winFsp.homepage == URL(string: "https://github.com/winfsp/winfsp"))
    }

    @Test func releaseDocumentWrapsTheDiskImage() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "release-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let dmg = folder.appending(path: "OSMates-0.1.0.dmg")
        try Data("a disk image".utf8).write(to: dmg)
        let source = folder.appending(path: "winfsp-2.2-source.tar.gz")
        try Data("WinFsp's source".utf8).write(to: source)
        var winFsp = try #require(try Self.inputs().manifests.first { $0.id == "winfsp" })
        winFsp.sourceArchive?.sha256 = SHA256.hash(data: Data("WinFsp's source".utf8)).map {
            String(format: "%02x", $0)
        }.joined()
        let bundle = try Self.bundle().document
        let later = SBOMBuilder(uuid: { UUID() }, clock: { Self.created.addingTimeInterval(60) })

        let release = try later.release(
            of: bundle, diskImage: dmg, sources: [(winFsp, source)],
            downloads: try #require(URL(string: "https://github.com/osmates/osmates/releases/download/v0.1.0-beta.1/")))

        let image = try #require(release.package(OSMatesElement.diskImage))
        #expect(
            image.checksum("SHA256")
                == SHA256.hash(data: Data("a disk image".utf8)).map { String(format: "%02x", $0) }.joined())
        #expect(
            image.downloadLocation
                == "https://github.com/osmates/osmates/releases/download/v0.1.0-beta.1/OSMates-0.1.0.dmg")
        #expect(Self.related(release, SPDXDocument.identifier, .describes) == [OSMatesElement.diskImage])
        #expect(Self.related(release, OSMatesElement.diskImage, .contains) == [OSMatesElement.app])
        #expect(Self.related(release, "SPDXRef-Component-winfsp", .distributionArtifact) == ["SPDXRef-Source-winfsp"])
        let archive = try #require(release.package("SPDXRef-Source-winfsp"))
        #expect(archive.packageFileName == "winfsp-2.2-source.tar.gz")
        #expect(
            archive.downloadLocation
                == "https://github.com/osmates/osmates/releases/download/v0.1.0-beta.1/winfsp-2.2-source.tar.gz")
        #expect(archive.comment?.contains("ada6de157df4fa99f5a866b6ac7af66918d6d838") == true)
        #expect(release.documentNamespace != bundle.documentNamespace)
        #expect(release.creationInfo.created == Self.created.addingTimeInterval(60))
        #expect(release.files.allSatisfy { $0.fileName.hasPrefix("./OSMates.app/Contents/Resources/Acknowledgments/") })
    }

    @Test func refusesASourceArchiveOfOtherBytes() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "release-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let dmg = folder.appending(path: "OSMates-0.1.0.dmg")
        try Data("a disk image".utf8).write(to: dmg)
        let source = folder.appending(path: "winfsp-2.2-source.tar.gz")
        try Data("other bytes".utf8).write(to: source)
        let winFsp = try #require(try Self.inputs().manifests.first { $0.id == "winfsp" })

        #expect(throws: ThirdPartyError.self) {
            try Self.builder.release(
                of: Self.bundle().document, diskImage: dmg, sources: [(winFsp, source)],
                downloads: try #require(
                    URL(string: "https://github.com/osmates/osmates/releases/download/v0.1.0-beta.1/")))
        }
    }
}
