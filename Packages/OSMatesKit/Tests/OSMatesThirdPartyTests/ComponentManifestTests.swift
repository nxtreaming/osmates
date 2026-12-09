import CryptoKit
import Foundation
import OSMatesThirdParty
import Testing

// The repository's own ThirdParty folder, read through #filePath as WindowsDriverTests reads it.
@Suite struct ComponentManifestTests {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let thirdParty = repository.appending(path: "ThirdParty")

    static func manifests() throws -> [ComponentManifest] {
        try ComponentManifest.load(from: thirdParty)
    }

    static func manifest(_ id: String) throws -> ComponentManifest {
        try #require(try manifests().first { $0.id == id })
    }

    static func text(_ path: String) throws -> String {
        try String(contentsOf: repository.appending(path: path), encoding: .utf8)
    }

    @Test func everyThirdPartyFolderHasAManifest() throws {
        let folders = try FileManager.default.contentsOfDirectory(atPath: Self.thirdParty.path)
            .filter { !$0.hasPrefix(".") && !$0.hasSuffix(".md") }

        #expect(try Self.manifests().map(\.id) == folders.sorted())
    }

    @Test func everyNoticeFileExists() throws {
        for manifest in try Self.manifests() {
            #expect(!manifest.notices.isEmpty, "\(manifest.id)")
            for case .file(let name) in manifest.notices {
                #expect(
                    FileManager.default.fileExists(
                        atPath: Self.thirdParty.appending(path: "\(manifest.id)/\(name)").path),
                    "\(manifest.id)/\(name)")
            }
        }
    }

    // Every file but the README and the manifest is listed with its SHA-256, which it still has.
    @Test func everyVendoredFileMatchesItsDigest() throws {
        for manifest in try Self.manifests() {
            let folder = Self.thirdParty.appending(path: manifest.id)
            let found = try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { path in
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(atPath: folder.appending(path: path).path, isDirectory: &isDirectory)
                return !isDirectory.boolValue && !["README.md", ComponentManifest.fileName].contains(path)
                    && !path.hasSuffix(".DS_Store")
            }
            #expect(found.sorted() == manifest.files.keys.sorted(), "\(manifest.id)")
            for (path, digest) in manifest.files {
                let data = try Data(contentsOf: folder.appending(path: path))
                #expect(
                    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == digest,
                    "\(manifest.id)/\(path)")
            }
        }
    }

    @Test func carriesMuslsSHA512CryptUnchanged() throws {
        let musl = try Self.manifest("musl")
        let data = try Data(
            contentsOf: Self.repository.appending(path: "Packages/OSMatesCore/Sources/CMuslCrypt/crypt_sha512.c"))

        #expect(musl.usage.contains(.linkedIntoOSMates))
        #expect(
            musl.carried == [
                "src/crypt/crypt_sha512.c": SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            ])
    }

    // Package.swift's binary targets, and the xcframeworks and the render server the Xcode project embeds.
    @Test func everyBinaryTargetIsAComponent() throws {
        let package = try Self.text("Packages/OSMatesKit/Package.swift")
        let targets = package.matches(of: /\.binaryTarget\(name: "([^"]+)"/).map { String($0.output.1) }
        let project = try Self.text("OSMates.xcodeproj/project.pbxproj")
        let embedded = Set(
            project.matches(of: /path = "?[^;"]*?([A-Za-z0-9_-]+)\.xcframework"?;/).map { String($0.output.1) })
        let programs = Set(project.matches(of: /path = RenderServer\/([A-Za-z0-9_]+);/).map { String($0.output.1) })
        let manifests = try Self.manifests()
        func feeding(_ target: String) -> Set<String> {
            Set(manifests.filter { $0.binaryTargets.contains(target) }.map(\.id))
        }

        #expect(!targets.isEmpty)
        #expect(embedded == ["libEGL", "libGLESv2", "libvulkan", "libvulkan_kosmickrisp", "libdxmt-native"])
        #expect(programs == ["virgl_render_server"])
        for target in targets + embedded + programs {
            #expect(!feeding(target).isEmpty, "\(target)")
        }
        #expect(feeding("CLibTPMS") == ["openssl", "libtpms"])
        #expect(feeding("CVirgl") == ["libepoxy", "virglrenderer", "venus-protocol", "directx-native"])
        #expect(feeding("virgl_render_server") == ["virglrenderer", "venus-protocol", "directx-native"])
        #expect(feeding("libEGL") == ["angle"] && feeding("libGLESv2") == ["angle"])
        #expect(feeding("libvulkan") == ["vulkan-loader"] && feeding("libvulkan_kosmickrisp") == ["mesa"])
        #expect(feeding("libdxmt-native") == ["dxmt", "llvm", "directx-native"])
    }

    // The renderer's script reads every pin it downloads from the manifests, but the Vulkan headers', which put no
    // code into the loader and follow its release.
    @Test func buildVirglTakesItsPinsFromTheManifests() throws {
        let script = try Self.text("scripts/build/build-virgl.sh")

        for id in ["angle", "libepoxy", "virglrenderer", "venus-protocol", "directx-native", "mesa", "vulkan-loader"] {
            #expect(script.contains("manifest \(id) version"), "\(id)")
            guard case .fixed(let version) = try Self.manifest(id).version else {
                Issue.record("\(id)'s manifest pins no version")
                continue
            }
            #expect(!script.contains(version), "\(id) \(version)")
        }
        #expect(script.matches(of: /[0-9a-f]{64}/).count == 1, "the Vulkan headers' digest alone")
    }

    // DXMT's script reads its pins from the manifests, but the DirectX headers', which put no code into the library and
    // follow the fork's submodule.
    @Test func buildDXMTTakesItsPinsFromTheManifests() throws {
        let script = try Self.text("scripts/build/build-dxmt.sh")

        for id in ["dxmt", "directx-native", "llvm"] {
            #expect(script.contains("manifest \(id) version"), "\(id)")
            guard case .fixed(let version) = try Self.manifest(id).version else {
                Issue.record("\(id)'s manifest pins no version")
                continue
            }
            #expect(!script.contains(version), "\(id) \(version)")
        }
        #expect(script.matches(of: /[0-9a-f]{64}/).count == 1, "the DirectX headers' digest alone")
        #expect(!script.contains("patches"))
    }

    // The build takes GitHub's archive of the fork's commit, which sits on an upstream commit (ADR-0183).
    @Test func aForkIsBuiltFromTheArchiveOfItsCommit() throws {
        let forks = try Self.manifests().filter { $0.fork != nil }

        #expect(forks.map(\.id) == ["dxmt", "mesa", "virglrenderer"])
        for manifest in forks {
            let fork = try #require(manifest.fork)
            guard case .fixed(let commit) = manifest.version else {
                Issue.record("\(manifest.id)'s manifest names no commit")
                continue
            }
            #expect(commit.wholeMatch(of: /[0-9a-f]{40}/) != nil, "\(manifest.id)")
            #expect(fork.upstream.commit.wholeMatch(of: /[0-9a-f]{40}/) != nil && fork.upstream.commit != commit)
            #expect(
                manifest.source?.url.absoluteString
                    == fork.repository.appending(path: "archive/\(commit).tar.gz").absoluteString)
            #expect(manifest.source?.sha256?.wholeMatch(of: /[0-9a-f]{64}/) != nil, "\(manifest.id)")
            #expect(manifest.purl == "pkg:github" + fork.repository.path(percentEncoded: false).lowercased())
            #expect(manifest.supplier != fork.upstream.supplier, "\(manifest.id)")
        }
        let virgl = try #require(try Self.manifest("virglrenderer").fork)
        #expect(virgl.repository.absoluteString == "https://github.com/osmates/virglrenderer")
        #expect(virgl.branch == "osmates")
        #expect(
            virgl.upstream.repository.absoluteString == "https://gitlab.freedesktop.org/virgl/virglrenderer"
                && virgl.upstream.branch == "main")
        let dxmt = try #require(try Self.manifest("dxmt").fork)
        #expect(dxmt.repository.absoluteString == "https://github.com/osmates/dxmt")
        #expect(dxmt.branch == "osmates")
        #expect(
            dxmt.upstream.repository.absoluteString == "https://github.com/3Shain/dxmt"
                && dxmt.upstream.branch == "main")
        let mesa = try #require(try Self.manifest("mesa").fork)
        #expect(mesa.repository.absoluteString == "https://github.com/osmates/mesa")
        #expect(mesa.branch == "osmates")
        #expect(
            mesa.upstream.repository.absoluteString == "https://gitlab.freedesktop.org/mesa/mesa"
                && mesa.upstream.branch == "main")
    }

    // A change to another project's code is a commit in its fork, so no folder carries patches (ADR-0183).
    @Test func noComponentCarriesPatches() throws {
        for manifest in try Self.manifests() {
            let patches = Self.thirdParty.appending(path: "\(manifest.id)/patches")
            #expect(!FileManager.default.fileExists(atPath: patches.path), "\(manifest.id)")
            #expect(!manifest.files.keys.contains { $0.hasSuffix(".patch") || $0.hasSuffix(".diff") }, "\(manifest.id)")
        }
        #expect(!(try Self.text("scripts/build/build-virgl.sh")).contains("patches"))
    }

    @Test(arguments: [("06d2a7d2c309c8e3f2e187b89b7403416ed22355", false), ("1.0", true)])
    func refusesAForkWithoutItsCommitAndDigest(version: String, hasDigest: Bool) {
        let digest = hasDigest ? #", "sha256": "\#(String(repeating: "0", count: 64))""# : ""
        let json = """
            {"name": "x", "supplier": "Person: x", "homepage": "https://x.org", "purl": "pkg:github/o/x",
             "version": "\(version)",
             "source": {"url": "https://github.com/o/x/archive/\(version).tar.gz"\(digest)},
             "fork": {"repository": "https://github.com/o/x", "branch": "o",
                      "upstream": {"supplier": "Organization: x", "repository": "https://x.org/x", "branch": "main",
                                   "commit": "01637fc76f59a6a4ccb622de0a1d7530c7073917", "purl": "pkg:generic/x"}},
             "license": "MIT", "copyright": "x", "notices": ["LICENSE"], "usage": ["inOSMates"]}
            """

        #expect(
            throws: ThirdPartyError.invalidManifest(
                "x", "a fork needs its commit as the version and the SHA-256 of its archive")
        ) {
            try ComponentManifest.decode(Data(json.utf8), id: "x")
        }
    }

    static func pinIdentity(_ manifest: ComponentManifest) -> String? {
        if case .packageResolved(let identity) = manifest.version { identity } else { nil }
    }

    static func resolved(_ path: String) throws -> PackageResolved {
        try PackageResolved.decoded(from: Data(contentsOf: repository.appending(path: path)))
    }

    // A checkout without the private package resolves none of the pins only that package brings.
    @Test func everyPackageResolvedPinIsAComponent() throws {
        let pinned = try Set(Self.resolved(PackageResolved.path).pins.map(\.identity))
        let manifests = try Self.manifests()
        let named = Set(manifests.compactMap(Self.pinIdentity))
        let privatePackage = FileManager.default.fileExists(
            atPath: Self.repository.appending(path: "Packages/OSMatesEdition/Pro/Package.swift").path)
        let officialOnly = Set(manifests.filter(\.officialAppOnly).compactMap(Self.pinIdentity))
        let needed = privatePackage ? named : named.subtracting(officialOnly)

        #expect(!pinned.isEmpty)
        #expect(pinned.subtracting(named) == [])
        #expect(needed.subtracting(pinned) == [])
    }

    // `swift test` resolves each package from its own Package.resolved.
    @Test(arguments: ["Packages/OSMatesKit/Package.resolved", "Packages/OSMatesIntegration/Package.resolved"])
    func thePackagesAndTheProjectPinWhatTheyShareAlike(_ path: String) throws {
        let project = try Self.resolved(PackageResolved.path)
        let shared = try Self.resolved(path).pins.filter { project.pin($0.identity) != nil }

        #expect(!shared.isEmpty)
        for pin in shared {
            #expect(project.pin(pin.identity) == pin, "\(pin.identity)")
        }
    }

    // Only the manifests pin what the script builds.
    @Test func buildLibTPMSHasNoPinsOfItsOwn() throws {
        let script = try Self.text("scripts/build/build-libtpms.sh")

        #expect(script.contains("manifest openssl version") && script.contains("manifest libtpms version"))
        #expect(!script.contains(/[0-9a-f]{64}/))
        #expect(!script.contains(/(OPENSSL|LIBTPMS)_(VERSION|SHA256|URL)=[^$]/))
        for id in ["openssl", "libtpms"] {
            guard case .fixed(let version) = try Self.manifest(id).version else {
                Issue.record("\(id)'s manifest pins no version")
                continue
            }
            #expect(!script.contains(version), "\(id) \(version)")
        }
    }

    // WinFsp's installer and the Windows 3D driver package (ADR-0193).
    @Test(arguments: ["winfsp", "viogpu3d"]) func buildGuestAgentFetchesReleasesByTheirManifests(_ id: String) throws {
        let script = try Self.text("scripts/build/build-guest-agent.sh")
        guard case .fixed(let version) = try Self.manifest(id).version else {
            Issue.record("\(id)'s manifest pins no version")
            return
        }

        #expect(script.contains("source.url") && script.contains("source.sha256"))
        #expect(script.contains("release_file \(id)"))
        #expect(!script.contains(/[0-9a-f]{64}/))
        #expect(!script.contains(version))
    }

    // The PipeWire helper's sysroot comes from the glibc and PipeWire manifests' packages, but the kernel's headers',
    // which put no code into it (ADR-0246).
    @Test func buildPipeWireHelperTakesItsPinsFromTheManifests() throws {
        let script = try Self.text("scripts/build/build-pipewire-helper.sh")

        #expect(script.contains("for id in glibc pipewire"))
        #expect(script.contains("source.url") && script.contains("packages.$index.url"))
        for id in ["glibc", "pipewire"] {
            let manifest = try Self.manifest(id)
            #expect(manifest.usage == [.linkedIntoAgent([.linux], version: nil)], "\(id)")
            #expect(manifest.source?.sha256 != nil, "\(id)")
            guard case .fixed(let version) = manifest.version else {
                Issue.record("\(id)'s manifest pins no version")
                continue
            }
            #expect(!script.contains(version), "\(id) \(version)")
        }
        #expect(script.matches(of: /[0-9a-f]{64}/).count == 1, "the kernel headers' digest alone")
    }

    // What comes with Rust's targets or llvm-mingw is checked again at every update of either pin.
    @Test func toolchainFactsFollowTheToolchainPins() throws {
        let rust = try #require(
            try Self.text("osmates-agent/rust-toolchain.toml").firstMatch(of: /channel = "([^"]+)"/)?.output.1)
        let llvmMingw = try #require(
            try Self.text("scripts/build/fetch-llvm-mingw.sh").firstMatch(of: /VERSION=(\d+)/)?.output.1)
        let manifests = try Self.manifests()

        for id in ["rust-std", "musl", "llvm-libunwind", "llvm-compiler-rt"] {
            #expect(try Self.manifest(id).checkedWith["rust"] == String(rust), "\(id)")
        }
        for id in ["llvm-libunwind", "llvm-compiler-rt", "mingw-w64-runtime"] {
            #expect(try Self.manifest(id).checkedWith["llvm-mingw"] == String(llvmMingw), "\(id)")
        }
        for manifest in manifests {
            if let checked = manifest.checkedWith["rust"] {
                #expect(checked == String(rust), "\(manifest.id)")
            }
            if let checked = manifest.checkedWith["llvm-mingw"] {
                #expect(checked == String(llvmMingw), "\(manifest.id)")
            }
        }
    }

    // mingw-w64's LGPL headers and IDLs from Wine stay out of the agent only while it compiles no C (ADR-0087).
    @Test func theAgentCompilesNoC() throws {
        let lock = try Self.text("osmates-agent/Cargo.lock")
        let crates = Set(lock.matches(of: /^name = "([^"]+)"$/.anchorsMatchLineEndings()).map { String($0.output.1) })

        #expect(crates.contains("osmates-agent"))
        #expect(
            crates.isDisjoint(with: ["cc", "cmake"]),
            "A crate compiles C: check the Windows agent's link again and set mingw-w64-runtime's checkedWith.")
    }

    // Help > Acknowledgments names WinFsp with its notice and a link to its repository (ADR-0043), and the official app
    // hands it on under plain GPLv3 with its source (ADR-0164 point 17).
    @Test func winFspNoticeCarriesItsCopyrightAndLink() throws {
        let winFsp = try Self.manifest("winfsp")
        let license = try Self.text("ThirdParty/winfsp/License.txt").split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")

        #expect(winFsp.copyright == "WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos")
        #expect(license.contains(winFsp.copyright))
        #expect(winFsp.homepage == URL(string: "https://github.com/winfsp/winfsp"))
        #expect(winFsp.license == .license("GPL-3.0-only"))
        #expect(winFsp.sourceArchive?.name == "winfsp-2.1-source.tar.gz")
    }

    // GPLv3 asks for the source of what OSMates hands on under it, which each release puts beside its disk image.
    @Test func everyGPLComponentHasItsSourceBesideTheRelease() throws {
        let copyleft = try Self.manifests().filter {
            $0.license.description.contains("GPL") && !$0.license.description.contains("LGPL")
        }
        #expect(copyleft.map(\.id) == ["winfsp"])
        for manifest in copyleft {
            #expect(manifest.sourceArchive?.commit.count == 40, "\(manifest.id)")
        }
    }

    // An LGPL component is a library apart that OSMates loads, built from its fork's commit, whose archive the source
    // link points to (ADR-0087 point 5), but glibc's start files, linked under the exceptions their headers grant.
    @Test func everyLGPLComponentIsALoadedLibraryWithItsSourceAtItsCommit() throws {
        let lesser = try Self.manifests().filter {
            $0.license.description.contains("LGPL") && !$0.license.description.contains("WITH GCC-exception")
        }
        #expect(lesser.map(\.id) == ["dxmt"])
        for manifest in lesser {
            #expect(manifest.usage == [.loadedByOSMates], "\(manifest.id)")
            let fork = try #require(manifest.fork, "\(manifest.id)")
            guard case .fixed(let commit) = manifest.version else {
                Issue.record("\(manifest.id)'s manifest names no commit")
                continue
            }
            #expect(
                manifest.source?.url.absoluteString
                    == fork.repository.appending(path: "archive/\(commit).tar.gz").absoluteString)
        }
    }

    @Test func onlyTheAccountClientsPackagesAreOfficialAppOnly() throws {
        #expect(
            try Self.manifests().filter(\.officialAppOnly).map(\.id) == [
                "swift-http-types", "swift-openapi-runtime", "swift-openapi-urlsession",
            ])
    }

    @Test func refusesAnUnknownUsage() {
        let json = """
            {"name": "x", "supplier": "Organization: x", "homepage": "https://x.org", "purl": "pkg:generic/x",
             "license": "MIT", "copyright": "x", "notices": ["LICENSE"], "usage": ["inOSMates", "onTheMoon"]}
            """

        #expect(throws: ThirdPartyError.unknownUsage("x", "onTheMoon")) {
            try ComponentManifest.decode(Data(json.utf8), id: "x")
        }
    }

    @Test func readsUsagesWithTheirOwnVersions() throws {
        let libunwind = try Self.manifest("llvm-libunwind")

        #expect(
            libunwind.usage == [
                .linkedIntoAgent([.linux], version: .toolchain(.rustLLVM)),
                .linkedIntoAgent([.windows], version: .toolchain(.llvmMingwLLVM)),
            ])
        #expect(
            try Self.manifest("rust-std").notices == [
                .toolchain(.rust), .file("addr2line-0.25.1/LICENSE-MIT"), .file("adler2-2.0.1/LICENSE-MIT"),
                .file("miniz_oxide-0.8.9/LICENSE"), .file("object-0.37.3/LICENSE-MIT"),
            ])
        #expect(try Self.manifest("sparkle").version == .packageResolved("sparkle"))
        #expect(try Self.manifest("edk2").version == nil)
    }
}
