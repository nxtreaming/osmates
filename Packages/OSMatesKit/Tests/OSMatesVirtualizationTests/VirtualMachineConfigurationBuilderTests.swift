import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing
import Virtualization

@testable import OSMatesVirtualization

// Every Linux and macOS machine has the shares' device, whose shares the worker sets on the running machine
// (ADR-0082 point 1). The configuration's own validation needs the virtualization entitlement, which the integration
// tests' machines have.
@Suite struct VirtualMachineConfigurationBuilderTests {
    static func sharesDevices(_ devices: [VZDirectorySharingDeviceConfiguration])
        -> [VZVirtioFileSystemDeviceConfiguration]
    {
        devices.compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }.filter { $0.tag == SharedFolder.tag }
    }

    static func expectEmptySharesDevice(_ devices: [VZDirectorySharingDeviceConfiguration]) throws {
        let shares = sharesDevices(devices)
        #expect(shares.count == 1)
        let device = try #require(shares.first)
        try VZVirtioFileSystemDeviceConfiguration.validateTag(device.tag)
        let share = try #require(device.share as? VZMultipleDirectoryShare)
        #expect(share.directories.isEmpty, "the configuration never depends on the shares")
    }

    @Test func aLinuxMachineGetsTheSharesDevice() throws {
        let spec = VirtualMachineSpec(
            name: "debian", cpuCount: 2, memorySize: 2 << 30,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/vm/vmlinuz"), commandLine: "console=hvc0")),
            display: DisplaySpec(width: 1280, height: 800), guestSystem: .linux)

        let configuration = try VirtualMachineConfigurationBuilder().assemble(for: spec, networkAttachment: nil)

        #expect(configuration.directorySharingDevices.count == 1)
        try Self.expectEmptySharesDevice(configuration.directorySharingDevices)
    }

    // The console reads the guest's input from a pipe only for a sign-in (ADR-0156).
    @Test func theConsoleTakesInputOnlyWhenGiven() throws {
        let spec = VirtualMachineSpec(
            name: "arch", cpuCount: 2, memorySize: 2 << 30,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/vm/vmlinuz"), commandLine: "console=hvc0")),
            guestSystem: .linux)
        let output = Pipe()
        let input = Pipe()
        let builder = VirtualMachineConfigurationBuilder()

        let plain = try builder.assemble(for: spec, networkAttachment: nil, console: output.fileHandleForWriting)
        let typed = try builder.assemble(
            for: spec, networkAttachment: nil, console: output.fileHandleForWriting,
            consoleInput: input.fileHandleForReading)

        let plainPort = try #require(plain.serialPorts.first?.attachment as? VZFileHandleSerialPortAttachment)
        #expect(plainPort.fileHandleForReading == nil && plainPort.fileHandleForWriting === output.fileHandleForWriting)
        let typedPort = try #require(typed.serialPorts.first?.attachment as? VZFileHandleSerialPortAttachment)
        #expect(typedPort.fileHandleForReading === input.fileHandleForReading)
        #expect(typed.serialPorts.first is VZVirtioConsoleDeviceSerialPortConfiguration)
    }

    @Test func aMacOSMachineKeepsItsToolsBesideTheSharesDevice() throws {
        let spec = VirtualMachineSpec(
            name: "mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(
                MacOSBoot(hardwareModel: URL(filePath: "/vm/model"), auxiliaryStorage: URL(filePath: "/vm/aux"))),
            display: DisplaySpec(width: 1920, height: 1200), guestSystem: .macOS)
        let builder = VirtualMachineConfigurationBuilder(macGuestTools: URL(filePath: "/Applications/OSMates.app"))

        let devices = try builder.directorySharingDevices(for: spec)

        try Self.expectEmptySharesDevice(devices)
        let tools = devices.compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }
            .filter { $0.tag == VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag }
        #expect(tools.count == 1 && devices.count == 2)
        #expect((tools.first?.share as? VZSingleDirectoryShare)?.directory.isReadOnly == true)
    }

    // ADR-0093 point 13: the tools share only at a cold boot whose last run saw no agent, which the spec carries; a spec
    // file that says nothing keeps it.
    @Test func attachesTheToolsShareOnlyWhenTheSpecAsks() throws {
        var spec = VirtualMachineSpec(
            name: "mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(
                MacOSBoot(hardwareModel: URL(filePath: "/vm/model"), auxiliaryStorage: URL(filePath: "/vm/aux"))),
            display: DisplaySpec(width: 1920, height: 1200), guestSystem: .macOS)
        let builder = VirtualMachineConfigurationBuilder(macGuestTools: URL(filePath: "/Applications/OSMates.app"))
        func hasTools() throws -> Bool {
            try builder.directorySharingDevices(for: spec).compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }
                .contains { $0.tag == VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag }
        }

        #expect(try hasTools())
        spec.guestTools = true
        #expect(try hasTools())
        spec.guestTools = false
        #expect(try !hasTools())
    }

    @Test func theSharesDeviceStaysOnEveryMachine() throws {
        var spec = VirtualMachineSpec(
            name: "mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(
                MacOSBoot(hardwareModel: URL(filePath: "/vm/model"), auxiliaryStorage: URL(filePath: "/vm/aux"))),
            display: DisplaySpec(width: 1920, height: 1200), guestSystem: .macOS, guestTools: false)
        let builder = VirtualMachineConfigurationBuilder(macGuestTools: URL(filePath: "/Applications/OSMates.app"))

        try Self.expectEmptySharesDevice(builder.directorySharingDevices(for: spec))
        #expect(try builder.directorySharingDevices(for: spec).count == 1)
        spec.guestTools = true
        try Self.expectEmptySharesDevice(builder.directorySharingDevices(for: spec))
    }

    static let debian = VirtualMachineSpec(
        name: "debian", cpuCount: 2, memorySize: 2 << 30,
        boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/vm/vmlinuz"), commandLine: "console=hvc0")),
        guestSystem: .linux)

    // ADR-0134 decision 2: one more virtio-fs device, tagged rosetta, after the shares device so that the others keep
    // their places, with no caching options. A stand-in share keeps the result from the Mac's Rosetta.
    @Test func addsTheRosettaShareLast() throws {
        var spec = Self.debian
        spec.rosetta = true
        let standIn = VZMultipleDirectoryShare()
        let builder = VirtualMachineConfigurationBuilder(rosettaShare: { standIn })

        let devices = try builder.assemble(for: spec, networkAttachment: nil).directorySharingDevices
            .compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }

        #expect(devices.map(\.tag) == [SharedFolder.tag, RosettaShare.tag])
        #expect(devices.last?.share === standIn)
        try VZVirtioFileSystemDeviceConfiguration.validateTag(RosettaShare.tag)
    }

    @Test func addsNoRosettaShareWithoutTheSetting() throws {
        var spec = Self.debian
        let builder = VirtualMachineConfigurationBuilder(rosettaShare: {
            Issue.record("asked for Rosetta's share")
            return VZMultipleDirectoryShare()
        })
        #expect(try builder.directorySharingDevices(for: spec).count == 1)
        spec.rosetta = false
        #expect(try builder.directorySharingDevices(for: spec).count == 1)
    }

    // Only a race with osmatesd's check gets here: the start fails with the framework's reason.
    @Test func aRosettaShareThatCannotBeMadeFailsTheStart() throws {
        var spec = Self.debian
        spec.rosetta = true
        let builder = VirtualMachineConfigurationBuilder(rosettaShare: {
            throw NSError(domain: VZErrorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: "not installed"])
        })
        #expect(throws: VirtualizationError.rosettaUnavailable("not installed")) {
            try builder.directorySharingDevices(for: spec)
        }
    }

    // CI's Mac is a virtual machine of GitHub's image, so only a Mac that answers installed makes the real share.
    @Test(.enabled(if: VZLinuxRosettaDirectoryShare.availability == .installed))
    func makesTheRealRosettaShare() throws {
        var spec = Self.debian
        spec.rosetta = true
        let devices = try VirtualMachineConfigurationBuilder().directorySharingDevices(for: spec)
            .compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }
        #expect(devices.last?.tag == RosettaShare.tag)
        let share = try #require(devices.last?.share as? VZLinuxRosettaDirectoryShare)
        #expect(share.cachingOptions == nil, "no caching options")
    }

    static func nestedBuilder(supported: Bool) -> VirtualMachineConfigurationBuilder {
        VirtualMachineConfigurationBuilder(
            nestedVirtualization: FakeNestedVirtualizationSupport(isSupported: supported))
    }

    static func platform(of configuration: VZVirtualMachineConfiguration) throws -> VZGenericPlatformConfiguration {
        try #require(configuration.platform as? VZGenericPlatformConfiguration)
    }

    @Test(arguments: [nil, false, true] as [Bool?])
    func nestedVirtualizationFollowsTheSetting(_ setting: Bool?) throws {
        var spec = Self.debian
        spec.nestedVirtualization = setting

        let configuration = try Self.nestedBuilder(supported: true).assemble(for: spec, networkAttachment: nil)

        #expect(try Self.platform(of: configuration).isNestedVirtualizationEnabled == (setting == true))
    }

    // A resume's platform takes its saved identifier, and the setting it was saved with, which osmatesd keeps.
    @Test func aResumeKeepsNestedVirtualization() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try VZGenericMachineIdentifier().dataRepresentation.write(to: SavedStateFiles(url: folder).machineIdentifier)
        var spec = Self.linuxSpec(savedState: .snapshot(folder))
        spec.nestedVirtualization = true

        let configuration = try Self.nestedBuilder(supported: true).assemble(for: spec, networkAttachment: nil)

        #expect(try Self.platform(of: configuration).isNestedVirtualizationEnabled)
    }

    // Only a Mac that lost it since osmatesd's check gets here, as a policy can turn it off.
    @Test func aMacWithoutNestedVirtualizationRefusesTheSetting() throws {
        var spec = Self.debian
        spec.nestedVirtualization = true
        let builder = Self.nestedBuilder(supported: false)

        #expect(throws: VirtualizationError.nestedVirtualizationUnsupported) {
            try builder.assemble(for: spec, networkAttachment: nil)
        }
        spec.nestedVirtualization = nil
        let configuration = try builder.assemble(for: spec, networkAttachment: nil)
        #expect(try !Self.platform(of: configuration).isNestedVirtualizationEnabled)
    }

    @Test func aMacOSMachineHasNoNestedVirtualization() throws {
        var spec = VirtualMachineSpec(
            name: "mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(
                MacOSBoot(hardwareModel: URL(filePath: "/vm/model"), auxiliaryStorage: URL(filePath: "/vm/aux"))),
            display: DisplaySpec(width: 1920, height: 1200), guestSystem: .macOS)
        spec.nestedVirtualization = true

        #expect(throws: NestedVirtualizationError.notOnMacOS) {
            try Self.nestedBuilder(supported: true).assemble(for: spec, networkAttachment: nil)
        }
    }

    // ADR-0079: a Linux display's keyboard and pointer are USB devices, whose controller the guest must drive for its
    // saved memory to load; a headless machine has none, and a macOS guest's keyboard and trackpad are not USB.
    @Test func aLinuxDisplaysUSBDevicesNeedTheGuestsDriverForSavedMemory() throws {
        func linux(display: DisplaySpec?) throws -> VZVirtualMachineConfiguration {
            try VirtualMachineConfigurationBuilder().assemble(
                for: VirtualMachineSpec(
                    name: "debian", cpuCount: 2, memorySize: 2 << 30,
                    boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/vm/vmlinuz"), commandLine: "")),
                    display: display, guestSystem: .linux),
                networkAttachment: nil)
        }
        #expect(
            VirtualMachineConfigurationBuilder.savedMemoryNeedsUSBDriver(
                try linux(display: .init(width: 1280, height: 800))))
        #expect(!VirtualMachineConfigurationBuilder.savedMemoryNeedsUSBDriver(try linux(display: nil)))

        let mac = VZVirtualMachineConfiguration()
        mac.platform = VZMacPlatformConfiguration()
        mac.keyboards = [VZMacKeyboardConfiguration()]
        mac.pointingDevices = [VZMacTrackpadConfiguration()]
        #expect(!VirtualMachineConfigurationBuilder.savedMemoryNeedsUSBDriver(mac))
        mac.keyboards = [VZUSBKeyboardConfiguration()]
        #expect(!VirtualMachineConfigurationBuilder.savedMemoryNeedsUSBDriver(mac), "macOS drives its USB controller")
    }

    static let accelerationSpec = VirtualMachineSpec(
        name: "omarchy", cpuCount: 2, memorySize: 2 << 30,
        boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/vm/vmlinuz"), commandLine: "")),
        display: DisplaySpec(width: 1280, height: 800), guestSystem: .linux, acceleratedGraphics: true)

    // The accelerated GPU replaces the framework's, and the guest agent's keyboard and tablet the framework's USB
    // devices, which get nothing from the view without its display (ADR-0175). Custom virtio devices are macOS 27's.
    @available(macOS 27.0, *)
    @Test func theAcceleratedGPUIsALinuxDisplaysOnlyGPU() throws {
        let gpu = VZCustomVirtioDeviceConfiguration()
        let accelerated = try VirtualMachineConfigurationBuilder().assemble(
            for: Self.accelerationSpec, networkAttachment: nil)
        VirtualMachineConfigurationBuilder.accelerate(accelerated, with: gpu)
        #expect(accelerated.graphicsDevices.isEmpty)
        #expect(accelerated.customVirtioDevices.count == 1 && accelerated.customVirtioDevices.first === gpu)
        #expect(accelerated.keyboards.isEmpty && accelerated.pointingDevices.isEmpty)
        let framework = try VirtualMachineConfigurationBuilder().assemble(
            for: Self.accelerationSpec, networkAttachment: nil)
        #expect(framework.customVirtioDevices.isEmpty)
    }

    // Without the accelerated GPU, as on a Mac before macOS 27, a spec with 3D on gets the framework's 2D GPU
    // (ADR-0221).
    @Test func aSpecWith3DGetsTheFrameworksDisplayWithoutTheAcceleratedGPU() throws {
        let spec = Self.accelerationSpec
        let framework = try VirtualMachineConfigurationBuilder().assemble(for: spec, networkAttachment: nil)
        #expect(framework.graphicsDevices.count == 1)
        #expect(framework.keyboards.first is VZUSBKeyboardConfiguration)
        #expect(framework.pointingDevices.first is VZUSBScreenCoordinatePointingDeviceConfiguration)
        let graphics = try #require(framework.graphicsDevices.first as? VZVirtioGraphicsDeviceConfiguration)
        #expect(graphics.scanouts.map(\.widthInPixels) == [1280] && graphics.scanouts.map(\.heightInPixels) == [800])
    }

    // A run with it saves no memory, so it neither suspends nor keeps its memory in a snapshot (ADR-0157).
    @Test func aRunWithTheAcceleratedGPUSavesNoMemory() throws {
        let spec = VirtualMachineSpec(
            name: "desk", cpuCount: 2, memorySize: 2 << 30,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/vm/vmlinuz"), commandLine: "")),
            display: DisplaySpec(width: 1280, height: 800), guestSystem: .linux)
        let configuration = try VirtualMachineConfigurationBuilder().assemble(for: spec, networkAttachment: nil)
        #expect(
            VirtualizationMachine.memorySaving(of: configuration, accelerated: true)
                == .unsupported(AcceleratedGraphics.memoryNotSaved))
    }

    static func linuxSpec(savedState: SavedStateSource? = nil, suspension: URL? = nil) -> VirtualMachineSpec {
        VirtualMachineSpec(
            name: "spec", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/vm/Image"), commandLine: "console=hvc0")),
            savedState: savedState, suspension: suspension)
    }

    static func identifier(of configuration: VZVirtualMachineConfiguration) -> Data? {
        (configuration.platform as? VZGenericPlatformConfiguration)?.machineIdentifier.dataRepresentation
    }

    static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "builder-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // ADR-0064 point 16: Virtualization.framework restores memory only into the identifier it was saved with, which a
    // spec without an identifier file finds beside its saved memory, whichever saved state it starts from.
    @Test(arguments: [true, false])
    func aResumeWithoutAnIdentifierFileTakesTheSavedOne(fromSuspension: Bool) throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = VZGenericMachineIdentifier().dataRepresentation
        try saved.write(to: SavedStateFiles(url: folder).machineIdentifier)
        let spec =
            fromSuspension
            ? Self.linuxSpec(savedState: .suspension, suspension: folder)
            : Self.linuxSpec(savedState: .snapshot(folder))

        let configuration = try VirtualMachineConfigurationBuilder().assemble(for: spec, networkAttachment: nil)

        #expect(Self.identifier(of: configuration) == saved)
        #expect(VirtualMachineConfigurationBuilder.identifierToKeep(for: spec, in: configuration) == saved)
    }

    // A cold start of such a spec gets a new identifier, which its save keeps; a spec with an identifier file keeps it
    // there, and its saved state holds none.
    @Test func aSaveKeepsTheIdentifierOnlyWithoutAnIdentifierFile() throws {
        let builder = VirtualMachineConfigurationBuilder()
        let spec = Self.linuxSpec()
        let first = try builder.assemble(for: spec, networkAttachment: nil)
        let second = try builder.assemble(for: spec, networkAttachment: nil)
        #expect(Self.identifier(of: first) != Self.identifier(of: second))
        #expect(VirtualMachineConfigurationBuilder.identifierToKeep(for: spec, in: first) == Self.identifier(of: first))

        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try VZGenericMachineIdentifier().dataRepresentation.write(to: SavedStateFiles(url: folder).machineIdentifier)
        var library = Self.linuxSpec(savedState: .snapshot(folder))
        let ownFile = folder.appending(path: "own-identifier.bin")
        library.machineIdentifierFile = ownFile
        let own = try builder.assemble(for: library, networkAttachment: nil)
        #expect(Self.identifier(of: own) == (try Data(contentsOf: ownFile)))
        #expect(VirtualMachineConfigurationBuilder.identifierToKeep(for: library, in: own) == nil)
    }

    @Test func refusesASavedIdentifierItCannotRead() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("not an identifier".utf8).write(to: SavedStateFiles(url: folder).machineIdentifier)

        #expect(throws: VirtualizationError.self) {
            try VirtualMachineConfigurationBuilder().assemble(
                for: Self.linuxSpec(savedState: .snapshot(folder)), networkAttachment: nil)
        }
    }

    // ADR-0132: only a model this Mac does not run is StartFailure.hardwareModelUnsupported, which no test can make; a
    // file that is not a model keeps its own failure.
    @Test func aMacOSMachineWithoutAModelCannotHaveItsPlatform() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let notAModel = folder.appending(path: "hardware-model.bin")
        try Data("not a hardware model".utf8).write(to: notAModel)
        func spec(_ model: URL) -> VirtualMachineSpec {
            VirtualMachineSpec(
                name: "mac", cpuCount: 4, memorySize: 8 << 30,
                boot: .macOS(
                    MacOSBoot(hardwareModel: model, auxiliaryStorage: folder.appending(path: "auxiliary-storage.bin"))),
                display: DisplaySpec(width: 1920, height: 1200), guestSystem: .macOS)
        }

        #expect(throws: VirtualizationError.macPlatformUnavailable("\(notAModel.path) is not a hardware model")) {
            try VirtualMachineConfigurationBuilder().assemble(for: spec(notAModel), networkAttachment: nil)
        }
        let missing = #expect(throws: VirtualizationError.self) {
            try VirtualMachineConfigurationBuilder().assemble(
                for: spec(folder.appending(path: "missing.bin")), networkAttachment: nil)
        }
        guard case .macPlatformUnavailable = missing else {
            Issue.record("a missing model gave \(String(describing: missing))")
            return
        }
    }

    // VZMultipleDirectoryShare takes each share's name as its folder's name in the guest.
    @Test func takesShareNamesAsFolderNames() throws {
        for name in ["work", "Tài liệu", "my docs"] {
            try VZMultipleDirectoryShare.validateName(name)
        }
        #expect(throws: (any Error).self) { try VZMultipleDirectoryShare.validateName("a/b") }
    }
}
