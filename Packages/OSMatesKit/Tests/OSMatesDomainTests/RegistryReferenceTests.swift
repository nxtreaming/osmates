import Foundation
import OSMatesDomain
import Testing

// Image names as the distribution project's reference grammar reads them, with Docker Hub's defaults (ADR-0186).
@Suite struct RegistryReferenceTests {
    static let digest = "sha256:" + String(repeating: "0123456789abcdef", count: 4)

    @Test(
        arguments: [
            ("ghcr.io/acme/base:1.0", "ghcr.io", "acme/base", "1.0"),
            ("ghcr.io/acme/tools/base", "ghcr.io", "acme/tools/base", nil),
            ("localhost:5000/base:latest", "localhost:5000", "base", "latest"),
            ("127.0.0.1:5000/a/b_c__d-e.f:v_1.2-3", "127.0.0.1:5000", "a/b_c__d-e.f", "v_1.2-3"),
            ("[::1]:5000/base", "[::1]:5000", "base", nil),
            ("Registry.Example.COM/acme/base", "registry.example.com", "acme/base", nil),
            ("ubuntu", "docker.io", "library/ubuntu", nil),
            ("acme/base:2", "docker.io", "acme/base", "2"),
            ("index.docker.io/acme/base", "docker.io", "acme/base", nil),
        ] as [(String, String, String, String?)])
    func readsAName(text: String, registry: String, repository: String, tag: String?) throws {
        let reference = try RegistryReference(parsing: text)
        #expect(reference.registry == registry)
        #expect(reference.repository == repository)
        #expect(reference.tag == tag)
        #expect(reference.digest == nil)
    }

    @Test func aDigestPinsTheManifest() throws {
        let reference = try RegistryReference(parsing: "ghcr.io/acme/base:1.0@\(Self.digest)")
        #expect(reference.digest?.description == Self.digest)
        #expect(reference.manifestReference == Self.digest)
        #expect(reference.description == "ghcr.io/acme/base:1.0@\(Self.digest)")
        #expect(try RegistryReference(parsing: "ghcr.io/acme/base").manifestReference == "latest")
        #expect(try RegistryReference(parsing: "ghcr.io/acme/base").tagged.description == "ghcr.io/acme/base:latest")
    }

    @Test(arguments: [
        "", "ghcr.io/", "ghcr.io/Acme/base", "ghcr.io/acme//base", "ghcr.io/acme/-base", "ghcr.io/acme/base-",
        "ghcr.io/acme/base:", "ghcr.io/acme/base:-1", "ghcr.io/acme/base:a b", "ghcr.io/acme/ba..se",
        "ghcr.io/acme/base@sha256:abc", "ghcr.io/acme/base@sha512:" + String(repeating: "a", count: 128),
        "ghcr.io:0/acme/base", "ghcr.io:65536/acme/base", "-ghcr.io/acme/base",
        "ghcr.io/acme/base:"
            + String(repeating: "a", count: 129),
        String(repeating: "a", count: 256),
    ])
    func refusesWhatTheGrammarDoesNot(text: String) {
        #expect(throws: RegistryReferenceError.self) { try RegistryReference(parsing: text) }
    }

    @Test func plainHTTPOnlyOnThisMac() throws {
        for text in ["localhost:5000/a", "127.0.0.1/a", "127.12.0.9:80/a", "[::1]:5000/a"] {
            #expect(try RegistryReference(parsing: text).isLoopback, "\(text)")
        }
        for text in ["ghcr.io/a", "127.0.0.1.example.com/a", "128.0.0.1/a", "localhost.localdomain/a", "a/b"] {
            #expect(try !RegistryReference(parsing: text).isLoopback, "\(text)")
        }
    }

    @Test func dockerHubHasItsOwnHostAndKey() throws {
        let hub = try RegistryReference(parsing: "ubuntu")
        #expect(hub.apiHost == "registry-1.docker.io")
        #expect(hub.credentialKey == "https://index.docker.io/v1/")
        let other = try RegistryReference(parsing: "ghcr.io:8443/acme/base")
        #expect(other.apiHost == "ghcr.io:8443")
        #expect(other.credentialKey == "ghcr.io:8443")
    }

    @Test func theRepositorysLastPartNamesTheTemplate() throws {
        #expect(try RegistryReference(parsing: "ghcr.io/acme/ubuntu_dev.2").suggestedName == "ubuntu-dev-2")
        #expect(
            try RegistryReference(parsing: "ghcr.io/acme/" + String(repeating: "a", count: 70)).suggestedName == nil)
    }

    @Test func aDigestIsSHA256InLowerCaseHex() {
        #expect(OCIDigest(Self.digest) != nil)
        #expect(OCIDigest(Self.digest.uppercased()) == nil)
        #expect(OCIDigest("sha256:" + String(repeating: "a", count: 63)) == nil)
        #expect(
            OCIDigest.of(Data("abc".utf8)).description
                == "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}
