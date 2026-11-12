import Foundation
import OSMatesApplication
import OSMatesDomain

// The person's registry logins as Docker keeps them, read where the person runs `osmates`: config.json in
// $DOCKER_CONFIG or ~/.docker, its `credHelpers` for the registry, else its `credsStore`, else its `auths`. A helper is
// `docker-credential-<name>` on the PATH, run with `get` and the registry's key on standard input, as
// docker-credential-helpers' protocol has it (ADR-0186). OSMates never writes a login.
public struct DockerCredentials: RegistryCredentialSource {
    private let environment: [String: String]
    private let home: URL

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.environment = environment
        self.home = home
    }

    public var configFile: URL {
        if let folder = environment["DOCKER_CONFIG"], !folder.isEmpty {
            return URL(filePath: folder, directoryHint: .isDirectory).appending(path: "config.json")
        }
        return home.appending(path: ".docker/config.json")
    }

    struct Config: Decodable {
        struct Auth: Decodable {
            var auth: String?
            var identitytoken: String?
        }

        var auths: [String: Auth]?
        var credsStore: String?
        var credHelpers: [String: String]?
    }

    public func credential(for reference: RegistryReference) async throws -> RegistryCredential? {
        guard let data = try? Data(contentsOf: configFile) else { return nil }
        let config: Config
        do {
            config = try JSONDecoder().decode(Config.self, from: data)
        } catch {
            throw DockerCredentialError.unreadableConfig(configFile.path)
        }
        let key = reference.credentialKey
        if let helper = Self.entry(for: reference, in: config.credHelpers ?? [:]) {
            return try helperCredential(helper, key: key)
        }
        if let store = config.credsStore, !store.isEmpty {
            return try helperCredential(store, key: key)
        }
        guard let auth = Self.entry(for: reference, in: config.auths ?? [:]) else { return nil }
        if let token = auth.identitytoken, !token.isEmpty {
            return RegistryCredential(username: RegistryCredential.identityTokenUser, secret: token)
        }
        guard let encoded = auth.auth, let decoded = Data(base64Encoded: encoded),
            let text = String(data: decoded, encoding: .utf8), let colon = text.firstIndex(of: ":")
        else { return nil }
        return RegistryCredential(
            username: String(text[..<colon]), secret: String(text[text.index(after: colon)...]))
    }

    // Docker files a login under a URL or a host; both name the registry by its host and port.
    static func entry<Value>(for reference: RegistryReference, in entries: [String: Value]) -> Value? {
        let wanted = hosts(of: reference.registry)
        return entries.sorted { $0.key < $1.key }.first { wanted.contains(hostname(of: $0.key)) }?.value
    }

    private static func hosts(of registry: String) -> Set<String> {
        registry == RegistryReference.dockerHub
            ? ["docker.io", "index.docker.io", "registry-1.docker.io"] : [registry.lowercased()]
    }

    static func hostname(of key: String) -> String {
        var text = Substring(key.lowercased())
        for scheme in ["https://", "http://"] where text.hasPrefix(scheme) {
            text = text.dropFirst(scheme.count)
        }
        return String(text.prefix { $0 != "/" })
    }

    private func helperCredential(_ name: String, key: String) throws -> RegistryCredential? {
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }) else {
            throw DockerCredentialError.helperMissing(name)
        }
        let program = "docker-credential-\(name)"
        let folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        guard
            let executable = folders.map({ URL(filePath: $0).appending(path: program) })
                .first(where: { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) })
        else { throw DockerCredentialError.helperMissing(program) }
        let output = try Self.run(executable, input: Data(key.utf8), environment: environment)
        guard output.status == 0 else {
            let said = String(decoding: output.standardOutput + output.standardError, as: UTF8.self)
            // docker-credential-helpers' errCredentialsNotFound.
            if said.contains("credentials not found") { return nil }
            throw DockerCredentialError.helperFailed(program, said.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        struct Answer: Decodable {
            var username: String?
            var secret: String?

            enum CodingKeys: String, CodingKey {
                case username = "Username"
                case secret = "Secret"
            }
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: output.standardOutput),
            let secret = answer.secret, !secret.isEmpty
        else { throw DockerCredentialError.helperFailed(program, "its answer is not a login") }
        return RegistryCredential(username: answer.username ?? "", secret: secret)
    }

    struct Output {
        var status: Int32
        var standardOutput: Data
        var standardError: Data
    }

    // Standard error is read on its own thread, so that a full pipe never holds the helper.
    static func run(_ program: URL, input: Data, environment: [String: String]) throws -> Output {
        let process = Process()
        process.executableURL = program
        process.arguments = ["get"]
        process.environment = environment
        let standardInput = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = standardInput
        process.standardOutput = output
        process.standardError = errors
        // Into the pipe's buffer before the helper starts, so that a helper that exits first never gets a write.
        try standardInput.fileHandleForWriting.write(contentsOf: input)
        try standardInput.fileHandleForWriting.close()
        try process.run()
        let collected = Collected()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            collected.errors = (try? errors.fileHandleForReading.readToEnd()) ?? Data()
            group.leave()
        }
        let standardOutput = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        group.wait()
        process.waitUntilExit()
        return Output(
            status: process.terminationStatus, standardOutput: standardOutput, standardError: collected.errors)
    }

    // Written by one reader thread before the group's wait returns.
    private final class Collected: @unchecked Sendable {
        var errors = Data()
    }
}

public enum DockerCredentialError: Error, Hashable, Sendable, CustomStringConvertible {
    case unreadableConfig(String)
    case helperMissing(String)
    case helperFailed(String, String)

    public var description: String {
        switch self {
        case .unreadableConfig(let path): "\(path) is not a Docker configuration that can be read."
        case .helperMissing(let program): "Docker's configuration names \(program), which isn't on the PATH."
        case .helperFailed(let program, let said): "\(program) failed: \(said)"
        }
    }
}
