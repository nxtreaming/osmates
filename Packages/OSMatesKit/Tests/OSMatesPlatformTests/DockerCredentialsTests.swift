import Foundation
import OSMatesDomain
import OSMatesProcess
import Testing

@testable import OSMatesPlatform

// Docker's config.json and a credential helper on the PATH, both in a folder of the test's: no keychain is read
// (ADR-0186).
@Suite(.timeLimit(.minutes(1))) final class DockerCredentialsTests {
    let root: URL
    let config: URL
    let bin: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-docker-\(UUID().uuidString)", directoryHint: .isDirectory)
        config = root.appending(path: "docker", directoryHint: .isDirectory)
        bin = root.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    var environment: [String: String] {
        ["DOCKER_CONFIG": config.path, "PATH": bin.path + ":/usr/bin:/bin"]
    }

    var credentials: DockerCredentials {
        DockerCredentials(environment: environment, home: root)
    }

    func write(_ json: String) throws {
        try Data(json.utf8).write(to: config.appending(path: "config.json"))
    }

    // A helper that logs what it was asked and answers `answer`, exiting with `status`.
    func helper(_ name: String, answer: String, status: Int32 = 0) throws {
        let script = bin.appending(path: "docker-credential-\(name)")
        let asked = root.appending(path: "asked-\(name)").path
        try Data(
            """
            #!/bin/sh
            [ "$1" = get ] || exit 2
            cat > '\(asked)'
            printf '%s' '\(answer)'
            exit \(status)
            """.utf8
        ).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    func asked(_ name: String) throws -> String {
        try String(contentsOf: root.appending(path: "asked-\(name)"), encoding: .utf8)
    }

    func reference(_ text: String) throws -> RegistryReference {
        try RegistryReference(parsing: text)
    }

    @Test func noConfigIsNoLogin() async throws {
        #expect(try await credentials.credential(for: reference("ghcr.io/acme/base")) == nil)
    }

    @Test func readsAuthsByHost() async throws {
        let auth = Data("me:s3cret:with:colons".utf8).base64EncodedString()
        try write(
            #"{"auths":{"https://ghcr.io/v2/":{"auth":"\#(auth)"},"localhost:5000":{"identitytoken":"refresh"}}}"#)
        #expect(
            try await credentials.credential(for: reference("ghcr.io/acme/base"))
                == RegistryCredential(username: "me", secret: "s3cret:with:colons"))
        #expect(
            try await credentials.credential(for: reference("localhost:5000/base"))
                == RegistryCredential(username: RegistryCredential.identityTokenUser, secret: "refresh"))
        #expect(try await credentials.credential(for: reference("quay.io/acme/base")) == nil)
    }

    @Test func aRegistrysHelperComesFirst() async throws {
        try helper("pass", answer: #"{"ServerURL":"ghcr.io","Username":"helper","Secret":"from-helper"}"#)
        let auth = Data("me:s3cret".utf8).base64EncodedString()
        try write(
            #"{"auths":{"ghcr.io":{"auth":"\#(auth)"}},"credsStore":"missing","credHelpers":{"ghcr.io":"pass"}}"#)
        #expect(
            try await credentials.credential(for: reference("ghcr.io/acme/base"))
                == RegistryCredential(username: "helper", secret: "from-helper"))
        #expect(try asked("pass") == "ghcr.io")
    }

    @Test func dockerHubIsAskedForByItsIndexURL() async throws {
        try helper("store", answer: #"{"ServerURL":"https://index.docker.io/v1/","Username":"me","Secret":"hub"}"#)
        try write(#"{"credsStore":"store"}"#)
        #expect(
            try await credentials.credential(for: reference("acme/base"))
                == RegistryCredential(username: "me", secret: "hub"))
        #expect(try asked("store") == "https://index.docker.io/v1/")
    }

    @Test func aHelperWithoutTheLoginIsNoLogin() async throws {
        try helper("store", answer: "credentials not found in native keychain", status: 1)
        try write(#"{"credsStore":"store"}"#)
        #expect(try await credentials.credential(for: reference("ghcr.io/acme/base")) == nil)
    }

    @Test func aHelperThatIsNotThereOrFailsSaysSo() async throws {
        try write(#"{"credsStore":"desktop"}"#)
        await #expect(throws: DockerCredentialError.helperMissing("docker-credential-desktop")) {
            _ = try await credentials.credential(for: reference("ghcr.io/acme/base"))
        }
        try helper("broken", answer: "the keychain is locked", status: 1)
        try write(#"{"credsStore":"broken"}"#)
        let failure = ToolFailure(
            command: bin.appending(path: "docker-credential-broken").path + " get", end: .exited(1),
            said: "the keychain is locked")
        await #expect(throws: failure) {
            _ = try await credentials.credential(for: reference("ghcr.io/acme/base"))
        }
        try write(#"{"credsStore":"../../bin/sh"}"#)
        await #expect(throws: DockerCredentialError.self) {
            _ = try await credentials.credential(for: reference("ghcr.io/acme/base"))
        }
    }

    // A keychain prompt nobody answers: the helper is ended at the limit, and the error says what to do.
    @Test func aHelperThatDoesNotAnswerIsEndedAtTheLimit() async throws {
        let script = bin.appending(path: "docker-credential-waiting")
        let started = root.appending(path: "started-waiting")
        try Data("#!/bin/sh\necho $$ > '\(started.path)'\nexec sleep 30\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try write(#"{"credsStore":"waiting"}"#)
        let begun = ContinuousClock.now
        await #expect(throws: DockerCredentialError.helperTimedOut("docker-credential-waiting", .seconds(1))) {
            _ = try await DockerCredentials(environment: environment, home: root, helperLimit: .seconds(1))
                .credential(for: reference("ghcr.io/acme/base"))
        }
        #expect(ContinuousClock.now - begun < .seconds(25), "the helper's sleep did not run out")
        if let pid = ToolWatchdog.pid(in: started) {
            #expect(kill(pid, 0) != 0, "the helper ended")
        }
        let said = DockerCredentialError.helperTimedOut("docker-credential-osxkeychain", .seconds(120)).description
        #expect(said.hasPrefix("docker-credential-osxkeychain did not answer within "))
        #expect(said.hasSuffix(". If macOS asked to use your keychain, run the command again and allow it."))
    }

    @Test func aConfigThatIsNotJSONIsRefused() async throws {
        try write("{")
        await #expect(throws: DockerCredentialError.unreadableConfig(config.appending(path: "config.json").path)) {
            _ = try await credentials.credential(for: reference("ghcr.io/acme/base"))
        }
    }

    @Test func theSecretIsNeverInItsText() {
        let credential = RegistryCredential(username: "me", secret: "s3cret")
        #expect(!"\(credential)".contains("s3cret"))
        #expect(!String(reflecting: credential).contains("s3cret"))
        #expect(
            !"\(ImagePullRequest(reference: RegistryReference(registry: "ghcr.io", repository: "a"), credential: credential))"
                .contains("s3cret"))
    }
}
