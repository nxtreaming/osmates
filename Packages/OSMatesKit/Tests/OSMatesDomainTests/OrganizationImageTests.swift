import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// ADR-0197: the organization's repositories, its rule for new machines and its signing keys, read as narrowly as a
// mistake allows, and what each refuses.
@Suite struct OrganizationImageTests {
    static let base = RegistryReference(registry: "ghcr.io", repository: "acme/templates")
    static let signer = FakeImageSigner()

    static func values(_ pairs: [ManagedKey: ManagedValue]) -> [String: ManagedValue] {
        Dictionary(uniqueKeysWithValues: pairs.map { ($0.key.rawValue, $0.value) })
    }

    static func template(pulledFrom reference: String?, signedBy: String? = nil) -> MachineConfiguration {
        var template = MachineConfiguration(
            name: "base", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: .randomLocallyAdministered()), account: GuestAccount(user: "me"),
            templateSince: Date(timeIntervalSince1970: 1_790_000_000))
        template.pulledFrom = reference.map {
            PulledImage(
                reference: $0, digest: "sha256:" + String(repeating: "a", count: 64), pulledAt: .now,
                signedBy: signedBy)
        }
        return template
    }

    @Test func theKeysReadTheRepositoriesAndKeysThatParse() throws {
        let key = try Self.signer.key()
        let policy = ManagedPolicy(
            values: Self.values([
                .imageRepositories: .array([
                    .string("ghcr.io/acme/templates"), .string("ghcr.io/acme/templates"), .string("ghcr.io/acme/x:1"),
                    .string("Not A Name"), .integer(3),
                ]),
                .imageSigningKeys: .array([.string(Self.signer.publicKeyPEM), .string("garbage"), .boolean(true)]),
                .allowOtherMachineSources: .boolean(false),
            ]))

        #expect(policy.imageRepositories == [Self.base])
        #expect(policy.imageSigningKeys == [key])
        #expect(!policy.allows(.allowOtherMachineSources))
        #expect(
            policy.problems.map(\.key) == [
                .imageRepositories, .imageRepositories, .imageRepositories,
                .imageSigningKeys, .imageSigningKeys,
            ])
        #expect(policy.managedKeys == [.imageRepositories, .allowOtherMachineSources, .imageSigningKeys])
        #expect(policy.requiresSignatures)
        let entries = policy.entries
        #expect(entries.first { $0.key == .imageRepositories }?.repositories == ["ghcr.io/acme/templates"])
        #expect(entries.first { $0.key == .imageSigningKeys }?.keys == [key.id])
    }

    // A list of the wrong type names no repository and no key: pulls then need a signature nobody can make.
    @Test func aValueOfTheWrongTypeReadsAsNone() {
        let policy = ManagedPolicy(
            values: Self.values([
                .imageRepositories: .string("ghcr.io/acme/templates"), .imageSigningKeys: .string("key"),
            ]))
        #expect(policy.imageRepositories == [] && policy.imageSigningKeys == [])
        #expect(policy.requiresSignatures)
        #expect(policy.problems.count == 2)
    }

    @Test func absentKeysRefuseNothing() {
        let policy = ManagedPolicy.unmanaged
        #expect(policy.refusal(ofPull: RegistryReference(registry: "docker.io", repository: "library/x")) == nil)
        #expect(policy.refusal(ofMachineFrom: nil) == nil)
        #expect(policy.refusal(ofMachineFrom: Self.template(pulledFrom: nil)) == nil)
        #expect(!policy.requiresSignatures)
    }

    @Test func onlyTheOrganizationsTemplatesMakeMachinesWhenOtherSourcesAreOff() {
        var policy = ManagedPolicy()
        policy.otherMachineSources = false
        policy.imageRepositories = [Self.base]

        #expect(policy.refusal(ofMachineFrom: nil) == .allowOtherMachineSources, "a creation or an import")
        #expect(policy.refusal(ofMachineFrom: Self.template(pulledFrom: nil)) == .allowOtherMachineSources)
        #expect(
            policy.refusal(ofMachineFrom: Self.template(pulledFrom: "ghcr.io/other/templates:1"))
                == .allowOtherMachineSources)
        #expect(policy.refusal(ofMachineFrom: Self.template(pulledFrom: "ghcr.io/acme/templates:1")) == nil)
        var machine = Self.template(pulledFrom: "ghcr.io/acme/templates:1")
        machine.templateSince = nil
        #expect(policy.refusal(ofMachineFrom: machine) == .allowOtherMachineSources, "a machine is no template")

        #expect(policy.refusal(ofPull: Self.base.pinned(to: OCIDigest.of(Data("m".utf8)))) == nil)
        #expect(
            policy.refusal(ofPull: RegistryReference(registry: "ghcr.io", repository: "acme/other", tag: "1"))
                == .allowOtherMachineSources)
    }

    // With keys, a template counts only when its pull verified a signature by one the organization still names.
    @Test func withKeysATemplateNeedsItsVerifiedSigner() throws {
        let key = try Self.signer.key()
        var policy = ManagedPolicy()
        policy.otherMachineSources = false
        policy.imageRepositories = [Self.base]
        policy.imageSigningKeys = [key]

        #expect(policy.refusal(ofMachineFrom: Self.template(pulledFrom: "ghcr.io/acme/templates:1")) != nil)
        #expect(
            policy.refusal(ofMachineFrom: Self.template(pulledFrom: "ghcr.io/acme/templates:1", signedBy: key.id))
                == nil)
        #expect(
            policy.refusal(ofMachineFrom: Self.template(pulledFrom: "ghcr.io/acme/templates:1", signedBy: "rotated"))
                != nil)
    }

    @Test func theListIsTheOrganizationsOverThePersons() throws {
        let own = [RegistryReference(registry: "localhost:5000", repository: "mine")]
        #expect(
            ImageRepositoryList(policy: .unmanaged, own: own)
                == ImageRepositoryList(repositories: ["localhost:5000/mine"], managed: false))
        var policy = ManagedPolicy()
        policy.imageRepositories = [Self.base]
        policy.otherMachineSources = false
        policy.imageSigningKeys = [try Self.signer.key()]
        let list = ImageRepositoryList(policy: policy, own: own)
        #expect(list.repositories == ["ghcr.io/acme/templates"] && list.managed && !list.otherSourcesAllowed)
        #expect(list.signingKeys == [try Self.signer.key().id])
    }

    @Test func aRepositoryHasNoTagOrDigest() {
        #expect((try? ImageRepository.parse("ghcr.io/acme/templates").get()) == Self.base)
        #expect((try? ImageRepository.parse("ubuntu").get())?.description == "docker.io/library/ubuntu")
        #expect(throws: ImageRepositoryError.self) { try ImageRepository.parse("ghcr.io/acme/templates:1").get() }
        #expect(throws: ImageRepositoryError.self) { try ImageRepository.parse("Not Valid").get() }
    }

    @Test func refusalsNameTheirKeys() {
        for key in [ManagedKey.imageRepositories, .allowOtherMachineSources, .imageSigningKeys] {
            #expect(ManagedRefusal(key).description.contains("(managed key \(key.rawValue))"))
        }
        let unsigned = ImageTransferProblem.unsigned(reference: "ghcr.io/acme/templates:1")
        #expect(unsigned.description.contains("ImageSigningKeys"))
        var policy = ManagedPolicy()
        policy.otherMachineSources = false
        policy.imageSigningKeys = []
        #expect(policy.summary?.contains("AllowOtherMachineSources") == true)
        #expect(policy.summary?.contains("ImageSigningKeys") == true)
    }

    @Test func anImageIsNamedByItsRepositoryAndTag() {
        let image = OrganizationImage(
            repository: "ghcr.io/acme/templates", tag: "1.2", digest: "sha256:" + String(repeating: "b", count: 64),
            operatingSystem: .linux, size: 1 << 30)
        #expect(image.reference == "ghcr.io/acme/templates@sha256:" + String(repeating: "b", count: 64))
        #expect(image.suggestedName == "templates-1-2")
        #expect(image.shortDigest == String(repeating: "b", count: 12))
        #expect(image.isPullable)
        var unsigned = image
        unsigned.signature = .unsigned
        #expect(!unsigned.isPullable)
    }

    @Test func aPublisherIsOneShortLine() {
        #expect(ImagePushRequest.checkedPublisher("  Jane Doe ") == "Jane Doe")
        #expect(ImagePushRequest.checkedPublisher("a\nb") == nil)
        #expect(ImagePushRequest.checkedPublisher(String(repeating: "x", count: 257)) == nil)
        #expect(ImagePushRequest.checkedPublisher("") == nil)
    }
}
