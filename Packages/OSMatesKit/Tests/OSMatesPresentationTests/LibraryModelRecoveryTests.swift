import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0104: the library's alert and detail offer what the library performs of a failure's actions.
extension LibraryModelTests {
    func macOS(_ name: String) async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: name, operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "ana"))
        try await store.update(machine)
        return machine
    }

    @Test func aRefusedThirdMacOSMachineOffersWaitToStartAndWaitsThen() async throws {
        let mac1 = try await macOS("mac1")
        let mac2 = try await macOS("mac2")
        _ = try await macOS("mac3")
        try await runMachine(mac1, worker: 7)
        try await runMachine(mac2, worker: 8)
        let model = makeModel()
        let running = try await run(model)

        await model.start(try #require(item(model, "mac3")))
        let failure = try #require(model.failure)
        let alert = failure.recoverable(title: "mac3 could not start")
        let wait = RecoveryAction.start(machine: "mac3", withoutNetwork: false, queue: true)
        #expect(alert.actions == [wait])
        #expect(alert.errorDescription == "mac3 could not start")
        #expect(alert.recoverySuggestion == alert.explanation.description)

        #expect(await model.perform(wait, for: failure) == nil)
        try await eventually(timeout: .seconds(3)) { item(model, "mac3")?.canCancelStart == true }
        #expect(item(model, "mac3")?.startWait?.running == ["mac1", "mac2"])
        await model.cancelStart(try #require(item(model, "mac3")))
        try await eventually(timeout: .seconds(3)) { item(model, "mac3")?.state == .stopped }
        running.cancel()
    }

    // A notice's Start acts on its machine by ID: one renamed since starts, and one that took its name does not, also
    // while the listing still has the old name (ADR-0110 point 11).
    @Test func aNoticesActionTargetsItsMachineWhateverItsName() async throws {
        var dev = try await machine("dev")
        let model = makeModel()
        try await model.reloadListing()
        let start = RecoveryAction.start(machine: "dev", withoutNetwork: false, queue: false)
        dev.name = "dev-2"
        dev.hostName = "dev-2"
        try await store.update(dev)
        _ = try await machine("dev")
        #expect(item(model, "dev")?.id == dev.id, "the listing is from before")

        await model.perform(start, onMachine: VirtualMachineID())
        #expect(launcher.launched.isEmpty, "a machine no longer there")
        await model.perform(start, onMachine: dev.id)

        #expect(launcher.launched == [dev.id])
    }

    // Nor does a notice's Resume go to a creation that took the name of one deleted since it was listed.
    @Test func aNoticesResumeTargetsItsCreationWhateverTookItsName() async throws {
        let away = Explanation(problem: "The network went away.")
        let cut = MachineCreation(request: request("cut"), failure: away)
        await store.record(cut)
        let model = makeModel()
        try await model.reloadListing()
        _ = await library.discardCreation(cut.id, removingPartial: true)
        let taker = MachineCreation(request: request("cut"), failure: away)
        await store.record(taker)
        #expect(item(model, "cut")?.id == cut.id, "the listing is from before")

        await model.perform(.resumeCreation(name: "cut", file: nil), onMachine: cut.id)

        try await eventually(timeout: .seconds(3)) { model.failure != nil }
        #expect(model.failure?.action == .resume && model.failure?.machine == "cut")
        #expect(try await library.creations().map(\.id) == [taker.id])
        #expect(try await library.creations().first?.failure == away, "not resumed")
    }

    @Test func aStartFromTheDiskDiscardsTheMemoryThenStarts() async throws {
        let dev = try await machine("dev")
        await store.suspend(
            dev.id, Suspension(savedAt: .now, hostBuild: nil, bytes: 1 << 30, flushed: true, networkPath: .direct))
        let model = makeModel()
        let running = try await run(model)
        launcher.nextWorker = 12

        #expect(await model.perform(.startFromDisk(machine: "dev")) == nil)

        #expect(await store.suspensions[dev.id] == nil)
        #expect(launcher.launched == [dev.id])
        running.cancel()
    }

    // A creation whose file was refused or cut asks its detail for another; Delete removes it.
    @Test func resumingACreationThatNeedsAFileAsksItsDetailForOneAndDeleteRemovesIt() async throws {
        let request = MachineRequest(
            name: "win", image: WindowsInstallation.catalogID, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            installationFileName: "Win11_Arm64.iso", password: "secret")
        await store.record(
            MachineCreation(
                request: request, phase: .copy,
                installationFile: InstallationFileRecord(name: "Win11_Arm64.iso", size: 3)))
        await supervisor.resume()
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "win")?.needsInstallationFile == true }
        let win = try #require(item(model, "win"))

        #expect(await model.perform(.resumeCreation(name: "win", file: .iso)) == nil)

        #expect(model.fileRequest == win.id && model.selection == win.id)
        #expect(launcher.launched.isEmpty, "nothing resumes without the file")
        model.fileRequestTaken()
        #expect(model.fileRequest == nil)

        #expect(await model.perform(.delete(name: "win")) == nil)
        try await eventually(timeout: .seconds(3)) { item(model, "win") == nil }
        #expect(try await supervisor.library().creations.isEmpty)
        running.cancel()
    }

    @Test func eachFailureOffersWhatTheLibraryDoes() async throws {
        let creating = LibraryModel.Failure(
            action: .create, machine: "win", error: ServiceError.creationExists("win", interrupted: true))
        #expect(
            creating.recoverable(title: "").actions == [
                .resumeCreation(name: "win", file: nil), .delete(name: "win"),
            ])
        let busy = LibraryModel.Failure(
            action: .create, machine: "win", error: ServiceError.creationExists("win", interrupted: false))
        #expect(busy.recoverable(title: "").actions.isEmpty)
        let key = LibraryModel.Failure(
            action: .renewHostKey, machine: "dev", error: ServiceError.sshHostKeyChanged("dev"), sshApp: .terminal)
        #expect(key.recoverable(title: "").actions == [.renewHostKey(machine: "dev")])
        let words = LibraryModel.Failure(action: .start, machine: "dev", error: ServiceError.noWorkspace("dev"))
        #expect(words.recoverable(title: "").actions.isEmpty, "a workspace is copied in elsewhere; the words say so")
        let page = try #require(
            await makeModel().perform(.openPage(.windowsArm64Download)))
        #expect(page == OSMatesLink.windowsArm64Download.url)
    }
}
