import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Rename… edits the name in place: Return renames, the same name or an emptied field sends nothing, and a refused name
// keeps the field with why (ADR-0235).
extension LibraryModelTests {
    @Test func renamesInPlaceByTheMachinesIdentifier() async throws {
        _ = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        let dev = try #require(item(model, "dev"))

        model.beginRenaming(dev)
        #expect(model.renaming == dev.id && model.selection == dev.id)
        await model.rename(dev, to: " Build  Server ")

        #expect(model.renaming == nil && model.renameRefusal == nil)
        try await eventually(timeout: .seconds(3)) { item(model, "Build Server") != nil }
        #expect(item(model, "Build Server")?.hostName == "dev")
        running.cancel()
    }

    @Test func theSameNameOrAnEmptyFieldSendsNothing() async throws {
        _ = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        let dev = try #require(item(model, "dev"))

        model.beginRenaming(dev)
        await model.rename(dev, to: "dev")
        #expect(model.renaming == nil)
        model.beginRenaming(dev)
        await model.rename(dev, to: "  ")
        #expect(model.renaming == nil && item(model, "dev") != nil)
        running.cancel()
    }

    @Test func aRefusedNameKeepsTheField() async throws {
        _ = try await machine("dev")
        _ = try await machine("web")
        let model = makeModel()
        let running = try await run(model)
        let web = try #require(item(model, "web"))

        model.beginRenaming(web)
        await model.rename(web, to: "DEV")
        #expect(model.renaming == web.id)
        #expect(model.renameRefusal == MachineNameRefusal(name: "DEV", problem: .init(.name, .nameTaken("DEV"))))
        await model.rename(web, to: "a/b")
        #expect(model.renameRefusal?.problem == MachineRequestProblem(.name, .name(.separator)))
        model.cancelRenaming()
        #expect(model.renaming == nil && model.renameRefusal == nil)
        running.cancel()
    }

    @Test func theSearchFindsAHostName() async throws {
        _ = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        let dev = try #require(item(model, "dev"))
        model.beginRenaming(dev)
        await model.rename(dev, to: "Build Server")
        try await eventually(timeout: .seconds(3)) { item(model, "Build Server") != nil }

        model.searchText = "dev"
        #expect(model.visibleItems.map(\.name) == ["Build Server"])
        running.cancel()
    }
}

// Rename… is the library's and the Machine menu's, never a creation's (ADR-0235).
@Suite struct MachineRenameActionTests {
    @Test func renamesALibraryMachineATemplateAndATemporaryOne() {
        for origin: MachineCondition.Origin in [.library, .template, .temporary] {
            let condition = MachineCondition(phase: .stopped, origin: origin)
            #expect(MachineActions(condition).allows(.rename), "\(origin)")
        }
        let running = MachineCondition(phase: .running, origin: .library, hasWorker: true)
        #expect(MachineActions(running).allows(.rename), "a running machine takes a new name too")
        #expect(MachineActions(MachineCondition(phase: .running, origin: .specFile)).refusal(of: .rename) != nil)
        #expect(
            MachineActions(MachineCondition(phase: .creationInterrupted, origin: .library)).refusal(of: .rename) != nil)
    }

    @Test func showsInTheContextMenuAndTheMachineMenu() {
        let actions = MachineActions(MachineCondition(phase: .stopped, origin: .library))
        #expect(actions.items(in: .libraryContextMenu).joined().contains { $0.action == .rename })
        #expect(actions.items(in: .machineMenu).joined().contains { $0.action == .rename })
        #expect(!actions.items(in: .machineWindowMenu).joined().contains { $0.action == .rename })
    }
}
