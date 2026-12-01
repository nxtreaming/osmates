import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesSBOM
import OSMatesThirdParty
import Testing

// `cargo tree` is an oracle apart from CargoMetadata (ADR-0087).
extension IntegrationTests {
    @Suite(.timeLimit(.minutes(5))) struct Acknowledgments {
        let environment = IntegrationEnvironment.current

        func resources() throws -> URL {
            try #require(environment).app.appending(path: "Contents/Resources")
        }

        func document() throws -> SPDXDocument {
            try SPDXDocument.decoded(
                from: Data(contentsOf: resources().appending(path: "Acknowledgments/OSMates.spdx.json")))
        }

        @Test func theBundleCarriesAValidDocument() throws {
            let document = try document()
            let folder = try resources().appending(path: "Acknowledgments")

            try LicensePolicy.osmates.check(document)
            #expect(!document.files.isEmpty)
            for file in document.files {
                let data = try Data(contentsOf: folder.appending(path: String(file.fileName.dropFirst(2))))
                #expect(file.checksum("SHA1") == Insecure.SHA1.hash(data: data).hex, "\(file.fileName)")
                #expect(file.checksum("SHA256") == SHA256.hash(data: data).hex, "\(file.fileName)")
            }
            let acknowledgments = try OSMatesSBOM.Acknowledgments(contentsOf: folder)
            let winFsp = try #require(acknowledgments.components.first { $0.name == "WinFsp" })
            #expect(winFsp.copyright == "WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos")
            #expect(winFsp.homepage == URL(string: "https://github.com/winfsp/winfsp"))
            for component in acknowledgments.components {
                #expect(!(try acknowledgments.notices(of: component)).isEmpty, "\(component.name)")
            }
        }

        // Every file the answer disc takes from the app is a component's, or a copy of its license.
        @Test func everyFileInWindowsDriversBelongsToAComponent() throws {
            let drivers = try resources().appending(path: "WindowsDrivers")
            let manifests = try ComponentManifest.load(
                from: IntegrationEnvironment.repository.appending(path: "ThirdParty"))
            let known = Set(
                manifests.filter { $0.usage.contains(.onAnswerDisc) }.flatMap { manifest -> [String] in
                    var files = manifest.files
                    // The build fetches WinFsp's installer from its release.
                    if manifest.id == "winfsp", let source = manifest.source, let digest = source.sha256 {
                        files[source.url.lastPathComponent] = digest
                    }
                    return files.map { path, digest in
                        let name = manifest.id == "winfsp" ? "winfsp/\(path)" : path
                        return name == "LICENSE" ? "virtio-win-LICENSE.txt|\(digest)" : "\(name)|\(digest)"
                    }
                })
            let found = try FileManager.default.subpathsOfDirectory(atPath: drivers.path).compactMap {
                path -> String? in
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(atPath: drivers.appending(path: path).path, isDirectory: &isDirectory)
                guard !isDirectory.boolValue else { return nil }
                return "\(path)|\(SHA256.hash(data: try Data(contentsOf: drivers.appending(path: path))).hex)"
            }

            #expect(!found.isEmpty)
            #expect(Set(found).subtracting(known).isEmpty, "\(Set(found).subtracting(known).sorted())")
        }

        @Test(arguments: [
            (GuestOperatingSystem.linux, "aarch64-unknown-linux-musl"), (.macOS, "aarch64-apple-darwin"),
            (.windows, "aarch64-pc-windows-gnullvm"),
        ])
        func theAgentsCratesMatchCargoTree(_ system: GuestOperatingSystem, _ triple: String) throws {
            let document = try document()
            let packages = Dictionary(
                document.packages.map { ($0.spdxID, $0) }, uniquingKeysWith: { first, _ in first })
            let inDocument = Set(
                document.relationships.filter {
                    $0.spdxElementId == OSMatesElement.agent(system) && $0.relationshipType == .staticLink
                }
                .compactMap { packages[$0.relatedSpdxElement] }.filter { $0.purl?.hasPrefix("pkg:cargo/") == true }
                .map { "\($0.name) \($0.versionInfo ?? "")" })
            let home = FileManager.default.homeDirectoryForCurrentUser
            let cargo =
                ProcessInfo.processInfo.environment["CARGO_HOME"].map { URL(filePath: $0) }
                ?? home.appending(path: ".cargo")
            let tree = try IntegrationEnvironment.run(
                cargo.appending(path: "bin/cargo"),
                [
                    "tree", "--locked", "--offline", "-e", "normal,no-proc-macro", "--target", triple, "--prefix",
                    "none", "-f", "{p}",
                ], in: IntegrationEnvironment.repository.appending(path: "osmates-agent"))
            let fromCargo = Set(
                tree.split(separator: "\n").compactMap { line -> String? in
                    let fields = line.split(separator: " ")
                    guard fields.count >= 2, fields[0] != "osmates-agent" else { return nil }
                    return "\(fields[0]) \(fields[1].dropFirst())"
                })

            #expect(!fromCargo.isEmpty)
            #expect(inDocument == fromCargo)
        }

        @Test func theAgentPackagesMatchGuestAgentsJSON() throws {
            let document = try document()
            let agents = try JSONDecoder().decode(
                GuestAgentManifest.self,
                from: Data(contentsOf: resources().appending(path: GuestAgentManifest.fileName)))

            #expect(agents.agents.count == 3)
            for entry in agents.agents {
                let package = try #require(document.package(OSMatesElement.agent(entry.system)))
                #expect(package.checksum("SHA256") == entry.agentSHA256.hex)
                #expect(package.packageFileName == (entry.sha256 == entry.agentSHA256.hex ? entry.file : nil))
                #expect(package.versionInfo == entry.version)
            }
        }

        @Test func everyFrameworkInTheBundleIsAComponent() throws {
            let frameworks = try #require(environment).app.appending(path: "Contents/Frameworks")
            let names = try FileManager.default.contentsOfDirectory(atPath: frameworks.path)
                .filter { $0.hasSuffix(".framework") }.map { String($0.dropLast(".framework".count)) }
            let acknowledgments = try OSMatesSBOM.Acknowledgments(
                contentsOf: resources().appending(path: "Acknowledgments"))

            #expect(names == ["Sparkle"])
            for name in names {
                let framework = try #require(Bundle(url: frameworks.appending(path: "\(name).framework")))
                let version = try #require(framework.infoDictionary?["CFBundleShortVersionString"] as? String)
                let component = acknowledgments.components.first {
                    $0.name == name && $0.usages.contains(.loadedByOSMates)
                }
                #expect(component?.version == version, "\(name)")
            }
        }

        @Test func theCLIPrintsTheAppsVersion() throws {
            let environment = try #require(environment)
            let info = try #require(
                NSDictionary(contentsOf: environment.app.appending(path: "Contents/Info.plist")) as? [String: Any])
            let version = try #require(info["CFBundleShortVersionString"] as? String)

            let output = try IntegrationEnvironment.run(environment.cli, ["--version"], timeout: .seconds(10))

            #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == version)
        }
    }
}

extension Digest {
    fileprivate var hex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
