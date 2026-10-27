import Foundation
import OSMatesDomain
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

    @Test func aMacOSMachineKeepsItsToolsBesideTheSharesDevice() throws {
        let spec = VirtualMachineSpec(
            name: "mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(
                MacOSBoot(hardwareModel: URL(filePath: "/vm/model"), auxiliaryStorage: URL(filePath: "/vm/aux"))),
            display: DisplaySpec(width: 1920, height: 1200), guestSystem: .macOS)
        let builder = VirtualMachineConfigurationBuilder(macGuestTools: URL(filePath: "/Applications/OSMates.app"))

        let devices = builder.directorySharingDevices(for: spec)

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
        func hasTools() -> Bool {
            builder.directorySharingDevices(for: spec).compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }
                .contains { $0.tag == VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag }
        }

        #expect(hasTools())
        spec.macGuestTools = true
        #expect(hasTools())
        spec.macGuestTools = false
        #expect(!hasTools())
    }

    @Test func theSharesDeviceStaysOnEveryMachine() throws {
        var spec = VirtualMachineSpec(
            name: "mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(
                MacOSBoot(hardwareModel: URL(filePath: "/vm/model"), auxiliaryStorage: URL(filePath: "/vm/aux"))),
            display: DisplaySpec(width: 1920, height: 1200), guestSystem: .macOS, macGuestTools: false)
        let builder = VirtualMachineConfigurationBuilder(macGuestTools: URL(filePath: "/Applications/OSMates.app"))

        try Self.expectEmptySharesDevice(builder.directorySharingDevices(for: spec))
        #expect(builder.directorySharingDevices(for: spec).count == 1)
        spec.macGuestTools = true
        try Self.expectEmptySharesDevice(builder.directorySharingDevices(for: spec))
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

    // VZMultipleDirectoryShare takes each share's name as its folder's name in the guest.
    @Test func takesShareNamesAsFolderNames() throws {
        for name in ["work", "Tài liệu", "my docs"] {
            try VZMultipleDirectoryShare.validateName(name)
        }
        #expect(throws: (any Error).self) { try VZMultipleDirectoryShare.validateName("a/b") }
    }
}
