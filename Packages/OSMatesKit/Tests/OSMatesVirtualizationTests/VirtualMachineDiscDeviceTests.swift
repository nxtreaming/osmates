import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing
import Virtualization

@testable import OSMatesVirtualization

// A run that takes discs has an xHCI controller of its own, and a disc is a read-only, cached USB disk on it with its
// drive's UUID; a restore's configuration has none of them (ADR-0152).
@Suite struct VirtualMachineDiscDeviceTests {
    let folder: URL
    let clone: URL

    init() throws {
        folder = try VirtualMachineConfigurationBuilderTests.folder()
        clone = folder.appending(path: "disc.iso")
        try Data(repeating: 1, count: 4096).write(to: clone)
    }

    func linux(display: Bool, disc: Bool) -> VirtualMachineSpec {
        var spec = VirtualMachineConfigurationBuilderTests.linuxSpec()
        spec.guestSystem = .linux
        spec.display = display ? DisplaySpec(width: 1280, height: 800) : nil
        spec.discDrives = [DiscDrive(disc: disc ? URL(filePath: "/Users/me/x.iso") : nil)]
        return spec
    }

    func controllers(_ spec: VirtualMachineSpec, discs: [Int: URL] = [:]) throws -> [VZUSBControllerConfiguration] {
        try VirtualMachineConfigurationBuilder().assemble(for: spec, networkAttachment: nil, discs: discs)
            .usbControllers
    }

    @Test func aDisplayMachineGetsAnXHCIController() throws {
        #expect(try controllers(linux(display: true, disc: false)).count == 1)
        #expect(try controllers(linux(display: true, disc: false)).first is VZXHCIControllerConfiguration)
    }

    @Test func aLinuxMachineWithoutADisplayGetsOneOnlyWithADisc() throws {
        #expect(try controllers(linux(display: false, disc: false)).isEmpty)
        #expect(try controllers(linux(display: false, disc: true), discs: [0: clone]).count == 1)
        var ejected = linux(display: false, disc: false)
        ejected.discController = true
        #expect(try controllers(ejected).count == 1, "the run that started with a disc keeps its controller")
        var noDrive = linux(display: true, disc: false)
        noDrive.discDrives = nil
        #expect(try controllers(noDrive).isEmpty, "a spec without drives, as an installer's")
    }

    @Test func discsAreOnTheControllerNotInStorageDevices() throws {
        let configuration = try VirtualMachineConfigurationBuilder().assemble(
            for: linux(display: false, disc: true), networkAttachment: nil, discs: [0: clone])
        #expect(!configuration.storageDevices.contains { $0 is VZUSBMassStorageDeviceConfiguration })
        let devices = try #require(configuration.usbControllers.first).usbDevices
        #expect(devices.count == 1)
        let device = try #require(devices.first as? VZUSBMassStorageDeviceConfiguration)
        #expect((device.attachment as? VZDiskImageStorageDeviceAttachment)?.url == clone, "the clone, never the path")
    }

    @Test func discDevicesTakeTheirDrivesUUID() throws {
        let spec = linux(display: false, disc: true)
        let first = try #require(try controllers(spec, discs: [0: clone]).first?.usbDevices.first)
        let second = try #require(try controllers(spec, discs: [0: clone]).first?.usbDevices.first)
        #expect(first.uuid == second.uuid)
        #expect(first.uuid == MachineIdentity(machine: spec.id).uuid(of: "optical/0"))
        #expect(VirtualMachineConfigurationBuilder.discUUID(of: spec.id, drive: 1) != first.uuid)
    }

    @Test func startAndLiveAttachmentsMatch() throws {
        let attachment = try VirtualMachineConfigurationBuilder.discAttachment(clone)
        #expect(attachment.isReadOnly)
        #expect(attachment.cachingMode == .cached && attachment.synchronizationMode == .full)
        let device = try VirtualMachineConfigurationBuilder.discDevice(clone, uuid: UUID())
        let started = try #require(
            try controllers(linux(display: false, disc: true), discs: [0: clone]).first?.usbDevices.first
                as? VZUSBMassStorageDeviceConfiguration)
        let live = try #require(device.attachment as? VZDiskImageStorageDeviceAttachment)
        let start = try #require(started.attachment as? VZDiskImageStorageDeviceAttachment)
        #expect(live.isReadOnly == start.isReadOnly && live.cachingMode == start.cachingMode)
        #expect(live.synchronizationMode == start.synchronizationMode)
    }

    @Test func aRestoreHasTheControllerWithoutDiscs() throws {
        var spec = linux(display: false, disc: true)
        spec.savedState = .suspension
        spec.suspension = folder
        let restored = try controllers(spec, discs: [0: clone])
        #expect(restored.count == 1 && restored.first?.usbDevices.isEmpty == true)
    }

    @Test func aMacOSInstallHasNoUSBController() throws {
        var mac = VirtualMachineSpec(
            name: "mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(MacOSBoot(hardwareModel: URL(filePath: "/vm/hw"), auxiliaryStorage: URL(filePath: "/vm/aux"))),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2))
        #expect(try VirtualMachineConfigurationBuilder().usbControllers(for: mac, discs: [:]).isEmpty, "no drive")
        mac.discDrives = [DiscDrive()]
        #expect(try VirtualMachineConfigurationBuilder().usbControllers(for: mac, discs: [:]).count == 1)
    }

    @Test func savedMemoryNeedsUSBDriverAsBefore() throws {
        let headless = try VirtualMachineConfigurationBuilder().assemble(
            for: linux(display: false, disc: false), networkAttachment: nil)
        #expect(!VirtualMachineConfigurationBuilder.savedMemoryNeedsUSBDriver(headless))
        let withDisc = try VirtualMachineConfigurationBuilder().assemble(
            for: linux(display: false, disc: true), networkAttachment: nil, discs: [0: clone])
        #expect(VirtualMachineConfigurationBuilder.savedMemoryNeedsUSBDriver(withDisc))
    }
}

