import Foundation

// `cargo metadata --format-version 1 --filter-platform <triple>`; format 1 may gain fields, so only these are read.
public struct CargoMetadata: Decodable, Sendable {
    public struct Package: Decodable, Hashable, Sendable {
        public var id: String
        public var name: String
        public var version: String
        public var license: String?
        public var licenseFile: String?
        public var manifestPath: String
        public var targets: [Target]

        enum CodingKeys: String, CodingKey {
            case id, name, version, license, targets
            case licenseFile = "license_file"
            case manifestPath = "manifest_path"
        }

        var isProcMacro: Bool {
            targets.contains { $0.kind.contains("proc-macro") }
        }
    }

    public struct Target: Decodable, Hashable, Sendable {
        public var kind: [String]
    }

    public struct Resolve: Decodable, Sendable {
        public var nodes: [Node]
        public var root: String?
    }

    public struct Node: Decodable, Sendable {
        public var id: String
        public var deps: [Dependency]
    }

    public struct Dependency: Decodable, Sendable {
        public var pkg: String
        public var depKinds: [Kind]

        enum CodingKeys: String, CodingKey {
            case pkg
            case depKinds = "dep_kinds"
        }

        // A null kind is a normal dependency; the others are "dev" and "build".
        var isNormal: Bool {
            depKinds.contains { $0.kind == nil }
        }
    }

    public struct Kind: Decodable, Sendable {
        public var kind: String?
    }

    public var packages: [Package]
    public var resolve: Resolve

    public static func decoded(from data: Data) throws -> CargoMetadata {
        try JSONDecoder().decode(CargoMetadata.self, from: data)
    }

    // A proc-macro crate runs in the compiler, so nothing behind it is linked; the root is OSMates' own.
    public func shippedPackages() throws -> [Package] {
        guard let root = resolve.root else { throw ThirdPartyError.missingInput("cargo metadata's resolve root") }
        let packages = Dictionary(self.packages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let nodes = Dictionary(resolve.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = [root]
        var queue = [root]
        while let id = queue.popLast() {
            for dependency in nodes[id]?.deps ?? [] where dependency.isNormal && !seen.contains(dependency.pkg) {
                guard let package = packages[dependency.pkg], !package.isProcMacro else { continue }
                seen.insert(dependency.pkg)
                queue.append(dependency.pkg)
            }
        }
        seen.remove(root)
        return self.packages.filter { seen.contains($0.id) }.sorted { ($0.name, $0.version) < ($1.name, $1.version) }
    }

    public func crates() throws -> [Crate] {
        try shippedPackages().map { package in
            let directory = URL(filePath: package.manifestPath).deletingLastPathComponent()
            let license: LicenseExpression
            if let declared = package.license {
                license = try LicenseExpression(cargo: declared)
            } else {
                license = .license("LicenseRef-crate-\(package.name)")
            }
            return Crate(
                name: package.name, version: package.version, license: license,
                notices: try Self.licenseFiles(in: directory, licenseFile: package.licenseFile, crate: package.name))
        }
    }

    public static func licenseFiles(in directory: URL, licenseFile: String?, crate: String) throws -> [URL] {
        let prefixes = ["LICENSE", "LICENCE", "UNLICENSE", "COPYING", "COPYRIGHT", "NOTICE"]
        let entries =
            (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        var found = entries.filter { entry in
            let name = entry.lastPathComponent.uppercased()
            return prefixes.contains { name.hasPrefix($0) }
                && (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        if let licenseFile {
            let named = directory.appending(path: licenseFile).standardizedFileURL
            if FileManager.default.fileExists(atPath: named.path),
                !found.contains(where: { $0.standardizedFileURL == named })
            {
                found.append(named)
            }
        }
        guard !found.isEmpty else { throw ThirdPartyError.missingLicenseFile(crate) }
        return found.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

public struct Crate: Hashable, Sendable {
    public var name: String
    public var version: String
    public var license: LicenseExpression
    public var notices: [URL]

    public init(name: String, version: String, license: LicenseExpression, notices: [URL]) {
        self.name = name
        self.version = version
        self.license = license
        self.notices = notices
    }
}
