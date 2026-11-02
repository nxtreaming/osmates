import Foundation
import OSMatesDomain
import Testing

struct MachineTemplateTests {
    let catalog = MachineTemplate.catalog()

    // The desktop follows the catalog's cloud images (ADR-0136), Linux from a disk image follows it (ADR-0090), and
    // the three imports come last, which a request names as `import` (ADR-0117, ADR-0147).
    @Test func listsTheCloudImagesADiskImageMacOSAndWindows() {
        #expect(
            catalog.map(\.id)
                == GuestImage.catalog.map(\.id) + [
                    "debian-13-desktop", "linux", "macos", "windows", "windows-import", "linux-import", "macos-import",
                ])
        #expect(
            catalog.map(\.system)
                == [.linux, .linux, .linux, .linux, .linux, .macOS, .windows, .windows, .linux, .macOS])
        #expect(
            catalog.map(\.source)
                == [
                    .cloudImage, .cloudImage, .cloudImage, .cloudImage, .diskImage, .restoreImage, .installationMedia,
                    .otherApp, .otherApp, .otherApp,
                ])
        #expect(
            catalog.map(\.takesUserData) == [true, true, true, true, true, false, false, false, false, false])
        #expect(MachineTemplate.named(MachineTemplate.importID, in: catalog) == nil)
        #expect(MachineTemplate.isImport("import") && MachineTemplate.isImport("macos-import"))
        #expect(!MachineTemplate.isImport("linux"))
        #expect(GuestOperatingSystem.allCases.allSatisfy { MachineTemplate.imported(for: $0).system == $0 })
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
        #expect(
            catalog.filter { $0.system == .linux && !$0.isDesktop && $0.source != .otherApp }.allSatisfy {
                $0.display == nil
            })
        #expect(MachineTemplate.linuxImport.display == DisplaySpec(width: 1280, height: 800))
    }

    // Debian's cloud image with Xfce; the catalog's images and the welcome's first machine stay (ADR-0136).
    @Test func theDesktopTemplateDownloadsDebiansImage() throws {
        let desktop = try #require(MachineTemplate.named("debian-13-desktop"))
        #expect(desktop.title == "Debian 13 Desktop")
        #expect(desktop.image == "debian-13" && desktop.desktop == .xfce && desktop.isDesktop)
        #expect(desktop.source == .cloudImage && desktop.engine == .virtualization && desktop.takesUserData)
        #expect(desktop.display == DisplaySpec(width: 1280, height: 800, scale: 1))
        #expect(desktop.defaults == MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30))
        #expect(desktop.minimums.memorySize == 2 << 30 && desktop.minimums.diskSize == 16 << 30)
        let debian = try #require(MachineTemplate.named("debian-13"))
        #expect(desktop.downloadSize == debian.downloadSize && desktop.unpackedSize == debian.unpackedSize)
        #expect(desktop.installedSize == 3 << 30)
        #expect(debian.image == "debian-13" && debian.desktop == nil)
        #expect(!GuestImage.catalog.contains { $0.id == desktop.id })
        #expect(GuestImage.defaultID == "debian-13")
        #expect(MachineTemplate.catalog(images: []).allSatisfy { !$0.isDesktop }, "no desktop without its image")
        #expect(LinuxDesktop.xfce.packages.contains("firefox-esr") && LinuxDesktop.xfce.packagesDownload == 331_225_732)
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
    // A 27.2 base's bundle as its install ended and the installer's files still in the temporary folder (2026-11-01).
    static let installPeak: UInt64 = 35_074_187_071
    // macbase-603f742's disk as it joined the library, after its install's unpacked entries were gone (2026-10-31).
    static let setUpDisk: UInt64 = 31_808_606_208

    // ADR-0047 point 9: macOS's estimates are the largest measured, rounded up to a whole GiB.
    @Test func macOSEstimatesCoverTheMeasuredImagesAndInstalls() {
        let image = Self.macOSImages.reduce(0, max)
        let peak = max(Self.installPeak, Self.setUpDisk)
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
