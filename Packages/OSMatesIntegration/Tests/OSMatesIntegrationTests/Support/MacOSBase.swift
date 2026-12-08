import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesImages
import OSMatesIntegrationSupport
import OSMatesPlatform
import OSMatesTesting
import Testing

typealias MacOSLibrary = BaseLibrary<MacOSBaseManifest>

// A base or an image the run cannot use, said before any machine starts.
struct BaseRefused: Error, CustomStringConvertible {
    var description: String
}

// The macOS suite's base (ADR-0112): what this run compares bases with, what a base shows of itself, and its clone.
enum MacOSBase {
    typealias Manifest = MacOSBaseManifest
    typealias Base = LibraryBase<MacOSBaseManifest>

    struct Settings {
        var ipsw: String?
        var base: String?
        var makesABase: Bool

        static var current: Settings {
            Settings(
                ipsw: IntegrationEnvironment.setting("OSMATES_MACOS_IPSW"),
                base: IntegrationEnvironment.setting("OSMATES_MACOS_BASE"),
                makesABase: IntegrationEnvironment.setting("OSMATES_MACOS_MAKE_BASE") != nil)
        }

        var isEnabled: Bool { ipsw != nil || base != nil || makesABase }
        var checksAMachine: Bool { (ipsw != nil || base != nil) && !makesABase }
    }

    // `latest` as osmatesd looks it up, within 60 s, or the build a file's Restore.plist names.
    static func image(_ ipsw: String, in environment: IntegrationEnvironment) async throws -> Manifest.RunImage {
        guard ipsw == "latest" else {
            let file = URL(filePath: ipsw)
            let plist = try? IntegrationEnvironment.finished(
                URL(filePath: "/usr/bin/unzip"), ["-p", file.path, "Restore.plist"], timeout: .seconds(60))
            do {
                return try Manifest.restoreImage(
                    fromRestorePlist: plist.flatMap { $0.worked ? $0.outputData : nil } ?? Data(),
                    file: file.lastPathComponent)
            } catch {
                throw BaseRefused(description: String(describing: error))
            }
        }
        let images = RestoreImages(executable: environment.app.appending(path: "Contents/Helpers/osmatesd"))
        do {
            let image = try await withThrowingTaskGroup(of: RestoreImage.self) { group in
                group.addTask { try await images.latest() }
                group.addTask {
                    try await Task.sleep(for: .seconds(60))
                    throw CommandFailure(command: "osmatesd \(RestoreImages.argument)", output: "no answer in 60 s")
                }
                defer { group.cancelAll() }
                guard let image = try await group.next() else { throw CancellationError() }
                return image
            }
            return .known(build: image.build, version: image.version, source: "latest")
        } catch {
            return .unknown(String(describing: error))
        }
    }

