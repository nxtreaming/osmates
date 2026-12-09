import Foundation
import OSMatesDomain
import Testing

struct MachineTemplateTests {
    let catalog = MachineTemplate.catalog()

    // The desktops, the template for agents and the installers' ISOs follow the catalog's Linux cloud images
    // (ADR-0136, ADR-0156, ADR-0162, ADR-0173), FreeBSD follows them (ADR-0207), Linux from a disk image follows it
    // (ADR-0090), macOS for Xcode follows macOS (ADR-0179), and the three imports come last, which a request names as
    // `import` (ADR-0117, ADR-0147).
    @Test func listsTheCloudImagesADiskImageMacOSAndWindows() {
        #expect(
            catalog.map(\.id)
                == GuestImage.catalog.filter { !$0.isInstaller && $0.system == .linux }.map(\.id) + [
                    "ubuntu-26.04-desktop", "debian-13-desktop", "agent-linux", "omarchy", "ubuntu-26.04-server-iso",
                    "fedora-44-server-iso", "fedora-44-workstation-iso", "centos-stream-10-iso",
                    "opensuse-leap-16.0-iso", "freebsd-15.1", "linux", "linux-iso", "macos", "macos-xcode", "windows",
                    "windows-import", "linux-import", "macos-import",
                ])
        #expect(
            catalog.map(\.system)
                == Array(repeating: .linux, count: 12) + [.freeBSD, .linux, .linux]
                + [.macOS, .macOS, .windows, .windows, .linux, .macOS])
        #expect(
            catalog.map(\.source)
                == Array(repeating: .cloudImage, count: 13) + [
                    .diskImage, .installerDisc, .restoreImage, .restoreImage, .installationMedia, .otherApp,
                    .otherApp, .otherApp,
                ])
        #expect(
            catalog.map(\.takesUserData)
                == [true, true, true, true, true, false] + Array(repeating: false, count: 7) + [true]
                + Array(repeating: false, count: 7))
        #expect(MachineTemplate.named(MachineTemplate.importID, in: catalog) == nil)
        #expect(MachineTemplate.isImport("import") && MachineTemplate.isImport("macos-import"))
        #expect(!MachineTemplate.isImport("linux"))
        #expect(
            GuestOperatingSystem.allCases.allSatisfy {
                MachineTemplate.imported(for: $0)?.system == ($0 == .freeBSD ? nil : $0)
            })
        #expect(MachineTemplate.windowsImport.takesPassword && !MachineTemplate.windowsImport.needsPassword)
        #expect(MachineTemplate.linuxImage.minimums.diskSize == MachineConfiguration.minimumDiskSize)
    }

    // The values `vm create` and `vm_create` had of their own before the catalog; the template for agents is smaller
    // (ADR-0162), and a desktop an installer sets up or GNOME's is as large as macOS and Windows (ADR-0156, ADR-0173,
    // ADR-0234). FreeBSD's cloud image takes a Linux cloud image's (ADR-0207).
    @Test func defaultsMatchTheFormerCLIAndMCPValues() {
        for template in catalog where !template.becomesTemplate {
            let cloudImage = template.system == .linux || template.system == .freeBSD
            let large =
                !cloudImage || template.installer?.desktop != nil || template.needsDisc || template.desktop == .gnome
            #expect(template.defaults.cpuCount == 4)
            #expect(template.defaults.memorySize == (large ? 8 << 30 : 4 << 30), "\(template.id)")
            #expect(template.defaults.diskSize == (large ? 64 << 30 : 32 << 30), "\(template.id)")
        }
        #expect(MachineTemplate.windows.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        #expect(MachineTemplate.macOS.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        #expect(MachineTemplate.macOS.display?.macPixelsPerInch == 160)
        #expect(
            catalog.filter { $0.system == .linux && !$0.isDesktop && ![.otherApp, .installerDisc].contains($0.source) }
                .allSatisfy { $0.display == nil })
        #expect(MachineTemplate.linuxImport.display == DisplaySpec(width: 1280, height: 800))
    }

    // Among Linux templates only the desktops whose kernel loads virtio_snd have sound: Debian 13's server, Ubuntu
    // 26.04's and the agents' template have the driver but no use for it, Ubuntu's desktop plays through PipeWire,
    // Fedora 44's image leaves kernel-modules out, Fedora Workstation installs them with PipeWire, and a disk image's
    // or an import's kernel is unknown (ADR-0144 point 10, ADR-0204, ADR-0234). Linux from an ISO has OSMates Audio on
    // the engine, its own (ADR-0223).
    @Test func onlyTheLinuxDesktopsHaveSound() {
        let catalog = MachineTemplate.catalog()
        #expect(
            Set(catalog.filter { $0.system == .linux && $0.sound }.map(\.id))
                == [
                    "ubuntu-26.04-desktop", "debian-13-desktop", "omarchy", "fedora-44-workstation-iso",
                    MachineTemplate.linuxISOID,
                ])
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
        #expect(desktop.source == .cloudImage && desktop.engine == .hypervisor && desktop.takesUserData)
        #expect(desktop.display == DisplaySpec(width: 1280, height: 800, scale: 1))
        #expect(desktop.defaults == MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30))
        #expect(desktop.minimums.memorySize == 2 << 30 && desktop.minimums.diskSize == 16 << 30)
        let debian = try #require(MachineTemplate.named("debian-13"))
        #expect(desktop.downloadSize == debian.downloadSize && desktop.unpackedSize == debian.unpackedSize)
        #expect(desktop.installedSize == 3 << 30)
        #expect(debian.image == "debian-13" && debian.desktop == nil)
        #expect(desktop.acceleratedGraphics, "a desktop has 3D acceleration (ADR-0157)")
        #expect(
            MachineTemplate.catalog().filter(\.acceleratedGraphics).map(\.id) == [
                MachineTemplate.ubuntuDesktopID, "debian-13-desktop", "omarchy", MachineTemplate.fedoraWorkstationISOID,
            ])
        #expect(!GuestImage.catalog.contains { $0.id == desktop.id })
        #expect(GuestImage.defaultID == "debian-13")
        #expect(MachineTemplate.catalog(images: []).allSatisfy { !$0.isDesktop }, "no desktop without its image")
        #expect(LinuxDesktop.xfce.packages.contains("firefox-esr") && LinuxDesktop.xfce.packagesDownload == 331_225_732)
        #expect(LinuxDesktop.xfce.id == .xfce && LinuxDesktop.xfce.setUpTime == .milliseconds(537_000))
    }

    // Ubuntu's cloud image with Ubuntu Desktop's default selection, GNOME on Wayland, the same creation as Debian's
    // (ADR-0234).
    @Test func theUbuntuDesktopTemplateDownloadsUbuntusImage() throws {
        let desktop = try #require(MachineTemplate.named(MachineTemplate.ubuntuDesktopID))
        #expect(desktop.id == "ubuntu-26.04-desktop" && desktop.title == "Ubuntu 26.04 LTS Desktop")
        #expect(desktop.image == "ubuntu-26.04" && desktop.desktop == .gnome && desktop.desktopTitle == "GNOME")
        #expect(desktop.source == .cloudImage && desktop.engine == .hypervisor && desktop.takesUserData)
        #expect(desktop.installer == nil && desktop.takesLocale && desktop.needsPassword && desktop.takesEngineChoice)
        #expect(desktop.engines == [.hypervisor, .virtualization])
        #expect(desktop.display == DisplaySpec(width: 1280, height: 800, scale: 1))
        #expect(desktop.defaults == MachineResources(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30))
        #expect(desktop.minimums == MachineResources(cpuCount: 1, memorySize: 4 << 30, diskSize: 25 << 30))
        let ubuntu = try #require(MachineTemplate.named("ubuntu-26.04"))
        #expect(desktop.downloadSize == ubuntu.downloadSize && desktop.unpackedSize == ubuntu.unpackedSize)
        #expect(ubuntu.desktop == nil && !ubuntu.isDesktop)
        #expect(desktop.installedSize == 6 << 30)
        #expect(desktop.acceleratedGraphics && desktop.sound)
        #expect(desktop.on(.virtualization)?.sound == true, "its kernel loads virtio_snd on Apple Virtualization too")
        #expect(desktop.adminGroup == "sudo" && desktop.localeLanguages == nil)
        #expect(!GuestImage.catalog.contains { $0.id == desktop.id })

        let gnome = LinuxDesktop.gnome
        #expect(gnome.id == .gnome && gnome.title == "GNOME" && gnome.session == "ubuntu")
        #expect(gnome.packages == ["ubuntu-desktop-minimal", "wl-clipboard"])
        #expect(gnome.withoutPackages == ["gnome-initial-setup"])
        #expect(gnome.packagesDownload == 1_735_681_770 && gnome.setUpTime == .milliseconds(1_283_000))
    }

    // Omarchy's signed ISO, kept in the image cache, installs itself and signs in to Hyprland (ADR-0156).
    @Test func theOmarchyTemplateInstallsFromItsISO() throws {
        let omarchy = try #require(MachineTemplate.named("omarchy"))
        #expect(omarchy.title == "Omarchy" && omarchy.image == "omarchy" && omarchy.installer == .omarchy)
        #expect(omarchy.isDesktop && omarchy.desktop == nil && omarchy.desktopTitle == "Hyprland")
        #expect(omarchy.system == .linux && omarchy.engine == .hypervisor && omarchy.source == .cloudImage)
        #expect(!omarchy.takesUserData && omarchy.needsPassword && !omarchy.needsInstallationFile)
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
        #expect(ubuntu.title == "Ubuntu Server 26.04 LTS (ISO)" && ubuntu.installer == .ubuntuServer)
        #expect(!ubuntu.isDesktop && ubuntu.desktopTitle == nil && ubuntu.display == nil, "headless as its cloud image")
        #expect(ubuntu.system == .linux && ubuntu.engine == .virtualization && ubuntu.source == .cloudImage)
        #expect(ubuntu.takesLocale && !ubuntu.takesUserData && ubuntu.takesPassword && !ubuntu.takesSecureBoot)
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
        #expect(fedora.title == "Fedora Server 44 (ISO)" && fedora.installer == .fedoraServer)
        #expect(!fedora.isDesktop && fedora.desktopTitle == nil && fedora.display == nil, "headless as its cloud image")
        #expect(fedora.system == .linux && fedora.engine == .virtualization && fedora.source == .cloudImage)
        #expect(fedora.takesLocale && !fedora.takesUserData && fedora.takesPassword && !fedora.takesSecureBoot)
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

    // Fedora's network install ISO, its digest the one Fedora's signed CHECKSUM lists, installs Workstation's
    // environment from Fedora's mirrors with a kickstart, and signs in to GNOME by itself (ADR-0204).
    @Test func theFedoraWorkstationTemplateInstallsFromTheNetworkISO() throws {
        let workstation = try #require(MachineTemplate.named("fedora-44-workstation-iso"))
        #expect(workstation.id == MachineTemplate.fedoraWorkstationISOID && workstation.image == workstation.id)
        #expect(workstation.title == "Fedora Workstation 44 (ISO)" && workstation.installer == .fedoraWorkstation)
        #expect(workstation.isDesktop && workstation.desktop == nil && workstation.desktopTitle == "GNOME")
        #expect(workstation.display == DisplaySpec(width: 1280, height: 800), "Debian 13 Desktop's")
        #expect(workstation.system == .linux && workstation.engine == .hypervisor)
        #expect(workstation.takesLocale && !workstation.takesUserData && !workstation.takesSecureBoot)
        #expect(workstation.sound && workstation.acceleratedGraphics && workstation.localeLanguages == nil)
        #expect(workstation.defaults == MachineResources(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30))
        #expect(workstation.minimums == MachineResources(cpuCount: 1, memorySize: 4 << 30, diskSize: 20 << 30))
        #expect(workstation.downloadSize == 1_247_682_560 && workstation.unpackedSize == workstation.downloadSize)
        #expect(workstation.installedSize == 8 << 30)
        #expect(LinuxInstaller.fedoraWorkstation.downloadsPackages && !LinuxInstaller.fedoraServer.downloadsPackages)

        let image = try #require(GuestImage.catalog.first { $0.id == "fedora-44-workstation-iso" })
        #expect(image.title == "Fedora Workstation 44" && image.isInstaller && image.checksums == nil)
        #expect(
            image.url.absoluteString
                == "https://dl.fedoraproject.org/pub/fedora/linux/releases/44/Everything/aarch64/iso/"
                + "Fedora-Everything-netinst-aarch64-44-1.7.iso")
        #expect(
            image.digest?.description
                == "sha256:814801fbdda7492d9ee24dab8426c72b29f1635fe98d4ba675ede7e81189d57e")
    }

    // CentOS Stream's newest boot ISO under its fixed name, its digest read from the checksum file beside it at each
    // download, as CentOS signs none; Anaconda installs the Server environment from CentOS's mirrors (ADR-0204).
    @Test func theCentOSStreamTemplateInstallsFromItsNewestISO() throws {
        let centOS = try #require(MachineTemplate.named("centos-stream-10-iso"))
        #expect(centOS.title == "CentOS Stream 10 (ISO)" && centOS.installer == .centOSStream)
        #expect(!centOS.isDesktop && centOS.display == nil && !centOS.sound, "headless as the servers")
        #expect(centOS.takesLocale && !centOS.takesUserData && !centOS.takesSecureBoot)
        #expect(centOS.defaults == MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30))
        #expect(centOS.minimums == MachineResources(cpuCount: 1, memorySize: 2 << 30, diskSize: 10 << 30))
        #expect(centOS.installedSize == 3 << 30 && LinuxInstaller.centOSStream.downloadsPackages)
        #expect(LinuxInstaller.centOSStream.title == "CentOS Stream")

        let image = try #require(GuestImage.catalog.first { $0.id == "centos-stream-10-iso" })
        #expect(image.isInstaller && image.digest == nil && image.signature == nil && image.digestAlgorithm == .sha256)
        #expect(
            image.url.absoluteString
                == "https://mirror.stream.centos.org/10-stream/BaseOS/aarch64/iso/"
                + "CentOS-Stream-10-latest-aarch64-boot.iso")
        #expect(image.checksums?.absoluteString == image.url.absoluteString + ".SHA256SUM", "from the same host")
    }

    // openSUSE Leap 16.0's offline installer, its SHA-512 the one openSUSE's signed file lists, installed by Agama
    // from a profile on an OEMDRV disc with no network (ADR-0204).
    @Test func theOpenSUSELeapTemplateInstallsFromItsOfflineISO() throws {
        let leap = try #require(MachineTemplate.named("opensuse-leap-16.0-iso"))
        #expect(leap.title == "openSUSE Leap 16.0 (ISO)" && leap.installer == .openSUSELeap)
        #expect(!leap.isDesktop && leap.display == nil && !leap.sound)
        #expect(leap.takesLocale && !leap.takesUserData && !leap.takesSecureBoot)
        #expect(leap.defaults == MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30))
        #expect(leap.minimums == MachineResources(cpuCount: 1, memorySize: 2 << 30, diskSize: 16 << 30))
        #expect(leap.downloadSize == 4_642_045_952 && leap.installedSize == 4 << 30)
        #expect(LinuxInstaller.openSUSELeap.title == "openSUSE" && !LinuxInstaller.openSUSELeap.downloadsPackages)

        let image = try #require(GuestImage.catalog.first { $0.id == "opensuse-leap-16.0-iso" })
        #expect(image.isInstaller && image.checksums == nil && image.digestAlgorithm == .sha512)
        #expect(
            image.url.absoluteString
                == "https://download.opensuse.org/distribution/leap/16.0/offline/"
                + "Leap-16.0-offline-installer-aarch64-Build178.27.install.iso")
        #expect(
            image.digest?.description
                == "sha512:a6328f07434875bd62ab57400829429ad0a908a0b2085a2323faf657bd7fecc6"
                + "e1b7852531e562302a57e861c90b92935085d8352ebfa7d33a2cda5b96e577d4")
    }

    // FreeBSD's BASIC-CLOUDINIT image, RAW in xz, from its checksum file that FreeBSD's release engineer signs, on the
    // engine alone, with a display for its console, signed in to with SSH keys and set up by nuageinit (ADR-0207).
    @Test func theFreeBSDTemplateRunsItsCloudImageOnTheEngine() throws {
        let freeBSD = try #require(MachineTemplate.named("freebsd-15.1"))
        #expect(freeBSD.title == "FreeBSD 15.1" && freeBSD.system == .freeBSD && freeBSD.source == .cloudImage)
        #expect(freeBSD.engine == .hypervisor && freeBSD.engines == [.hypervisor] && !freeBSD.takesEngineChoice)
        #expect(freeBSD.on(.virtualization) == nil)
        #expect(freeBSD.display == DisplaySpec(width: 1280, height: 800) && freeBSD.sound)
        #expect(!freeBSD.takesPassword && !freeBSD.needsPassword && !freeBSD.takesLocale)
        #expect(!freeBSD.takesUserData && !freeBSD.takesSecureBoot && freeBSD.installer == nil && !freeBSD.isDesktop)
        #expect(freeBSD.defaults == MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30))
        // Its RAW disk is 6,477,624,832 bytes.
        #expect(freeBSD.minimums == MachineResources(cpuCount: 1, memorySize: 512 << 20, diskSize: 7 << 30))
        #expect(freeBSD.minimums.diskSize >= MachineRequest.diskSize(forImage: 6_477_624_832))
        #expect(freeBSD.downloadSize == 595_324_072 && freeBSD.unpackedSize == 2_296_492_032)

        let image = try #require(GuestImage.catalog.first { $0.id == GuestImage.freeBSDID })
        #expect(image.system == .freeBSD && image.format == .xz && !image.isInstaller && image.digest == nil)
        #expect(
            image.url.absoluteString
                == "https://download.freebsd.org/releases/VM-IMAGES/15.1-RELEASE/aarch64/Latest/"
                + "FreeBSD-15.1-RELEASE-arm64-aarch64-BASIC-CLOUDINIT-ufs.raw.xz")
        #expect(
            image.checksums?.absoluteString
                == "https://www.freebsd.org/releases/15.1R/checksums/"
                + "CHECKSUM.SHA512-FreeBSD-15.1-RELEASE-arm64-aarch64-vm.asc")
        #expect(image.digestAlgorithm == .sha512 && image.signature == .cleartext)
        #expect(image.signingKeys == [.freeBSD15])
        #expect(VirtualMachineEngineKind.standard(for: .freeBSD) == .hypervisor)
        #expect(
            EngineFacts(engine: .hypervisor, system: .freeBSD).has
                == [.battery, .fiveMouseButtons, .sound, .memorySnapshots])
    }

    // Each installer's ISO has one template; no ISO whose installer needs a key at its boot menu or in its dialogs,
    // or that has no arm64 build, is in the catalog (ADR-0204).
    @Test func everyInstallerHasOneTemplateOfItsOwnISO() {
        let installers = catalog.compactMap(\.installer)
        #expect(installers == LinuxInstaller.allCases)
        for template in catalog where template.installer != nil {
            #expect(template.image == template.id && template.id.hasSuffix("-iso") || template.id == "omarchy")
            #expect(catalog.filter { $0.image == template.image }.count == 1, "\(template.id)")
        }
        let isos = GuestImage.catalog.filter(\.isInstaller).map(\.id)
        for absent in ["ubuntu-26.04-desktop-iso", "kali", "pop", "arch", "debian-13-iso"] {
            #expect(!isos.contains { $0.hasPrefix(absent) }, "\(absent)")
        }
    }

    // Any arm64 ISO the person installs in the window: nothing is downloaded or copied, the ISO goes in the DVD drive
    // by its path, and the seed carries the agent for the documented step after (ADR-0204).
    @Test func linuxFromAnISOIsInstalledByHand() throws {
        let linux = try #require(MachineTemplate.named("linux-iso"))
        #expect(linux == MachineTemplate.linuxISO && linux.id == MachineTemplate.linuxISOID)
        #expect(linux.title == "Linux from an ISO" && linux.system == .linux && linux.source == .installerDisc)
        #expect(linux.needsDisc && !linux.needsInstallationFile && linux.installer == nil && !linux.isDesktop)
        #expect(!linux.takesUserData && !linux.takesLocale && !linux.takesSecureBoot && linux.takesEngineChoice)
        #expect(!linux.takesPassword && !linux.acceleratedGraphics && linux.sound && linux.engine == .hypervisor)
        #expect(linux.on(.virtualization)?.sound == false, "an unknown system's kernel on Apple Virtualization")
        #expect(!linux.takesAuthorizedKeys && MachineTemplate.linuxImage.takesAuthorizedKeys, "its installer's account")
        #expect(linux.display == DisplaySpec(width: 1280, height: 800), "a window to install in")
        #expect(linux.defaults == MachineResources(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30))
        #expect(linux.downloadSize == 0 && linux.unpackedSize == 0)
        #expect(catalog.filter(\.needsDisc).map(\.id) == ["linux-iso"])
        #expect(!GuestImage.catalog.contains { $0.id == linux.id })
    }

    // Every Linux account OSMates sets up takes a password, which a desktop needs; a template for agents, an ISO
    // installed by hand, an import and FreeBSD take none. The admin group is polkit's in the image's system
    // (ADR-0215).
    @Test func linuxPasswordsAreForTheAccountsOSMatesSetsUp() throws {
        let taking = catalog.filter(\.takesPassword).map(\.id)
        #expect(
            taking == [
                "debian-13", "ubuntu-26.04", "fedora-44", "ubuntu-26.04-desktop", "debian-13-desktop", "omarchy",
                "ubuntu-26.04-server-iso", "fedora-44-server-iso", "fedora-44-workstation-iso", "centos-stream-10-iso",
                "opensuse-leap-16.0-iso", "linux", "macos", "macos-xcode", "windows", "windows-import", "macos-import",
            ])
        #expect(
            catalog.filter(\.needsPassword).map(\.id) == [
                "ubuntu-26.04-desktop", "debian-13-desktop", "omarchy", "fedora-44-workstation-iso", "windows",
            ])
        #expect(catalog.filter { $0.system == .linux && $0.needsPassword }.allSatisfy { $0.isDesktop })
        #expect(catalog.filter { $0.system == .linux && $0.isDesktop }.allSatisfy { $0.needsPassword })
        let groups = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0.adminGroup) })
        #expect(groups["debian-13"] == "sudo" && groups["debian-13-desktop"] == "sudo")
        #expect(groups["ubuntu-26.04"] == "sudo" && groups["ubuntu-26.04-server-iso"] == "sudo")
        #expect(groups["ubuntu-26.04-desktop"] == "sudo")
        #expect(groups["fedora-44"] == "wheel" && groups["omarchy"] == "wheel")
        #expect(groups["fedora-44-workstation-iso"] == "wheel" && groups["centos-stream-10-iso"] == "wheel")
        #expect(groups["opensuse-leap-16.0-iso"] == .some(nil) && groups["linux"] == .some(nil))
        let agents = try #require(MachineTemplate.named(MachineTemplate.agentLinuxID))
        #expect(!agents.takesPassword && !agents.needsPassword)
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

    // Windows, FreeBSD and the Linux desktops run on the engine (ADR-0223).
    @Test func eachTemplateNamesItsEngine() {
        #expect(MachineTemplate.windows.engine == .hypervisor)
        #expect(MachineTemplate.named(GuestImage.freeBSDID)?.engine == .hypervisor)
        let onTheEngine: Set<GuestOperatingSystem> = [.windows, .freeBSD]
        let desktops: Set<String> = [
            MachineTemplate.ubuntuDesktopID, "debian-13-desktop", "omarchy", MachineTemplate.fedoraWorkstationISOID,
            MachineTemplate.linuxISOID,
        ]
        #expect(Set(catalog.filter { $0.system == .linux && $0.engine == .hypervisor }.map(\.id)) == desktops)
        #expect(
            catalog.filter { !onTheEngine.contains($0.system) && !desktops.contains($0.id) }
                .allSatisfy { $0.engine == .virtualization })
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

    // What `vm create` and vm_create ask for: the template's resources, or the person's, kept as they are.
    @Test func aRequestTakesThePersonsResourcesOverTheTemplates() {
        let given = MachineRequest(template: .macOS, name: "mac", cpuCount: 2, memorySize: 6 << 30, diskSize: 48 << 30)
        #expect(given.cpuCount == 2 && given.memorySize == 6 << 30 && given.diskSize == 48 << 30)
        let defaults = MachineRequest(template: .macOS, name: "mac", cpuCount: nil)
        #expect(defaults.cpuCount == 4 && defaults.memorySize == 8 << 30 && defaults.diskSize == 64 << 30)
    }

    // macOS 27 opens no web page with fewer than 4 CPUs; every macOS template starts at 4, and takes the restore
    // image's 2 from the person.
    @Test func everyMacOSTemplateStartsAtFourCPUs() {
        let macOS = catalog.filter { $0.system == .macOS }
        #expect(macOS.map(\.id) == ["macos", MachineTemplate.macOSXcodeID, "macos-import"])
        for template in macOS {
            #expect(template.defaults.cpuCount == 4, "\(template.id)")
            #expect(template.minimums.cpuCount == 2, "\(template.id)")
            #expect(MachineRequest(template: template, name: "mac").cpuCount == 4, "\(template.id)")
        }
    }
}
