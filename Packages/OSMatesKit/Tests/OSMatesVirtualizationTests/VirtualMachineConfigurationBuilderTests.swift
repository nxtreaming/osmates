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

    // VZMultipleDirectoryShare takes each share's name as its folder's name in the guest.
    @Test func takesShareNamesAsFolderNames() throws {
        for name in ["work", "Tài liệu", "my docs"] {
            try VZMultipleDirectoryShare.validateName(name)
        }
        #expect(throws: (any Error).self) { try VZMultipleDirectoryShare.validateName("a/b") }
    }
}