// A required drive's disc whose clone cannot be made fails the start and takes the clones made before it; another leaves
// its drive empty. A restore that cannot attach a required disc again fails (ADR-0152).
@MainActor
@Suite struct FrameworkDrivesTests {
    static let personal = URL(filePath: "/Users/me/a.iso")
    static let own = URL(filePath: "/Users/me/b.iso")

    let folder: URL
    let images = FakeDiscImages()

    init() throws {
        folder = try VirtualMachineConfigurationBuilderTests.folder()
        images.writesClones = true
    }

    func drives() async throws -> FrameworkDrives {
        var spec = VirtualMachineConfigurationBuilderTests.linuxSpec()
        spec.discDrives = [DiscDrive(disc: Self.personal), DiscDrive(disc: Self.own, isRequired: true)]
        let opened = MachineDiscs(
            discs: try [Self.personal, Self.own].map { try images.open($0, outside: []) }, clones: folder)
        return try await FrameworkDrives.make(for: spec, discs: opened, images: images)
    }

    func exists(_ file: URL?) -> Bool {
        file.map { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) } ?? false
    }

    @Test func aRequiredDiscWithoutACloneFailsTheStartAndTakesTheOtherClones() async throws {
        images.refuseClone(of: Self.own, .otherVolume)

        await #expect(throws: ServiceError.discUnavailable(disc: "b.iso", reason: .otherVolume)) {
            _ = try await drives()
        }
        #expect(images.clones.count == 1 && !exists(images.clones.first), "the personal disc's clone went")
    }

    // A machine whose disk has no boot loader has only its disc to start from (ADR-0204).
    @Test func aDiscTheStartNeedsWithoutACloneFailsTheStart() async throws {
        images.refuseClone(of: Self.personal, .otherVolume)
        var spec = VirtualMachineConfigurationBuilderTests.linuxSpec()
        spec.discDrives = [DiscDrive(disc: Self.personal)]
        let opened = MachineDiscs(
            discs: [try images.open(Self.personal, outside: [])], clones: folder, startsFromThem: true)

        await #expect(throws: StartFailure.nothingToStartFrom(disc: "a.iso", reason: .otherVolume)) {
            _ = try await FrameworkDrives.make(for: spec, discs: opened, images: images)
        }
    }

    @Test func anotherDiscWithoutACloneLeavesItsDriveEmpty() async throws {
        images.refuseClone(of: Self.personal, .otherVolume)

        let drives = try await drives()

        #expect(drives.unavailable.map(\.drive) == [0] && drives.unavailable.map(\.reason) == [.otherVolume])
        #expect(Array(drives.clones.keys) == [1] && exists(drives.clones[1]))
    }

    // osmatesd names a folder no share reaches; a start's clones and a live insert's go there and nowhere else, and
    // what an earlier run left there goes first.
    @Test func startAndLiveClonesGoOnlyIntoTheNamedFolder() async throws {
        let leftover = folder.appending(path: "left.iso")
        try Data().write(to: leftover)
        let drives = try await drives()
        let inserted = try await drives.prepare(
            try images.open(URL(filePath: "/Users/me/c.iso"), outside: []), for: 0, within: .seconds(10))
        defer { inserted.discard() }

        let inFolder = { (clone: URL) in
            clone.deletingLastPathComponent().path(percentEncoded: false) == folder.path(percentEncoded: false)
        }
        #expect(images.clones.count == 3 && images.clones.allSatisfy(inFolder) && inFolder(inserted.clone))
        #expect(!exists(leftover))
    }

    @Test func withoutAFolderNoDiscIsCloned() async throws {
        var spec = VirtualMachineConfigurationBuilderTests.linuxSpec()
        spec.discDrives = [DiscDrive(disc: Self.personal)]
        let opened = MachineDiscs(discs: [try images.open(Self.personal, outside: [])])
        let drives = try await FrameworkDrives.make(for: spec, discs: opened, images: images)
        let refusal = DiscRefusal.unreadable("OSMates named no folder for its clone")

        #expect(drives.clones.isEmpty && drives.unavailable.map(\.reason) == [refusal])
        await #expect(throws: refusal) {
            _ = try await drives.prepare(try images.open(Self.own, outside: []), for: 0, within: .seconds(10))
        }
        #expect(images.clones.isEmpty)
    }

    @Test func aRestoreFailsOnlyOnARequiredDisc() async throws {
        var drives = try await drives()
        let clones = drives.clones

        #expect(
            try drives.restoreFailed(0, reason: .unreadable("no"))
                == .discUnavailable(drive: 0, name: "a.iso", reason: .unreadable("no")))
        #expect(throws: ServiceError.discUnavailable(disc: "b.iso", reason: .unreadable("no"))) {
            try drives.restoreFailed(1, reason: .unreadable("no"))
        }
        #expect(drives.clones.isEmpty && !exists(clones[0]) && !exists(clones[1]))
    }
}
