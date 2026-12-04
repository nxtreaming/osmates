import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0221: osmatesd creates on a Mac before macOS 27 without what that macOS lacks, and refuses a macOS 27 image below
// macOS 26.6 before its download.
@Suite(.timeLimit(.minutes(1))) struct MachineLibraryPreviousMacOSTests {
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let restoreImages = FakeRestoreImageCatalog()
    let secrets = FakeSecretStore()

    static let macOS265 = HostMacOS(MacOSVersion(26, 5))
    static let macOS266 = HostMacOS(MacOSVersion(26, 6))

    func library(on macOS: HostMacOS) -> MachineLibrary {
        var host = HostCapacity.fake
        host.macOS = macOS
        return .fake(store: store, images: images, restoreImages: restoreImages, secrets: secrets, host: host)
    }

    func macOSRequest() -> MachineRequest {
        MachineRequest(
            name: "mac", image: RestoreImage.catalogID, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)
    }

    // A desktop stages for its set-up boot; a server is made at once.
    func linux(
        _ image: String, in library: MachineLibrary, graphics: Bool? = nil, engine: VirtualMachineEngineKind? = nil,
        name: String? = nil
    ) async throws -> MachineConfiguration {
        let desktop = image == "debian-13-desktop"
        var request = MachineRequest(template: try #require(MachineTemplate.named(image)), name: name ?? image)
        request.password = desktop ? "a password" : nil
        request.display = DisplaySpec(width: 1280, height: 800)
        request.acceleratedGraphics = graphics
        request.engine = engine
        let creation = try await library.beginCreation(request, file: nil)
        if desktop {
            return try await library.stageLinuxSetUp(creation) { _ in }.1
        }
        return try await library.finishLinuxCreation(creation) { _ in }
    }

    @Test func appleNewestMacOS27IsRefusedBeforeItsDownloadBelow26Point6() async throws {
        let library = library(on: Self.macOS265)
        let creation = try await library.beginCreation(macOSRequest(), file: nil)

        await #expect(
            throws: ServiceError.restoreImageRefused(
                creation: "mac", file: "Restore.ipsw", .needsMacOS(MacOSVersion(26, 6)))
        ) {
            _ = try await library.stageMacOS(creation) { _ in }
        }
        #expect(await images.requests.isEmpty, "refused before the download")
    }

    @Test func aHandedMacOS27IPSWIsRefusedBelow26Point6() async throws {
        var image = FakeRestoreImageCatalog.latest
        image.version = "27.1"
        restoreImages.setFile(image)
        let library = library(on: Self.macOS265)
        let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "UniversalMac_27.1_Restore.ipsw")
        var creation = try await library.beginCreation(macOSRequest(), file: file)
        creation = try await library.receiveInstallationFile(file, for: creation) { _ in }

        await #expect(
            throws: ServiceError.restoreImageRefused(
                creation: "mac", file: "UniversalMac_27.1_Restore.ipsw", .needsMacOS(MacOSVersion(26, 6)))
        ) {
            _ = try await library.stageMacOS(creation) { _ in }
        }
    }

    // From 26.6 a macOS 27 machine installs, and Setup Assistant makes its account, as for an IPSW older than 27.
    @Test func macOS26Point6InstallsMacOS27WithoutASetUpBoot() async throws {
        let library = library(on: Self.macOS266)
        let creation = try await library.beginCreation(macOSRequest(), file: nil)

        let (staged, machine, _) = try await library.stageMacOS(creation) { _ in }

        #expect(await images.requests == ["\(RestoreImage.catalogID)-\(FakeRestoreImageCatalog.latest.build)"])
        #expect(machine.source?.version == FakeRestoreImageCatalog.latest.version)
        #expect(staged.macOSLocale == nil && machine.source?.macOSLocale == nil)
        #expect(try await library.setUpSpec(for: staged, machine: machine) == nil)
    }

    @Test func onMacOS27TheSameImageGetsItsSetUpBoot() async throws {
        let library = library(on: HostMacOS(MacOSVersion(27)))
        var request = macOSRequest()
        request.password = "secret"
        let creation = try await library.beginCreation(request, file: nil)
        let (staged, machine, _) = try await library.stageMacOS(creation) { _ in }
        #expect(try await library.setUpSpec(for: staged, machine: machine)?.provisioning != nil)
    }

    // A template's 3D and Debian's Secure Boot, which Apple Virtualization gives from macOS 27 on; a desktop on the
    // OSMates engine keeps its 3D (ADR-0223).
    @Test func aLinuxMachineOnTheFloorGetsNeither3DNorSecureBoot() async throws {
        await images.setCatalogLoaderSigners(["Microsoft Corporation UEFI CA 2011"])
        let older = library(on: .floor)
        let desktop = try await linux("debian-13-desktop", in: older)
        #expect(desktop.engine == .hypervisor && desktop.acceleratedGraphics == true)
        let framework = try await linux("debian-13-desktop", in: older, engine: .virtualization, name: "framework")
        #expect(framework.engine == .virtualization && framework.acceleratedGraphics == nil)
        #expect(framework.sound != nil, "virtio-snd for a desktop on Apple Virtualization")
        #expect(try await linux("debian-13", in: older).secureBoot == nil)

        await #expect {
            _ = try await linux("ubuntu-26.04", in: older, graphics: true)
        } throws: { error in
            String(describing: error).contains(HostMacOS.unavailable(.linuxGraphicsOnVirtualization))
        }
    }

    @Test func aLinuxMachineOnMacOS27GetsBoth() async throws {
        await images.setCatalogLoaderSigners(["Microsoft Corporation UEFI CA 2011"])
        let newer = library(on: HostMacOS(MacOSVersion(27)))
        #expect(try await linux("debian-13-desktop", in: newer).acceleratedGraphics == true)
        let framework = try await linux("debian-13-desktop", in: newer, engine: .virtualization, name: "framework")
        #expect(framework.acceleratedGraphics == true && framework.secureBoot == true)
        #expect(try await linux("debian-13", in: newer).secureBoot == true)
    }
}
