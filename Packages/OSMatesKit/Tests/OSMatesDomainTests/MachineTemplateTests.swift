import Foundation
import OSMatesDomain
import Testing

struct MachineTemplateTests {
    let catalog = MachineTemplate.catalog()

    // Linux from a disk image follows the catalog's cloud images (ADR-0090).
    @Test func listsTheCloudImagesADiskImageMacOSAndWindows() {
        #expect(catalog.map(\.id) == GuestImage.catalog.map(\.id) + ["linux", "macos", "windows"])
        #expect(catalog.map(\.system) == [.linux, .linux, .linux, .linux, .macOS, .windows])
        #expect(
            catalog.map(\.source)
                == [.cloudImage, .cloudImage, .cloudImage, .diskImage, .restoreImage, .installationMedia])
        #expect(catalog.map(\.takesUserData) == [true, true, true, true, false, false])
        #expect(MachineTemplate.linuxImage.minimums.diskSize == MachineConfiguration.minimumDiskSize)
    }

    // The values `vm create` and `vm_create` had of their own before the catalog.
    @Test func defaultsMatchTheFormerCLIAndMCPValues() {
        for template in catalog {
            let installs = template.system != .linux
            #expect(template.defaults.cpuCount == 4)
            #expect(template.defaults.memorySize == (installs ? 8 << 30 : 4 << 30))
            #expect(template.defaults.diskSize == (installs ? 64 << 30 : 32 << 30))
        }
        #expect(MachineTemplate.windows.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        #expect(MachineTemplate.macOS.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        #expect(MachineTemplate.macOS.display?.macPixelsPerInch == 160)
        #expect(catalog.filter { $0.system == .linux }.allSatisfy { $0.display == nil })
    }

    @Test func windowsMinimumsAreWindows11s() {
        #expect(
            MachineTemplate.windows.minimums
                == MachineResources(cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30))
        #expect(MachineTemplate.windows.needsInstallationFile && MachineTemplate.windows.needsPassword)
        #expect(!MachineTemplate.macOS.needsInstallationFile && !MachineTemplate.macOS.needsPassword)
    }

    @Test func namedFindsEveryTemplate() {
        for template in catalog {
            #expect(MachineTemplate.named(template.id) == template)
        }
        #expect(MachineTemplate.named("plan9") == nil)
    }

    @Test func eachTemplateNamesItsEngine() {
        #expect(MachineTemplate.windows.engine == .hypervisor)
        #expect(catalog.filter { $0.system != .windows }.allSatisfy { $0.engine == .virtualization })
    }

    @Test func aRequestFromATemplateHasItsDefaults() {
        let request = MachineRequest(template: .windows, name: "win")
        #expect(request.image == "windows" && request.cpuCount == 4 && request.memorySize == 8 << 30)
        #expect(request.diskSize == 64 << 30 && request.display == MachineTemplate.windows.display)
    }
}
