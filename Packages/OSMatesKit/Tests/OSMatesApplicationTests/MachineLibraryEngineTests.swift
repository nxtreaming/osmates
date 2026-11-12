import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A Linux machine from a cloud image on the engine its creation chose (ADR-0187).
@Suite(.timeLimit(.minutes(1))) struct MachineLibraryEngineTests {
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let library: MachineLibrary

    init() {
        library = .fake(store: store, images: images)
    }

    func create(_ image: String, engine: VirtualMachineEngineKind?, name: String) async throws -> MachineConfiguration {
        var request = MachineRequest(template: try #require(MachineTemplate.named(image)), name: name)
        request.engine = engine
        let creation = try await library.beginCreation(request, file: nil)
        return try await library.finishLinuxCreation(creation) { _ in }
    }

    // The engine's machine keeps EDK2 without Secure Boot in its bundle, points its kernel at the PL011, and has
    // its sound settings, a processor and no Secure Boot, whatever the image's loader.
    @Test(arguments: ["debian-13", "ubuntu-26.04", "fedora-44"])
    func stagesTheEnginesFirmwareAndConsole(image: String) async throws {
        await images.setCatalogLoaderSigners(["Microsoft Corporation UEFI CA 2011"])
        let machine = try await create(image, engine: .hypervisor, name: "engine")
        #expect(machine.chosenEngine == .hypervisor && machine.engine == .hypervisor)
        #expect(machine.secureBoot == nil)
        #expect(machine.sound == SoundSettings(muted: false, microphone: false))
        #expect(machine.processor == .standard)
        #expect(await images.requests.contains(FirmwarePackage.edk2.id))
        #expect(await store.stagedFirmware[machine.id] == FakeImageProvider.firmware(.edk2, version: "1"))
        #expect(await store.seeds[machine.id]?.console == .pl011)
        let spec = machine.spec(in: store.bundle(for: machine.id))
        #expect(spec.boot.engine == .hypervisor)
        try spec.validate()
    }

    @Test func theFrameworksMachineIsAsBefore() async throws {
        await images.setCatalogLoaderSigners(["Microsoft Corporation UEFI CA 2011"])
        let machine = try await create("debian-13", engine: nil, name: "framework")
        #expect(machine.chosenEngine == nil && machine.engine == .virtualization)
        #expect(machine.secureBoot == true)
        #expect(machine.sound == nil && machine.processor == nil)
        #expect(await !images.requests.contains(FirmwarePackage.edk2.id))
        #expect(await store.stagedFirmware[machine.id] == nil)
        #expect(await store.seeds[machine.id]?.console == .virtio)
    }

    @Test func refusesAnEngineTheImageDoesNotRunOn() async throws {
        var request = MachineRequest(template: try #require(MachineTemplate.named("debian-13-desktop")), name: "desk")
        request.display = DisplaySpec(width: 1280, height: 800)
        request.engine = .hypervisor
        await #expect(
            throws: ServiceError.machineRequestRefused(
                MachineRequestProblem(.engine, .engineNotForTemplate(.hypervisor)))
        ) {
            _ = try await library.beginCreation(request, file: nil)
        }
    }

    @Test func refusesSecureBootOnTheEngine() async throws {
        var request = MachineRequest(template: try #require(MachineTemplate.named("debian-13")), name: "sb")
        request.engine = .hypervisor
        request.secureBoot = true
        await #expect(
            throws: ServiceError.machineRequestRefused(MachineRequestProblem(.secureBoot, .secureBootNotForSystem))
        ) {
            _ = try await library.beginCreation(request, file: nil)
        }
    }

    // A clone keeps its source's engine and gets its own VM Generation ID there, as a Windows clone does.
    @Test func aCloneKeepsTheEngine() async throws {
        let machine = try await create("debian-13", engine: .hypervisor, name: "source")
        let clone = try await library.clone(
            machine, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)
        #expect(clone.engine == .hypervisor)
        #expect(await store.seeds[clone.id]?.console == .pl011)
    }
}
