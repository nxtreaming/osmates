import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesProcess

// The person's registry logins as Docker keeps them, read where the person runs `osmates`: config.json in
// $DOCKER_CONFIG or ~/.docker, its `credHelpers` for the registry, else its `credsStore`, else its `auths`. A helper is
// `docker-credential-<name>` on the PATH, run with `get` and the registry's key on standard input, as
// docker-credential-helpers' protocol has it (ADR-0186). OSMates never writes a login.
public struct DockerCredentials: RegistryCredentialSource {
    // A helper may show a keychain prompt: two minutes lets the person notice and answer it.
    public static let helperLimit = Duration.seconds(120)

    private let environment: [String: String]
    private let home: URL
    private let helperLimit: Duration

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        helperLimit: Duration = DockerCredentials.helperLimit
    ) {
        self.environment = environment
        self.home = home
        self.helperLimit = helperLimit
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
            return try await helperCredential(helper, key: key)
        }
        if let store = config.credsStore, !store.isEmpty {
            return try await helperCredential(store, key: key)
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

    // The logins for each registry of a listing, by `host[:port]`; a registry whose login can't be read gets none, and
    // the registry's own answer says so (ADR-0197).
    public func credentials(forRepositories repositories: [String]) async -> (
        credentials: [String: RegistryCredential], problems: [String]
    ) {
        var credentials: [String: RegistryCredential] = [:]
        var problems: [String] = []
        var asked: Set<String> = []
        let references = repositories.compactMap { try? RegistryReference(parsing: $0) }
        for reference in references where asked.insert(reference.registry).inserted {
            do {
                credentials[reference.registry] = try await credential(for: reference)
            } catch let error as DockerCredentialError {
                problems.append(error.description)
            } catch {
                problems.append(String(describing: error))
            }
        }
        return (credentials, problems)
    }

    static func hostname(of key: String) -> String {
        var text = Substring(key.lowercased())
        for scheme in ["https://", "http://"] where text.hasPrefix(scheme) {
            text = text.dropFirst(scheme.count)
        }
        return String(text.prefix { $0 != "/" })
    }

    private func helperCredential(_ name: String, key: String) async throws -> RegistryCredential? {
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }) else {
            throw DockerCredentialError.helperMissing(name)
        }
        let program = "docker-credential-\(name)"
        let folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        guard
            let executable = folders.map({ URL(filePath: $0).appending(path: program) })
                .first(where: { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) })
        else { throw DockerCredentialError.helperMissing(program) }
        let ran: ChildProcess.Ran
        do {
            ran = try await ChildProcess.run(
                executable, ["get"], environment: environment, input: Data(key.utf8), within: helperLimit)
        } catch let error where !(error is CancellationError) {
            throw DockerCredentialError.helperFailed(program, error.localizedDescription)
        }
        guard !ran.timedOut else { throw DockerCredentialError.helperTimedOut(program, helperLimit) }
        guard ran.status == 0 else {
            let said = String(decoding: ran.output + ran.errors, as: UTF8.self)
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
        guard let answer = try? JSONDecoder().decode(Answer.self, from: ran.output),
            let secret = answer.secret, !secret.isEmpty
        else { throw DockerCredentialError.helperFailed(program, "its answer is not a login") }
        return RegistryCredential(username: answer.username ?? "", secret: secret)
    }
}

public enum DockerCredentialError: Error, Hashable, Sendable, CustomStringConvertible {
    case unreadableConfig(String)
    case helperMissing(String)
    case helperFailed(String, String)
    case helperTimedOut(String, Duration)

    public var description: String {
        switch self {
        case .unreadableConfig(let path): "\(path) is not a Docker configuration that can be read."
        case .helperMissing(let program): "Docker's configuration names \(program), which isn't on the PATH."
        case .helperFailed(let program, let said): "\(program) failed: \(said)"
        case .helperTimedOut(let program, let limit):
            "\(program) did not answer within \(limit.formatted(.units(allowed: [.minutes, .seconds], width: .wide))). "
                + "If macOS asked to use your keychain, run the command again and allow it."
        }
    }
}
