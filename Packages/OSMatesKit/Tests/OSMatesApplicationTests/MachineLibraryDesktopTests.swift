import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A desktop machine is Debian's cloud image staged with the desktop's parts in its seed (ADR-0136).
extension MachineLibraryTests {
    func stageDesktop(userData: GuestUserData? = nil) async throws
        -> (MachineCreation, MachineConfiguration, VirtualMachineSpec)
    {
        var request = request("desk", image: "debian-13-desktop")
        request.display = DisplaySpec(width: 1280, height: 800)
        request.userData = userData
        let creation = try await library.beginCreation(request, file: nil)
        return try await library.stageLinuxSetUp(creation) { _ in }
    }

    // Before macOS 27 the set-up boot runs on the OSMates engine with EDK2 in the bundle; on 27 on Apple
    // Virtualization, which starts it faster (ADR-0223).
    @Test func aDesktopsSetUpRunsOnItsEngineOnThisMac() async throws {
        let floor = MachineLibrary.fake(store: store, images: images, host: .fakeOnTheFloor)
        var request = request("floor", image: "debian-13-desktop")
        request.display = DisplaySpec(width: 1280, height: 800)
        let (_, machine, install) = try await floor.stageLinuxSetUp(
            try await floor.beginCreation(request, file: nil)
        ) { _ in }
        #expect(machine.engine == .hypervisor && install.boot.engine == .hypervisor)
        #expect(await store.stagedFirmware[machine.id] != nil)
        #expect(machine.sound != nil && machine.acceleratedGraphics == true)

        let (_, current, _) = try await stageDesktop()
        #expect(current.engine == .virtualization && current.chosenEngine == nil)
        #expect(await store.stagedFirmware[current.id] == nil)
        #expect(current.sound != nil && current.acceleratedGraphics == true)
    }

    @Test func aDesktopRecordsItsTemplateAsItsImage() async throws {
        let (creation, machine, install) = try await stageDesktop()

        #expect(machine.source?.image == "debian-13-desktop")
        #expect(machine.source?.digest == FileDigest(algorithm: .sha512, hex: "ab").description, "Debian's image")
        #expect(await images.requests == ["debian-13"])
        #expect(creation.phase == .install)
        #expect(await store.records[creation.id]?.phase == .install)
        #expect(await store.staged[machine.id] == machine, "staged, not in the library yet")
        #expect(await store.configurations[machine.id] == nil)
        #expect(await store.seeds[machine.id]?.desktop == .xfce)
        #expect(install.network != nil && install.suspension == nil)
        #expect(install.serialConsoleLog == store.stagingBundle(for: machine.id).serialLog)
    }

    // A desktop gets 3D acceleration unless asked not to; another machine with a display when asked (ADR-0157).
    @Test func aDesktopHasAccelerationAndAnotherMachineWhenAsked() async throws {
        let (_, desktop, install) = try await stageDesktop()
        #expect(desktop.acceleratedGraphics == true && install.hasAcceleratedGraphics)

        var without = request("desk-2", image: "debian-13-desktop")
        without.acceleratedGraphics = false
        let creation = try await library.beginCreation(without, file: nil)
        #expect(try await library.stageLinuxSetUp(creation) { _ in }.1.acceleratedGraphics == nil)

        #expect(try await create(request("plain")).acceleratedGraphics == nil)
        var asked = request("asked")
        asked.acceleratedGraphics = true
        #expect(try await create(asked).acceleratedGraphics == true)
        var headless = request("headless")
        headless.display = nil
        headless.acceleratedGraphics = true
        await #expect(throws: ServiceError.self) { _ = try await self.create(headless) }
    }

    @Test func aSeedWrittenAgainKeepsTheDesktop() async throws {
        let (_, machine, _) = try await stageDesktop()
        try await store.commitStaged(machine.id)

        try await library.refreshSeed(of: machine)

        #expect(await store.rewrittenSeeds[machine.id]?.last?.desktop == .xfce)
        let plain = try await create(request("plain"))
        try await library.refreshSeed(of: plain)
        #expect(await store.rewrittenSeeds[plain.id]?.last?.desktop == nil)
    }

    @Test func aCloneSeedHasTheDesktopAndNoUserData() async throws {
        let userData = try GuestUserData(Data("#cloud-config\nruncmd: [true]\n".utf8))
        let (_, machine, _) = try await stageDesktop(userData: userData)
        #expect(await store.seeds[machine.id]?.personsUserData == userData)
        try await store.commitStaged(machine.id)

        let clone = try await library.clone(
            machine, files: nil, snapshot: nil, as: "desk-2", isEphemeral: false, owner: nil)

        let seed = try #require(await store.seeds[clone.id])
        #expect(seed.desktop == .xfce && seed.personsUserData == nil)
        #expect(clone.source?.image == "debian-13-desktop")
    }

    @Test func aDesktopNeedsRoomForItsPackages() async throws {
        let estimate = try await library.estimate(template: "debian-13-desktop", diskSize: 32 << 30, file: nil)
        let plain = try await library.estimate(template: "debian-13", diskSize: 32 << 30, file: nil)
        #expect(estimate.download == plain.download, "Debian's image")
        #expect(estimate.system - plain.system == (3 << 30) - (1 << 30))
    }
}
