import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The creator offers the library's templates before the images; a template's machine is its clone, made at once under a
// name numbered past the template's (ADR-0161).
extension MachineCreatorModelTests {
    @Test func makesAMachineFromATemplate() async throws {
        _ = try await supervisor.createMachine(
            MachineRequest(name: "base", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.makeTemplate(of: "base")
        let templates = try await supervisor.library().templates
        let model = MachineCreatorModel(
            service: service, jobs: jobs, templates: try await supervisor.templates(), host: .fake,
            taken: MachineNameIndex(taken: ["base"]), defaultUser: "me", templateMachines: templates)

        model.choose(id: MachineCreatorModel.id(of: try #require(templates.first)))
        #expect(model.step == .configure && model.chosenTemplate?.name == "base" && model.choice == nil)
        #expect(model.name == "base 2" && model.hostName == "base-2" && model.canCreate)
        model.name = "BASE"
        #expect(model.problems(for: .name).map(\.reason) == [.nameTaken("BASE")] && !model.canCreate)
        model.name = "a/b"
        #expect(model.problems(for: .name).map(\.reason) == [.name(.separator)])
        model.name = "Web Server"
        #expect(model.hostName == "web-server", "the host name follows the name")

        let machine = try #require(await model.createFromTemplate())
        #expect(machine.name == "Web Server" && machine.hostName == "web-server" && !machine.isTemplate)
        #expect(machine.origin?.name == "base" && machine.origin?.templateSince != nil)
        #expect(try await supervisor.library().templates.first?.machines.map(\.name) == ["Web Server"])
    }

    // ADR-0176: a macOS template's machine gets a new machine identifier unless the person keeps the template's, and
    // the form says which.
    @Test func aMacOSTemplatesMachineKeepsItsIdentifierWhenAsked() async throws {
        let base = MachineConfiguration(
            name: "xcode", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2),
            source: ImageSource(image: RestoreImage.catalogID, build: "26A434", version: "27.0.1"),
            account: GuestAccount(user: "ana"))
        try await store.update(base)
        store.setMachineIdentifier(Data([1, 2, 3]), of: base.id)
        _ = try await supervisor.makeTemplate(of: "xcode")
        let templates = try await supervisor.library().templates
        let model = MachineCreatorModel(
            service: service, jobs: jobs, templates: try await supervisor.templates(), host: .fake,
            taken: MachineNameIndex(taken: ["xcode"]), defaultUser: "me", templateMachines: templates)
        model.choose(id: MachineCreatorModel.id(of: try #require(templates.first)))
        model.name = "ios"

        #expect(model.offersTemplateIdentity && model.templateIdentity == .new)
        #expect(model.templateIdentityNote == "iCloud in ios may ask for your Apple Account again.")
        model.templateIdentity = .keep
        #expect(
            model.templateIdentityNote
                == "ios keeps the machine identifier of xcode, so only one machine with it runs at a time. A second "
                + "copy running at once would get a new identity, and iCloud in it would ask you to sign in again.")

        let machine = try #require(await model.createFromTemplate())
        #expect(machine.origin?.keptIdentifier == true)
        #expect(store.machineIdentifier(of: machine.id) == Data([1, 2, 3]))
    }

    @Test func aLinuxTemplateOffersNoIdentifier() async throws {
        _ = try await supervisor.createMachine(
            MachineRequest(name: "base", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.makeTemplate(of: "base")
        let templates = try await supervisor.library().templates
        let model = MachineCreatorModel(
            service: service, jobs: jobs, templates: try await supervisor.templates(), host: .fake,
            taken: MachineNameIndex(taken: ["base"]), defaultUser: "me", templateMachines: templates)
        model.choose(id: MachineCreatorModel.id(of: try #require(templates.first)))
        model.templateIdentity = .keep

        #expect(!model.offersTemplateIdentity && model.templateIdentityNote == nil)
        let machine = try #require(await model.createFromTemplate())
        #expect(machine.origin?.keptIdentifier == nil)
    }

    // ADR-0176 point 4: a template of a macOS older than 15 says the first sentence alone, and nothing of iCloud for a
    // new identity; an empty name reads as the new machine.
    @Test func anOlderMacOSTemplateSaysNothingOfICloud() async throws {
        let source = ImageSource(image: RestoreImage.catalogID, build: "23G93", version: "14.6.1")
        let base = MachineConfiguration(
            name: "sonoma", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), source: source,
            account: GuestAccount(user: "ana"))
        try await store.update(base)
        _ = try await supervisor.makeTemplate(of: "sonoma")
        let templates = try await supervisor.library().templates
        func model(sources: [VirtualMachineID: ImageSource]) async throws -> MachineCreatorModel {
            let model = MachineCreatorModel(
                service: service, jobs: jobs, templates: try await supervisor.templates(), host: .fake,
                taken: MachineNameIndex(taken: ["sonoma"]), defaultUser: "me", templateMachines: templates,
                templateSources: sources)
            model.choose(id: MachineCreatorModel.id(of: try #require(templates.first)))
            model.name = ""
            return model
        }

        let older = try await model(sources: [base.id: source])
        #expect(older.templateIdentityNote == nil)
        older.templateIdentity = .keep
        #expect(
            older.templateIdentityNote
                == "The new machine keeps the machine identifier of sonoma, so only one machine with it runs at a time."
        )

        let unknown = try await model(sources: [:])
        #expect(unknown.templateIdentityNote == "iCloud in the new machine may ask for your Apple Account again.")
    }
}
