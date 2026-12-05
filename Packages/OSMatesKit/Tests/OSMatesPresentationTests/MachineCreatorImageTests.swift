import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0197: the creator lists the organization's images after the library's templates; one already pulled makes its
// machine at once, another is pulled by its digest first, and one whose signature doesn't hold can't be chosen.
extension MachineCreatorModelTests {
    static let repository = "registry.example.com/acme/templates"
    static let imageDigest = "sha256:" + String(repeating: "e", count: 64)

    static func organizationImage(
        tag: String = "1.0", signature: ImageSignatureStatus? = nil, template: String? = nil
    ) -> OrganizationImage {
        OrganizationImage(
            repository: repository, tag: tag, digest: imageDigest, operatingSystem: .linux, size: 1 << 30,
            publisher: "Platform team", signature: signature, template: template)
    }

    func imageModel(
        images: FakeOrganizationImages, jobs: any JobService, taken: Set<String> = []
    ) async throws -> MachineCreatorModel {
        MachineCreatorModel(
            service: service, jobs: jobs, templates: try await supervisor.templates(), host: .fake,
            taken: MachineNameIndex(taken: taken),
            defaultUser: "me", organizationImages: images,
            logins: { repositories in
                repositories.isEmpty ? [:] : ["registry.example.com": RegistryCredential(username: "me", secret: "s")]
            })
    }

    func pulledTemplate(_ name: String) async throws -> MachineDetails {
        _ = try await supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        return try await supervisor.makeTemplate(of: name)
    }

    @Test func listsTheOrganizationsImagesWithTheLogins() async throws {
        let images = FakeOrganizationImages(
            list: ImageRepositoryList(repositories: [Self.repository], managed: true),
            images: [Self.organizationImage()],
            problems: [ImageRepositoryProblem(repository: "ghcr.io/acme/x", problem: "ghcr.io refused the login.")])
        let model = try await imageModel(images: images, jobs: jobs)

        await model.loadOrganizationImages()
        #expect(model.organizationImages == [Self.organizationImage()] && model.hasOrganizationSection)
        #expect(model.organizationImageProblems.map(\.repository) == ["ghcr.io/acme/x"])
        #expect(images.credentials == [["registry.example.com": RegistryCredential(username: "me", secret: "s")]])
    }

    @Test func noRepositoryShowsNothingAndARefusalShowsWhy() async throws {
        let none = FakeOrganizationImages(list: ImageRepositoryList(repositories: [], managed: false))
        let quiet = try await imageModel(images: none, jobs: jobs)
        await quiet.loadOrganizationImages()
        #expect(!quiet.hasOrganizationSection && none.credentials.isEmpty)

        let refused = FakeOrganizationImages(list: ImageRepositoryList(repositories: [Self.repository], managed: false))
        refused.fail(with: .editionRequired(.sharedImages, .free(.account)))
        let model = try await imageModel(images: refused, jobs: jobs)
        await model.loadOrganizationImages()
        #expect(model.hasOrganizationSection && model.organizationImagesFailure != nil)
    }

    @Test func anImageAlreadyPulledMakesItsMachineAtOnce() async throws {
        let template = try await pulledTemplate("golden")
        let image = Self.organizationImage(template: template.name)
        let images = FakeOrganizationImages(
            list: ImageRepositoryList(repositories: [Self.repository], managed: false), images: [image])
        let pulls = FakePullJobs()
        let model = try await imageModel(images: images, jobs: pulls, taken: ["golden"])
        await model.loadOrganizationImages()

        model.choose(id: MachineCreatorModel.id(of: image))
        #expect(model.step == .configure && model.chosenImage == image && model.chosenTemplate == nil)
        #expect(model.name == "templates-1-0" && model.canCreate)
        model.name = "web"
        let machine = try #require(await model.createFromImage())
        #expect(machine.name == "web" && machine.origin?.name == "golden")
        #expect(await pulls.pulls.isEmpty)
    }

    @Test func anotherImageIsPulledByItsDigestBeforeItsMachine() async throws {
        let template = try await pulledTemplate("templates-1-0-2")
        let image = Self.organizationImage()
        let images = FakeOrganizationImages(
            list: ImageRepositoryList(repositories: [Self.repository], managed: false), images: [image])
        let pulls = FakePullJobs(template: template)
        let model = try await imageModel(images: images, jobs: pulls, taken: ["templates-1-0-2"])
        await model.loadOrganizationImages()
        model.choose(image)
        model.name = "web"

        let machine = try #require(await model.createFromImage())
        #expect(machine.origin?.name == "templates-1-0-2")
        let pull = try #require(await pulls.pulls.first)
        #expect(pull.reference.description == "\(Self.repository)@\(Self.imageDigest)")
        #expect(pull.credential == RegistryCredential(username: "me", secret: "s"))
        #expect(model.pullProgress == nil)
    }

    @Test func aFailedPullMakesNoMachine() async throws {
        let image = Self.organizationImage()
        let images = FakeOrganizationImages(
            list: ImageRepositoryList(repositories: [Self.repository], managed: false), images: [image])
        let pulls = FakePullJobs(failure: .imageTransfer(.unsigned(reference: image.reference)))
        let model = try await imageModel(images: images, jobs: pulls)
        await model.loadOrganizationImages()
        model.choose(image)

        #expect(await model.createFromImage() == nil)
        #expect(model.failure != nil && !model.isCreating)
        #expect(try await supervisor.library().machines.isEmpty)
    }

    @Test func anImageWhoseSignatureDoesntHoldIsNotChosen() async throws {
        let unsigned = Self.organizationImage(signature: .unsigned)
        let images = FakeOrganizationImages(
            list: ImageRepositoryList(repositories: [Self.repository], managed: true, signingKeys: []),
            images: [unsigned])
        let model = try await imageModel(images: images, jobs: jobs)
        await model.loadOrganizationImages()

        model.choose(id: MachineCreatorModel.id(of: unsigned))
        #expect(model.step == .chooseSystem && model.chosenImage == nil)
    }
}
