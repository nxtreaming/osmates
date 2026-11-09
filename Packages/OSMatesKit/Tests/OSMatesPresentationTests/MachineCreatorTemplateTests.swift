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
            takenNames: ["base"], defaultUser: "dat", templateMachines: templates)

        model.choose(id: MachineCreatorModel.id(of: try #require(templates.first)))
        #expect(model.step == .configure && model.chosenTemplate?.name == "base" && model.choice == nil)
        #expect(model.name == "base-2" && model.canCreate)
        model.name = "base"
        #expect(model.problems(for: .name).map(\.reason) == [.nameTaken] && !model.canCreate)
        model.name = "Web"
        #expect(model.problems(for: .name).map(\.reason) == [.nameNotALabel])
        model.name = "web"

        let machine = try #require(await model.createFromTemplate())
        #expect(machine.name == "web" && !machine.isTemplate)
        #expect(machine.origin?.name == "base" && machine.origin?.templateSince != nil)
        #expect(try await supervisor.library().templates.first?.machines.map(\.name) == ["web"])
    }
}
