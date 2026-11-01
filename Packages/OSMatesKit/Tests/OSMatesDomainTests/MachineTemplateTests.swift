import Foundation
import OSMatesDomain
import Testing

struct MachineTemplateTests {
    let catalog = MachineTemplate.catalog()

    // Linux from a disk image follows the catalog's cloud images (ADR-0090), and Windows from another app comes last
    // (ADR-0117).
    @Test func listsTheCloudImagesADiskImageMacOSAndWindows() {
        #expect(catalog.map(\.id) == GuestImage.catalog.map(\.id) + ["linux", "macos", "windows", "windows-import"])
        #expect(catalog.map(\.system) == [.linux, .linux, .linux, .linux, .macOS, .windows, .windows])
        #expect(
            catalog.map(\.source)
                == [.cloudImage, .cloudImage, .cloudImage, .diskImage, .restoreImage, .installationMedia, .otherApp])
        #expect(catalog.map(\.takesUserData) == [true, true, true, true, false, false, false])
        #expect(MachineTemplate.windowsImport.takesPassword && !MachineTemplate.windowsImport.needsPassword)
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

    // Apple's Content-Length for 27.0.1 (26A434) and 27.2 (26B123) on 2026-10-31.
    static let macOSImages: [UInt64] = [26_637_307_067, 25_595_669_503]
    // A new 27.2 machine's disk after its set-up boot (group run 4); FX-30's 27.0.1 bundles held at most 26.51 GiB.
    static let installedDisk: UInt64 = 28_497_457_152
    // 27.0.1's deflated entries unpacked, the room an install also took until it ended (27.2's: 9,619,890,716 bytes).
    static let unpackedEntries: UInt64 = 10_860_874_764
    // macbase-603f742's disk as it joined the library, after its install's unpacked entries were gone (2026-10-31).
    static let setUpDisk: UInt64 = 31_808_606_208

    // ADR-0047 point 9: macOS's estimates are the largest measured, rounded up to a whole GiB.
    @Test func macOSEstimatesCoverTheMeasuredImagesAndInstalls() {
        let image = Self.macOSImages.reduce(0, max)
        let peak = max(Self.installedDisk + Self.unpackedEntries, Self.setUpDisk)
        for (estimate, measured) in [
            (MachineTemplate.macOS.downloadSize, image), (MachineTemplate.macOS.installedSize, peak),
        ] {
            #expect(estimate >= measured && estimate - measured < 1 << 30, "\(estimate) against \(measured)")
            #expect(estimate % (1 << 30) == 0)
        }
    }

    @Test func aRequestFromATemplateHasItsDefaults() {
        let request = MachineRequest(template: .windows, name: "win")
        #expect(request.image == "windows" && request.cpuCount == 4 && request.memorySize == 8 << 30)
        #expect(request.diskSize == 64 << 30 && request.display == MachineTemplate.windows.display)
    }
}
