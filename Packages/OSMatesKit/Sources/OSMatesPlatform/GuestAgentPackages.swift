import CryptoKit
import Foundation
import OSMatesDomain

// The guest agents in the app's resources, which GuestAgents.json lists (ADR-0040).
public enum GuestAgentPackages {
    public static func manifest(in resources: URL) throws -> GuestAgentManifest {
        let url = resources.appending(path: GuestAgentManifest.fileName)
        let manifest: GuestAgentManifest
        do {
            manifest = try JSONDecoder().decode(GuestAgentManifest.self, from: Data(contentsOf: url))
        } catch {
            throw GuestAgentPackageError.unreadable(url.path, String(describing: error))
        }
        try manifest.validate()
        return manifest
    }

    public static func file(of entry: GuestAgentManifest.Entry, in resources: URL) -> URL {
        resources.appending(path: entry.file)
    }

    // Read into memory rather than mapped, so that a worker sends its own build even if the app is replaced while it
    // runs, and a file cut short cannot fault it.
    public static func load(from resources: URL) throws -> [GuestAgentPackage] {
        try manifest(in: resources).agents.map { entry in
            let url = file(of: entry, in: resources)
            let payload: Data
            do {
                payload = try Data(contentsOf: url)
            } catch {
                throw GuestAgentPackageError.unreadable(url.path, error.localizedDescription)
            }
            guard payload.count <= GuestAgentPackage.maximumPayload else {
                throw GuestAgentPackageError.tooLarge(url.path, size: payload.count)
            }
            let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            guard digest == entry.sha256 else {
                throw GuestAgentPackageError.digestMismatch(url.path, expected: entry.sha256, actual: digest)
            }
            return GuestAgentPackage(
                system: entry.system, architecture: entry.architecture, version: entry.version,
                agentBuild: entry.agentSHA256, payload: payload, payloadSHA256: digest)
        }
    }
}

public enum GuestAgentPackageError: Error, Equatable, Sendable {
    case unreadable(String, String)
    case digestMismatch(String, expected: String, actual: String)
    case tooLarge(String, size: Int)
}

extension GuestAgentPackageError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .unreadable(let path, let reason):
            "\(path) cannot be read: \(reason)"
        case .digestMismatch(let path, let expected, let actual):
            "The SHA-256 of \(path) is \(actual), not \(expected) as \(GuestAgentManifest.fileName) says."
        case .tooLarge(let path, let size):
            "\(path) has \(size) bytes; an agent takes an update of at most \(GuestAgentPackage.maximumPayload)."
        }
    }
}
