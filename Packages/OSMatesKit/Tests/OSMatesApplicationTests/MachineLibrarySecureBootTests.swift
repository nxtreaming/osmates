import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A new Linux machine's Secure Boot from its image's loader, for the catalog's images and any other alike (ADR-0167).
@Suite(.timeLimit(.minutes(1))) struct MachineLibrarySecureBootTests {
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let library: MachineLibrary

    static let microsoft = ["Microsoft Corporation UEFI CA 2011"]
    static let url = URL(string: "https://dl.example/opensuse/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2")!

    init() {
        library = .fake(store: store, images: images)
    }

    func create(_ request: MachineRequest, file: HandedFile? = nil) async throws -> MachineConfiguration {
        let creation = try await library.beginCreation(request, file: file)
        return try await library.finishLinuxCreation(creation, media: file) { _ in }
    }

    func debian(_ name: String, secureBoot: Bool? = nil) -> MachineRequest {
        var request = MachineRequest(template: MachineTemplate.named("debian-13")!, name: name)
        request.secureBoot = secureBoot
        return request
    }

    func image(_ name: String, secureBoot: Bool? = nil) -> MachineRequest {
        var request = MachineRequest(template: .linuxImage, name: name)
        request.imageURL = Self.url
        request.checksum = .digest(FileDigest(algorithm: .sha256, hex: String(repeating: "d", count: 64)))
        request.secureBoot = secureBoot
        return request
    }

    @Test func aSignedLoaderTurnsItOnForACatalogImageAndAnother() async throws {
        await images.setCatalogLoaderSigners(Self.microsoft)
        #expect(try await create(debian("signed")).secureBoot == true)
        await images.setDiskImageInfo(
            DiskImageInfo(
                format: .qcow2, virtualSize: 10 << 30, bootLoader: "\\EFI\\BOOT\\BOOTAA64.EFI on partition 2",
                loaderSigners: ["Microsoft Corporation UEFI CA 2011", "Microsoft UEFI CA 2023"]))
        #expect(try await create(image("leap")).secureBoot == true)
    }

    // Fedora 44's shim, signed under the 2023 CA alone, did not start its system with Secure Boot on: Automatic leaves
    // the store as for an unsigned loader, and On is still taken.
    @Test func aLoaderSignedUnderThe2023CAAloneLeavesTheStoreUnlessAsked() async throws {
        await images.setCatalogLoaderSigners(["Microsoft UEFI CA 2023"])
        #expect(try await create(debian("fedora-like")).secureBoot == nil)
        #expect(try await create(debian("asked", secureBoot: true)).secureBoot == true)
        await images.setDiskImageInfo(
            DiskImageInfo(
                format: .qcow2, virtualSize: 10 << 30, bootLoader: "\\EFI\\BOOT\\BOOTAA64.EFI on partition 2",
                loaderSigners: ["Microsoft UEFI CA 2023"]))
        #expect(try await create(image("fedora")).secureBoot == nil)
    }

    @Test func anUnsignedLoaderLeavesTheStoreAlone() async throws {
        await images.setCatalogLoaderSigners([])
        #expect(try await create(debian("plain")).secureBoot == nil)
        await images.setDiskImageInfo(
            DiskImageInfo(
                format: .qcow2, virtualSize: 10 << 30, bootLoader: "\\EFI\\BOOT\\BOOTAA64.EFI", loaderSigners: []))
        #expect(try await create(image("alpine")).secureBoot == nil)
    }

    @Test func aRequestTurnsItOff() async throws {
        await images.setCatalogLoaderSigners(Self.microsoft)
        #expect(try await create(debian("off", secureBoot: false)).secureBoot == false)
    }

    @Test func refusesItForAnUnsignedLoaderBeforeStaging() async throws {
        let loader = "\\EFI\\BOOT\\BOOTAA64.EFI on partition 1 (EFI system)"
        await images.setDiskImageInfo(
            DiskImageInfo(format: .qcow2, virtualSize: 10 << 30, bootLoader: loader, loaderSigners: []))
        await #expect(throws: ServiceError.secureBootNeedsSignedLoader(loader: loader)) {
            _ = try await create(image("alpine-sb", secureBoot: true))
        }
        #expect(await store.staged.isEmpty)
        await images.setCatalogLoaderSigners(nil)
        await #expect(throws: ServiceError.secureBootNeedsSignedLoader(loader: nil)) {
            _ = try await create(debian("unknown", secureBoot: true))
        }
    }

    @Test func clonesKeepIt() async throws {
        await images.setCatalogLoaderSigners(Self.microsoft)
        let machine = try await create(debian("source"))
        let clone = try await library.clone(
            machine, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)
        #expect(clone.secureBoot == true)
    }

    @Test func aDesktopFollowsItsImage() async throws {
        await images.setCatalogLoaderSigners(Self.microsoft)
        var request = MachineRequest(template: MachineTemplate.named("debian-13-desktop")!, name: "desk")
        request.display = DisplaySpec(width: 1280, height: 800)
        request.password = "desk-secret"
        // Secure Boot is Apple Virtualization's, the desktop's other engine (ADR-0223).
        request.engine = .virtualization
        let creation = try await library.beginCreation(request, file: nil)
        let (_, machine, install) = try await library.stageLinuxSetUp(creation) { _ in }
        #expect(machine.secureBoot == true)
        guard case .uefi(let boot) = install.boot else {
            Issue.record("a desktop boots UEFI")
            return
        }
        #expect(boot.secureBoot == true)
    }
}
