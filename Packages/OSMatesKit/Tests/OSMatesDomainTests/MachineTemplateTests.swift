import Foundation
import OSMatesDomain
import Testing

struct MachineTemplateTests {
    let catalog = MachineTemplate.catalog()

    // The desktops, the template for agents and the installers' ISOs follow the catalog's cloud images (ADR-0136,
    // ADR-0156, ADR-0162, ADR-0173), Linux from a disk image follows them (ADR-0090), macOS for Xcode follows macOS
    // (ADR-0179), and the three imports come last, which a request names as `import` (ADR-0117, ADR-0147).
    @Test func listsTheCloudImagesADiskImageMacOSAndWindows() {
        #expect(
            catalog.map(\.id)
                == GuestImage.catalog.filter { !$0.isInstaller }.map(\.id) + [
                    "debian-13-desktop", "agent-linux", "omarchy", "ubuntu-26.04-server-iso", "fedora-44-server-iso",
                    "linux", "macos", "macos-xcode", "windows", "windows-import", "linux-import", "macos-import",
                ])
        #expect(
            catalog.map(\.system)
                == [
                    .linux, .linux, .linux, .linux, .linux, .linux, .linux, .linux, .linux, .macOS, .macOS, .windows,
                    .windows, .linux, .macOS,
                ])
        #expect(
            catalog.map(\.source)
                == [
                    .cloudImage, .cloudImage, .cloudImage, .cloudImage, .cloudImage, .cloudImage, .cloudImage,
                    .cloudImage, .diskImage, .restoreImage, .restoreImage, .installationMedia, .otherApp, .otherApp,
                    .otherApp,
                ])
        #expect(
            catalog.map(\.takesUserData)
                == [true, true, true, true, false, false, false, false, true, false, false, false, false, false, false])
        #expect(MachineTemplate.named(MachineTemplate.importID, in: catalog) == nil)
        #expect(MachineTemplate.isImport("import") && MachineTemplate.isImport("macos-import"))
        #expect(!MachineTemplate.isImport("linux"))
        #expect(GuestOperatingSystem.allCases.allSatisfy { MachineTemplate.imported(for: $0).system == $0 })
        #expect(MachineTemplate.windowsImport.takesPassword && !MachineTemplate.windowsImport.needsPassword)
        #expect(MachineTemplate.linuxImage.minimums.diskSize == MachineConfiguration.minimumDiskSize)
    }

    // The values `vm create` and `vm_create` had of their own before the catalog; the template for agents is smaller
    // (ADR-0162), and a desktop an installer sets up is as large as macOS and Windows (ADR-0156, ADR-0173).
    @Test func defaultsMatchTheFormerCLIAndMCPValues() {
        for template in catalog where !template.becomesTemplate {
            let installs = template.system != .linux || template.installer?.desktop != nil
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

    // Among Linux templates only the desktops whose kernel loads virtio_snd have sound: Debian 13's server, Ubuntu
    // 26.04's and the agents' template have the driver but no use for it, Fedora 44's image leaves kernel-modules out,
    // and a disk image's or an import's kernel is unknown (ADR-0144 point 10).
    @Test func onlyTheLinuxDesktopsHaveSound() {
        let catalog = MachineTemplate.catalog()
        #expect(Set(catalog.filter { $0.system == .linux && $0.sound }.map(\.id)) == ["debian-13-desktop", "omarchy"])
        for template in catalog where template.system != .linux {
            #expect(template.sound, "\(template.id)")
        }
    }

    // Fedora Cloud installs glibc-langpack-en alone; cloud-init generates any of glibc's locales on Debian and Ubuntu,
    // and a disk image's are unknown (ADR-0165).
    @Test func onlyFedoraLimitsItsLocales() {
        let limited = MachineTemplate.catalog().filter { $0.localeLanguages != nil }
        #expect(limited.map(\.id) == ["fedora-44"])
        #expect(limited.first?.localeLanguages == ["en"])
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
        #expect(desktop.acceleratedGraphics, "a desktop has 3D acceleration (ADR-0157)")
        #expect(MachineTemplate.catalog().filter(\.acceleratedGraphics).map(\.id) == ["debian-13-desktop", "omarchy"])
        #expect(!GuestImage.catalog.contains { $0.id == desktop.id })
        #expect(GuestImage.defaultID == "debian-13")
        #expect(MachineTemplate.catalog(images: []).allSatisfy { !$0.isDesktop }, "no desktop without its image")
        #expect(LinuxDesktop.xfce.packages.contains("firefox-esr") && LinuxDesktop.xfce.packagesDownload == 331_225_732)
    }

    // Omarchy's signed ISO, kept in the image cache, installs itself and signs in to Hyprland (ADR-0156).
    @Test func theOmarchyTemplateInstallsFromItsISO() throws {
        let omarchy = try #require(MachineTemplate.named("omarchy"))
        #expect(omarchy.title == "Omarchy" && omarchy.image == "omarchy" && omarchy.installer == .omarchy)
        #expect(omarchy.isDesktop && omarchy.desktop == nil && omarchy.desktopTitle == "Hyprland")
        #expect(omarchy.system == .linux && omarchy.engine == .virtualization && omarchy.source == .cloudImage)
        #expect(!omarchy.takesUserData && !omarchy.takesPassword && !omarchy.needsInstallationFile)
        #expect(omarchy.defaults == MachineResources(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30))
        #expect(omarchy.minimums == MachineResources(cpuCount: 1, memorySize: 4 << 30, diskSize: 32 << 30))
        #expect(omarchy.display == DisplaySpec(width: 2880, height: 1800, scale: 2), "Retina (ADR-0157)")
        #expect(omarchy.downloadSize == 6_071_351_296 && omarchy.unpackedSize == omarchy.downloadSize)
        #expect(omarchy.installedSize == 6 << 30)
        #expect(MachineTemplate.named("debian-13-desktop")?.desktopTitle == "Xfce")
        #expect(MachineTemplate.catalog(images: []).allSatisfy { $0.installer == nil }, "no installer without its ISO")

        let image = try #require(GuestImage.catalog.first { $0.id == "omarchy" })
        #expect(image.isInstaller && image.format == .iso && image.checksums == nil)
        #expect(image.url.absoluteString == "https://iso.omarchy.org/omarchy-4.5.0-aarch64.iso")
        #expect(
            image.digest?.description
                == "sha256:c9a9dd1107c10924eeb1e885226f9884080b1ffbf227d1f7f9ad255e4cebfb17")
        #expect(GuestImage.catalog.filter { !$0.isInstaller }.allSatisfy { $0.checksums != nil && $0.digest == nil })
    }

    // Ubuntu Server's official arm64 ISO, its digest the one Ubuntu's signed SHA256SUMS lists, installed by its own
    // installer without a question (ADR-0173).
    @Test func theUbuntuServerTemplateInstallsFromItsISO() throws {
        let ubuntu = try #require(MachineTemplate.named("ubuntu-26.04-server-iso"))
        #expect(ubuntu.id == MachineTemplate.ubuntuServerISOID && ubuntu.image == ubuntu.id)
        #expect(ubuntu.title == "Ubuntu Server 26.04 LTS (ISO)" && ubuntu.installer == .subiquity)
        #expect(!ubuntu.isDesktop && ubuntu.desktopTitle == nil && ubuntu.display == nil, "headless as its cloud image")
        #expect(ubuntu.system == .linux && ubuntu.engine == .virtualization && ubuntu.source == .cloudImage)
        #expect(ubuntu.takesLocale && !ubuntu.takesUserData && !ubuntu.takesPassword && !ubuntu.takesSecureBoot)
        #expect(!ubuntu.acceleratedGraphics && !ubuntu.sound && ubuntu.localeLanguages == nil)
        #expect(ubuntu.defaults == MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30))
        #expect(ubuntu.minimums == MachineResources(cpuCount: 1, memorySize: 2 << 30, diskSize: 8 << 30))
        #expect(ubuntu.downloadSize == 3_076_861_952 && ubuntu.unpackedSize == ubuntu.downloadSize)
        #expect(ubuntu.installedSize == 6 << 30)
        #expect(MachineTemplate.named("omarchy")?.takesLocale == false, "Omarchy's installer takes none")

        let image = try #require(GuestImage.catalog.first { $0.id == "ubuntu-26.04-server-iso" })
        #expect(image.isInstaller && image.format == .iso && image.checksums == nil && image.signature == nil)
        #expect(
            image.url.absoluteString
                == "https://cdimage.ubuntu.com/ubuntu/releases/26.04/release/ubuntu-26.04.1-live-server-arm64.iso")
        #expect(
            image.digest?.description
                == "sha256:af78753c94b924c85c4964c670692a853f7c80299a4064e317edad95462e3168")
        #expect(MachineTemplate.catalog().filter { $0.image == image.id }.map(\.id) == [image.id], "one template")
    }

    // Fedora's Server DVD for aarch64, its digest the one Fedora's signed CHECKSUM lists, installed by Anaconda from a
    // kickstart without a question (ADR-0173).
    @Test func theFedoraServerTemplateInstallsFromItsISO() throws {
        let fedora = try #require(MachineTemplate.named("fedora-44-server-iso"))
        #expect(fedora.id == MachineTemplate.fedoraServerISOID && fedora.image == fedora.id)
        #expect(fedora.title == "Fedora Server 44 (ISO)" && fedora.installer == .anaconda)
        #expect(!fedora.isDesktop && fedora.desktopTitle == nil && fedora.display == nil, "headless as its cloud image")
        #expect(fedora.system == .linux && fedora.engine == .virtualization && fedora.source == .cloudImage)
        #expect(fedora.takesLocale && !fedora.takesUserData && !fedora.takesPassword && !fedora.takesSecureBoot)
        #expect(!fedora.acceleratedGraphics && !fedora.sound)
        #expect(fedora.localeLanguages == nil, "the DVD holds every language's packs, unlike Fedora Cloud")
        #expect(fedora.defaults == MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30))
        #expect(fedora.minimums == MachineResources(cpuCount: 1, memorySize: 2 << 30, diskSize: 8 << 30))
        #expect(fedora.downloadSize == 3_662_544_896 && fedora.unpackedSize == fedora.downloadSize)
        #expect(fedora.installedSize == 3 << 30)

        let image = try #require(GuestImage.catalog.first { $0.id == "fedora-44-server-iso" })
        #expect(image.title == "Fedora Server 44")
        #expect(image.isInstaller && image.format == .iso && image.checksums == nil && image.signature == nil)
        #expect(
            image.url.absoluteString
                == "https://dl.fedoraproject.org/pub/fedora/linux/releases/44/Server/aarch64/iso/"
                + "Fedora-Server-dvd-aarch64-44-1.7.iso")
        #expect(
            image.digest?.description
                == "sha256:ba8372682294d0d76f79427cae1273d36891b192ac9bf0f0f9de4e97a7cbe218")
        #expect(MachineTemplate.catalog().filter { $0.image == image.id }.map(\.id) == [image.id], "one template")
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
    // A macOS disk after import, with the installation's unpacked entries removed.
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
