import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Settings > Storage > Backups goes through osmatesd, and the detail counts the space outside its poll (ADR-0124).
extension LibraryModelTests {
    @Test func turnsBackupsOnThroughOsmatesd() async throws {
        let model = makeModel()
        let running = try await run(model)
        #expect(!model.backsUpMachines)

        await model.setBacksUpMachines(true)

        #expect(model.backsUpMachines && model.backupsFailure == nil)
        #expect(service.calls("setMachineBackups") == 1)
        #expect(try await supervisor.status().backsUpMachines)
        #expect(await store.backupSwitches == [false])
        running.cancel()
    }

    @Test func saysWhyBackupsDidNotChange() async throws {
        let model = makeModel()
        let running = try await run(model)
        await store.failBackupSwitches(with: ServiceError.storageFailed("Operation not permitted"))

        await model.setBacksUpMachines(true)

        #expect(model.backupsFailure != nil)
        running.cancel()
    }

    // A change from the command line shows once Settings shows.
    @Test func refreshesTheBackupSettingWhenSettingsShows() async throws {
        let model = makeModel()
        let running = try await run(model)
        try await supervisor.setMachineBackups(included: true)
        #expect(!model.backsUpMachines)

        await model.refreshStatus()

        #expect(model.backsUpMachines)
        running.cancel()
    }

    // The poll every 5 seconds asks for the guest only and keeps what was counted.
    @Test func asksSpaceOnlyOutsideThePoll() async throws {
        let dev = try await machine("dev")
        let space = MachineSpace(bundle: SpaceUsage(logical: 9 << 30, allocated: 3 << 30))
        await store.setSpace(space, of: dev.id)
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)

        model.selection = dev.id
        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.space == space }
        let counted = service.calls("infoWithSpace")
        #expect(counted >= 1)
        let asked = service.calls("info")

        model.isActive = true
        try await eventually(timeout: .seconds(3)) { service.calls("info") >= asked + 3 }

        #expect(service.calls("infoWithSpace") == counted)
        #expect(model.selectedInfo?.space == space)
        try await model.reloadListing()
        #expect(service.calls("library") >= 2)
        #expect(service.calls("libraryWithSpace") == 0, "the app's listing asks none")
        running.cancel()
    }

    // A poll while the selection's space is counted leaves that request to answer.
    @Test func thePollLeavesTheSpaceRequestToAnswer() async throws {
        let dev = try await machine("dev")
        let space = MachineSpace(bundle: SpaceUsage(logical: 9 << 30, allocated: 3 << 30))
        await store.setSpace(space, of: dev.id)
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)
        service.holdSpaceRequests()
        defer { service.releaseSpaceRequests() }

        model.selection = dev.id
        try await eventually(timeout: .seconds(3)) { service.heldSpaceRequests == 1 }
        let asked = service.calls("info")
        model.isActive = true
        try await Task.sleep(for: Self.modelTiming.thumbnailPoll * 10)
        #expect(service.calls("info") == asked, "no poll replaced it")

        service.releaseSpaceRequests()

        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.space == space }
        try await eventually(timeout: .seconds(3)) { service.calls("info") >= asked + 3 }
        #expect(model.selectedInfo?.space == space, "the poll keeps it")
        running.cancel()
    }
}