    static func installCode() throws -> [String: String] {
        var digests: [String: String] = [:]
        for path in Manifest.installCodePaths {
            let data = try Data(contentsOf: IntegrationEnvironment.repository.appending(path: path))
            digests[path] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return digests
    }

    static func run(_ ipsw: String, in environment: IntegrationEnvironment) async throws -> Manifest.Run {
        let host = SystemHostFacts.system.build
        try #require(!host.isEmpty, "this Mac's macOS build, from kern.osversion")
        return Manifest.Run(
            image: try await image(ipsw, in: environment),
            setUp: Manifest.SetUp(
                user: GuestUserName.suggested(from: NSUserName()), password: IntegrationTests.MacOS.password
            ).digest,
            installCode: try installCode(), host: host)
    }

    static func observed(
        _ base: Base, _ manifest: Manifest, in library: MacOSLibrary, _ environment: IntegrationEnvironment
    )
        throws -> Manifest.Observed
    {
        let machine =
            base.listed?.configuration.map { Manifest.Machine($0) }
            ?? (try? MachineConfiguration.decode(Data(contentsOf: base.bundle.configuration))).map {
                Manifest.Machine($0)
            }
        return Manifest.Observed(
            isListed: base.listed != nil,
            machine: machine ?? manifest.inputs.machine,
            files: try MacOSLibrary.stamps(of: base.bundle), snapshots: try library.snapshots(of: base, in: environment)
        )
    }

    static func reasons(
        _ base: Base, for run: Manifest.Run, in library: MacOSLibrary, _ environment: IntegrationEnvironment
    )
        -> [String]
    {
        switch base.manifest {
        case nil:
            return ["\(base.name) has no manifest: make macos-base did not finish it, or it is not a base"]
        case .failure(let error):
            return [String(describing: error)]
        case .success(let manifest):
            do {
                return manifest.staleness(
                    against: run.inputs(against: manifest.inputs),
                    observed: try observed(base, manifest, in: library, environment))
            } catch {
                return ["\(base.name)'s bundle cannot be read: \(error)"]
            }
        }
    }

    static func candidates(_ library: MacOSLibrary, for run: Manifest.Run, in environment: IntegrationEnvironment)
        -> [Manifest.Candidate]
    {
        library.bases.map {
            Manifest.Candidate(
                name: $0.name, inputs: $0.readableManifest?.inputs,
                reasons: reasons($0, for: run, in: library, environment), isRunning: $0.isRunning,
                runningClones: $0.runningClones)
        }
    }

    // Never a stale or running base, and never a machine that is not a base.
    static func resolve(_ requested: String, for run: Manifest.Run, in environment: IntegrationEnvironment) throws
        -> (Base, Manifest)
    {
        let library = try MacOSLibrary.read(environment)
        let base: Base
        if requested == "auto" {
            let candidates = candidates(library, for: run, in: environment)
            switch Manifest.choice(for: run, among: candidates) {
            case .success(.reuse(let name)):
                base = try #require(library.base(named: name))
            case .success(.refuse(let name, let running)) where running == name:
                throw BaseRefused(description: "\(name) runs: a base is cloned only while it is stopped and untouched")
            case .success(.refuse(let name, let clone)):
                let reasons = candidates.first { $0.name == name }?.reasons ?? []
                throw BaseRefused(
                    description: "\(name) is stale (\(reasons.joined(separator: "; "))) and its clone \(clone) runs: "
                        + "stop \(clone), then run make macos-base")
            case .success:
                let reasons = candidates.map {
                    "\($0.name): \((($0.isRunning ? ["it runs"] : []) + $0.reasons).joined(separator: ", "))"
                }
                throw BaseRefused(
                    description: "no base matches this tree, this Mac and \(describe(run.image))"
                        + (reasons.isEmpty ? "" : "; \(reasons.joined(separator: "; "))") + ". Run make macos-base.")
            case .failure(let failure):
                throw BaseRefused(description: "\(failure). Run make macos-base once it can be looked up.")
            }
        } else {
            guard let named = library.base(named: requested), named.manifest != nil else {
                throw BaseRefused(description: "\(requested) is not a base: make macos-base makes one")
            }
            guard !named.isRunning else {
                throw BaseRefused(
                    description: "\(requested) runs: a base is cloned only while it is stopped and untouched")
            }
            let reasons = reasons(named, for: run, in: library, environment)
            guard reasons.isEmpty else {
                throw BaseRefused(description: Manifest.staleLine(named.name, reasons))
            }
            base = named
        }
        let manifest = try #require(base.readableManifest)
        if case .unknown(let reason) = run.image {
            print("macOS: \(manifest.lookupLine(reason))")
        }
        return (base, manifest)
    }

    static func describe(_ image: Manifest.RunImage) -> String {
        switch image {
        case .known(let build, let version, let source): "macOS \(version) (\(build)) from \(source)"
        case .unknown(let reason): "an image that could not be looked up (\(reason))"
        }
    }

    // A clone of a stopped base, which shares its disk's blocks until it writes them (ADR-0053).
    static func clone(_ base: String, as name: String, in environment: IntegrationEnvironment) throws
        -> (MachineDetails, Duration)
    {
        let started = ContinuousClock.now
        let output = try environment.run(environment.cli, "vm", "clone", base, name, "--json")
        let took = ContinuousClock.now - started
        let decoder = PublishedJSON.decoder()
        return (try decoder.decode(MachineDetails.self, from: Data(output.utf8)), took)
    }
}
