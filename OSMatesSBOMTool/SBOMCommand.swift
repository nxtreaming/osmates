import ArgumentParser
import Foundation
import OSMatesDomain
import OSMatesSBOM
import OSMatesThirdParty

// Run by the build phase "Write Acknowledgments" and scripts/build/sbom.sh; no bundle or archive carries it (ADR-0087).
@main
struct SBOMCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "osmates-sbom",
        abstract: "Write OSMates' SPDX documents and acknowledgments.",
        subcommands: [BundleCommand.self, ReleaseCommand.self])
}

struct BundleCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bundle", abstract: "Write the app's Acknowledgments folder, held to the license policy.")

    @Option(help: "The repository's root.")
    var repository: String
    @Option(help: "The app's resources, with GuestAgents.json; Acknowledgments goes there.")
    var resources: String
    @Option(help: "The agent's `cargo metadata` for one system, as linux=<file>, macOS=<file> or windows=<file>.")
    var cargo: [String]
    @Option(help: "Rust's COPYRIGHT-library as text.")
    var rustNotices: String
    @Option(help: "The Rust release, from rustc -vV.")
    var rust: String
    @Option(name: .customLong("rust-llvm"), help: "The LLVM version of Rust, from rustc -vV.")
    var rustLLVM: String
    @Option(name: .customLong("llvm-mingw-llvm"), help: "The LLVM version of llvm-mingw's clang.")
    var llvmMingwLLVM: String
    @Option(help: "MARKETING_VERSION.")
    var version: String
    @Option(help: "The commit built, if any.")
    var commit: String?
    @Option(help: "The license agreement of the official app, for a build that carries its private package.")
    var agreement: String?

    func run() throws {
        try reportingErrors {
            let root = URL(filePath: repository)
            let resources = URL(filePath: resources)
            var crates: [GuestOperatingSystem: [Crate]] = [:]
            for entry in cargo {
                let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2, let system = GuestOperatingSystem(rawValue: parts[0]) else {
                    throw ValidationError("--cargo takes <linux|macOS|windows>=<file>, not \(entry).")
                }
                crates[system] = try CargoMetadata.decoded(from: Data(contentsOf: URL(filePath: parts[1]))).crates()
            }
            let agents = try JSONDecoder().decode(
                GuestAgentManifest.self, from: Data(contentsOf: resources.appending(path: GuestAgentManifest.fileName)))
            try agents.validate()
            let inputs = SBOMBuilder.Inputs(
                app: try app(root: root),
                manifests: try ComponentManifest.load(from: root.appending(path: "ThirdParty")),
                thirdParty: root.appending(path: "ThirdParty"),
                packageResolved: try PackageResolved.decoded(
                    from: Data(contentsOf: root.appending(path: PackageResolved.path))),
                agents: agents, crates: crates,
                toolchains: [.rust: rust, .rustLLVM: rustLLVM, .llvmMingwLLVM: llvmMingwLLVM],
                toolchainNotices: [.rust: URL(filePath: rustNotices)])
            try SBOMBuilder().bundle(inputs).write(to: resources.appending(path: "Acknowledgments"))
        }
    }

    // The source's license is MIT, and its copyright line is LICENSE's; the official app adds its agreement.
    private func app(root: URL) throws -> SBOMBuilder.App {
        let license = try String(contentsOf: root.appending(path: "LICENSE"), encoding: .utf8)
        guard license.hasPrefix("MIT License"),
            let copyright = license.split(separator: "\n").first(where: { $0.hasPrefix("Copyright") })
        else { throw ValidationError("LICENSE is not the MIT License with a copyright line.") }
        return SBOMBuilder.App(
            version: version, commit: commit, license: "MIT",
            copyright: String(copyright).replacing("(c)", with: "©"), supplier: "Organization: TablePro",
            agreement: agreement.map { URL(filePath: $0) })
    }
}

struct ReleaseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "release",
        abstract: "Write a release's document: the app's under its disk image, with the source archives beside it.")

    @Option(help: "The repository's root.")
    var repository: String
    @Option(help: "The OSMates.app the disk image carries.")
    var app: String
    @Option(help: "The disk image.")
    var dmg: String
    @Option(help: "The folder that holds each source archive a manifest names.")
    var sources: String
    @Option(help: "Where the release's files are downloaded from.")
    var downloads: String
    @Option(help: "The document to write.")
    var output: String

    func run() throws {
        try reportingErrors {
            guard let downloads = URL(string: downloads), downloads.scheme == "https" else {
                throw ValidationError("--downloads takes an https URL.")
            }
            let document = try SPDXDocument.decoded(
                from: Data(
                    contentsOf: URL(filePath: app).appending(
                        path: "Contents/Resources/Acknowledgments/\(Acknowledgments.documentName)")))
            let archives = try ComponentManifest.load(from: URL(filePath: repository).appending(path: "ThirdParty"))
                .compactMap { manifest in
                    manifest.sourceArchive.map { (manifest, URL(filePath: sources).appending(path: $0.name)) }
                }
            let release = try SBOMBuilder().release(
                of: document, diskImage: URL(filePath: dmg), sources: archives, downloads: downloads)
            try release.encoded().write(to: URL(filePath: output), options: .atomic)
        }
    }
}

// Xcode shows a build phase's line that starts with "error:" as the build's error.
private func reportingErrors(_ work: () throws -> Void) throws {
    do {
        try work()
    } catch let error as ValidationError {
        throw error
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        throw ExitCode.failure
    }
}
