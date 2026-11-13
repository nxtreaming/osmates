import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A FreeBSD machine from its cloud image on the engine, set up by nuageinit and without a guest agent (ADR-0207).
@Suite(.timeLimit(.minutes(1))) struct MachineLibraryFreeBSDTests {
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let library: MachineLibrary

    init() {
        library = .fake(store: store, images: images)
    }

    func create(name: String, user: String? = nil, keys: [String] = []) async throws -> MachineConfiguration {
        var request = MachineRequest(template: try #require(MachineTemplate.named(GuestImage.freeBSDID)), name: name)
        request.user = user
        request.authorizedKeys = keys
        let creation = try await library.beginCreation(request, file: nil)
        return try await library.finishFreeBSDCreation(creation) { _ in }
    }

    @Test func stagesTheEnginesFirmwareAndNuageinitsSeed() async throws {
        let machine = try await create(name: "bsd", user: "dat", keys: ["ssh-ed25519 AAAAC3Nza dat@mac"])
        #expect(machine.operatingSystem == .freeBSD && machine.engine == .hypervisor && machine.chosenEngine == nil)
        #expect(machine.processor == .standard && machine.secureBoot == nil && machine.rosetta == nil)
        #expect(machine.display == DisplaySpec(width: 1280, height: 800) && machine.clipboard == .off)
        #expect(machine.source?.image == GuestImage.freeBSDID && machine.source?.linuxLocale == nil)
        #expect(await store.stagedFirmware[machine.id] == FakeImageProvider.firmware(.edk2, version: "1"))
        #expect(await store.seeds[machine.id] == nil)
        let seed = try #require(await store.nuageinitSeeds[machine.id])
        #expect(seed.hostname == "bsd" && seed.user == "dat")
        #expect(seed.authorizedKeys == ["ssh-ed25519 AAAAC3Nza dat@mac"])
        #expect(seed.instanceID == machine.id.description.lowercased())

        let spec = machine.spec(in: store.bundle(for: machine.id))
        let bundle = store.bundle(for: machine.id)
        guard case .firmware(let boot) = spec.boot else {
            Issue.record("FreeBSD boots the engine's firmware")
            return
        }
        #expect(boot.tpmState == nil && boot.realTimeClock == nil)
        #expect(spec.disks.map(\.image) == [bundle.rootDisk, bundle.seed] && spec.disks.last?.readOnly == true)
        #expect(spec.guestSystem == .freeBSD && spec.serialConsoleLog == bundle.serialLog)
        #expect(!spec.takesRosetta && !spec.takesAcceleratedGraphics && spec.takesSound)
        try spec.validate()
    }

    // nuageinit reads it only from a disk that never started, but a clone of one has to find it.
    @Test func aCloneGetsASeedOfItsOwn() async throws {
        let machine = try await create(name: "source")
        let clone = try await library.clone(
            machine, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)
        #expect(clone.operatingSystem == .freeBSD && clone.engine == .hypervisor)
        #expect(await store.nuageinitSeeds[clone.id]?.hostname == "copy")
        #expect(await store.seeds[clone.id] == nil)
    }

    @Test func refusesWhatOnlyTheAgentCarriesOut() async throws {
        let machine = try await create(name: "bsd")
        let spec = machine.spec(in: store.bundle(for: machine.id))
        #expect(throws: NoGuestAgentError("Shared folders")) {
            try MachineSettingChange.share(SharedFolder(name: "src", folder: URL(filePath: "/tmp"))).validate(
                for: spec)
        }
        #expect(throws: ClipboardError.self) {
            try MachineSettingChange.clipboard(.both).validate(for: spec)
        }
        await #expect(throws: ServiceError.self) {
            try await library.setPassword("secret", of: machine)
        }
    }

    @Test func refusesTheOtherEngineALocaleAndRoot() async throws {
        let template = try #require(MachineTemplate.named(GuestImage.freeBSDID))
        var request = MachineRequest(template: template, name: "bsd")
        request.engine = .virtualization
        await #expect(
            throws: ServiceError.machineRequestRefused(
                MachineRequestProblem(.engine, .engineNotForTemplate(.virtualization)))
        ) {
            _ = try await library.beginCreation(request, file: nil)
        }
        request = MachineRequest(template: template, name: "bsd")
        request.locale = LocaleChoices(languages: ["de"])
        await #expect(
            throws: ServiceError.machineRequestRefused(MachineRequestProblem(.language, .localeNotForSystem))
        ) {
            _ = try await library.beginCreation(request, file: nil)
        }
        request = MachineRequest(template: template, name: "bsd")
        request.user = "root"
        await #expect(throws: ServiceError.machineRequestRefused(MachineRequestProblem(.user, .rootUser))) {
            _ = try await library.beginCreation(request, file: nil)
        }
    }
}
