import Foundation

public struct MachineResources: Codable, Hashable, Sendable {
    public var cpuCount: Int
    public var memorySize: UInt64
    public var diskSize: UInt64

    public init(cpuCount: Int, memorySize: UInt64, diskSize: UInt64) {
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskSize = diskSize
    }
}

// Where a template's system comes from.
public enum MachineSource: String, Codable, Hashable, Sendable, CaseIterable {
    // A catalog image in the image cache: a vendor's cloud image (ADR-0015) or an installer's ISO (ADR-0156).
    case cloudImage
    // Apple's newest restore image for this Mac, or an IPSW file the person hands over (ADR-0017).
    case restoreImage
    // An ISO image of installation media the person hands over (ADR-0024).
    case installationMedia
    // An arm64 disk image the person hands over or names by an https URL (ADR-0090).
    case diskImage
    // A machine another Mac app made, whose folder or disk the person hands over (ADR-0117, ADR-0147).
    case otherApp
    // An arm64 ISO the person installs from by hand in the machine's window, in its DVD drive by its path (ADR-0204).
    case installerDisc
}

// What a machine can be made from, with what a new one gets and what it needs at least (ADR-0047).
public struct MachineTemplate: Codable, Hashable, Sendable, Identifiable {
    // The image a request names, such as `debian-13`, `macos` or `windows`.
    public var id: String
    public var title: String
    public var system: GuestOperatingSystem
    public var engine: VirtualMachineEngineKind
    public var source: MachineSource
    public var defaults: MachineResources
    public var minimums: MachineResources
    public var display: DisplaySpec?
    // downloadSize stands in when a server gives no size; installedSize is the most an install holds at once.
    public var downloadSize: UInt64
    public var unpackedSize: UInt64
    public var installedSize: UInt64
    // The catalog image a cloud image template downloads: its own id, or the image a desktop goes on (ADR-0136).
    public var image: String
    public var desktop: LinuxDesktop?
    // The installer the template's ISO runs, which sets the system up itself (ADR-0156, ADR-0173).
    public var installer: LinuxInstaller?
    // A new machine's 3D acceleration, which a request may turn on or off (ADR-0157).
    public var acceleratedGraphics: Bool
    // The creation boots it once, empties what each machine made from it must have of its own, and makes it a
    // template (ADR-0162).
    public var becomesTemplate: Bool
    // A macOS creation that copies the Mac's Xcode in and sets it up for tests before it becomes a template
    // (ADR-0179).
    public var setsUpXcode: Bool
    // Its machines have a sound device: every one on the engine or of macOS, and a Linux desktop's whose kernel loads
    // virtio_snd at boot and whose sound server takes the card (ADR-0144 point 10).
    public var sound: Bool
    // The languages whose locales the image holds when cloud-init cannot generate others, such as Fedora Cloud's
    // English; nil where it generates any of glibc's (ADR-0165).
    public var localeLanguages: [String]?

    public init(
        id: String, title: String, system: GuestOperatingSystem, engine: VirtualMachineEngineKind,
        source: MachineSource, defaults: MachineResources, minimums: MachineResources, display: DisplaySpec?,
        downloadSize: UInt64, unpackedSize: UInt64, installedSize: UInt64, image: String? = nil,
        desktop: LinuxDesktop? = nil, installer: LinuxInstaller? = nil, acceleratedGraphics: Bool = false,
        becomesTemplate: Bool = false, setsUpXcode: Bool = false, sound: Bool? = nil,
        localeLanguages: [String]? = nil
    ) {
        self.id = id
        self.image = image ?? id
        self.desktop = desktop
        self.installer = installer
        self.acceleratedGraphics = acceleratedGraphics
        self.becomesTemplate = becomesTemplate
        self.setsUpXcode = setsUpXcode
        self.sound = sound ?? engine.takesSound(system)
        self.localeLanguages = localeLanguages
        self.title = title
        self.system = system
        self.engine = engine
        self.source = source
        self.defaults = defaults
        self.minimums = minimums
        self.display = display
        self.downloadSize = downloadSize
        self.unpackedSize = unpackedSize
        self.installedSize = installedSize
    }

    public var needsInstallationFile: Bool {
        source == .installationMedia
    }

    // The machine starts with the person's ISO in its DVD drive, opened by its path (ADR-0204).
    public var needsDisc: Bool {
        source == .installerDisc
    }

    // Windows' and macOS's accounts, and a Linux account OSMates sets up from a catalog image, a disk image or an
    // installer's answers. A template for agents, Linux installed by hand or imported, and FreeBSD take none: they sign
    // in with SSH keys or keep their own (ADR-0215).
    public var takesPassword: Bool {
        switch system {
        case .windows, .macOS: true
        case .linux: [.cloudImage, .diskImage].contains(source) && !becomesTemplate
        case .freeBSD: false
        }
    }

    // The person's SSH keys go to the account its seed makes (ADR-0090, ADR-0207); a system installed by hand has no
    // seed, and its installer makes the account (ADR-0204).
    public var takesAuthorizedKeys: Bool {
        (system == .linux || system == .freeBSD) && source != .installerDisc
    }

    // An imported machine keeps its account, whose password OSMates may know for signing in. A Linux desktop's screen
    // locks and asks for it, as its login screen and admin prompts do (ADR-0215).
    public var needsPassword: Bool {
        switch system {
        case .windows: source != .otherApp
        case .linux: takesPassword && isDesktop
        case .macOS, .freeBSD: false
        }
    }

    // The group that makes the account an administrator to polkit, which it joins with a password; nil where the
    // image's system is not known, or does not have one, as openSUSE's polkit asks for root (ADR-0215).
    public var adminGroup: String? {
        switch image {
        case GuestImage.defaultID, Self.ubuntuImageID, Self.ubuntuServerISOID: "sudo"
        case "fedora-44", "omarchy", Self.fedoraServerISOID, Self.fedoraWorkstationISOID, Self.centOSStreamISOID:
            "wheel"
        default: nil
        }
    }

    // cloud-init's user-data, which every Linux machine's seed can carry (ADR-0090); an imported one has no seed
    // (ADR-0147 point 3), an installed system has no cloud-init (ADR-0156, ADR-0204), and a template's set-up boot ends
    // its seed's work by turning it off (ADR-0162).
    public var takesUserData: Bool {
        system == .linux && ![.otherApp, .installerDisc].contains(source) && installer == nil && !becomesTemplate
    }

    // Where OSMates sets the language, region, time zone and keyboard up: Windows' answer file, macOS's set-up, the
    // cloud-init of a Linux machine that takes user-data, and an installer that takes them (ADR-0115, ADR-0125,
    // ADR-0165, ADR-0173). FreeBSD keeps its image's (ADR-0207).
    public var takesLocale: Bool {
        guard source != .otherApp else { return false }
        return switch system {
        case .windows, .macOS: true
        case .linux: takesUserData || installer?.takesLocale == true
        case .freeBSD: false
        }
    }

    // Secure Boot, set from the loader of the disk a Linux machine is made from; an installer's system, one installed by
    // hand and another app's machine start with the firmware's own store (ADR-0167, ADR-0204).
    public var takesSecureBoot: Bool {
        system == .linux && engine.has(.secureBoot, for: system) && ![.otherApp, .installerDisc].contains(source)
            && installer == nil
    }

    // A Linux machine OSMates sets up from a cloud image, a desktop and Linux from an ISO run on either engine; server
    // ISOs, templates for agents, disk images and imports keep their own (ADR-0187, ADR-0223).
    public var takesEngineChoice: Bool {
        system == .linux && !becomesTemplate
            && ((source == .cloudImage && installer == nil) || isDesktop || source == .installerDisc)
    }

    // The engines a request may name, the template's own first.
    public var engines: [VirtualMachineEngineKind] {
        guard takesEngineChoice else { return [engine] }
        return [engine] + VirtualMachineEngineKind.choices(for: system).filter { $0 != engine }
    }

    // A desktop keeps its sound on Apple Virtualization, where its kernel loads virtio_snd (ADR-0144 point 10).
    public func on(_ engine: VirtualMachineEngineKind) -> MachineTemplate? {
        guard engine != self.engine else { return self }
        guard engines.contains(engine) else { return nil }
        var template = self
        template.engine = engine
        template.sound = engine.takesSound(system) || (sound && isDesktop)
        template.acceleratedGraphics = acceleratedGraphics && engine.has(.acceleratedGraphics, for: system)
        if let display, (try? display.validate(engine: engine, system: system)) == nil {
            template.display = DisplaySpec(width: display.width, height: display.height)
        }
        return template
    }

    public var isDesktop: Bool {
        desktopTitle != nil
    }

    // Windows installed from an ISO takes the host name as its computer name (ADR-0024, ADR-0235).
    public var namesWindowsPC: Bool {
        system == .windows && source != .otherApp
    }

    // The name New Machine starts with, its system's family name: an agent's template keeps its own (ADR-0162,
    // ADR-0235).
    public var machineName: String {
        if id == Self.agentLinuxID { return Self.agentLinuxID }
        if id == Self.macOSXcodeID { return "macOS for Xcode" }
        switch system {
        case .windows: return id == WindowsInstallation.catalogID ? "Windows 11" : "Windows"
        case .macOS: return "macOS"
        case .freeBSD: return "FreeBSD"
        case .linux: break
        }
        let families: [(prefix: String, name: String)] = [
            ("debian", "Debian"), ("ubuntu", "Ubuntu"), ("fedora", "Fedora"), ("centos-stream", "CentOS Stream"),
            ("opensuse-leap", "openSUSE Leap"), ("omarchy", "Omarchy"),
        ]
        return families.first { id.hasPrefix($0.prefix) }?.name ?? "Linux"
    }

    public var desktopTitle: String? {
        desktop?.title ?? installer?.desktop
    }

    public static func catalog(images: [GuestImage] = GuestImage.catalog) -> [MachineTemplate] {
        let cloudImages = images.filter { !$0.isInstaller && $0.system == .linux }.map(cloudImage)
        return cloudImages + desktopTemplates(images: images) + agentTemplates(images: images)
            + installerTemplates(images: images) + freeBSDTemplates(images: images) + [
                linuxImage, linuxISO, macOS, macOSXcode, windows, windowsImport, linuxImport, macOSImport,
            ]
    }

    public static func named(_ id: String, in catalog: [MachineTemplate] = catalog()) -> MachineTemplate? {
        catalog.first { $0.id == id }
    }

    private static func cloudImage(_ image: GuestImage) -> MachineTemplate {
        let figures = cloudImageFigures[image.id] ?? (download: 1 << 30, unpacked: 3 << 30, minimumDisk: 4 << 30)
        return MachineTemplate(
            id: image.id, title: image.title, system: .linux, engine: .virtualization, source: .cloudImage,
            defaults: MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30),
            minimums: MachineResources(
                cpuCount: MachineRequirements.linux.cpuCount, memorySize: MachineRequirements.linux.memorySize,
                diskSize: max(figures.minimumDisk, MachineConfiguration.minimumDiskSize)),
            display: nil, downloadSize: figures.download, unpackedSize: figures.unpacked, installedSize: 1 << 30,
            localeLanguages: cloudImageLocales[image.id])
    }

    // Fedora Cloud Base installs glibc-langpack-en alone, and cloud-init installs no other; Debian and Ubuntu generate
    // any locale of glibc's.
    private static let cloudImageLocales: [String: [String]] = ["fedora-44": ["en"]]

    // The download is the server's Content-Length (Debian) or this project's cache; then the unpacked image's allocated
    // size, and the image's own size, which a root disk cannot be smaller than.
    private static let cloudImageFigures: [String: (download: UInt64, unpacked: UInt64, minimumDisk: UInt64)] = [
        "debian-13": (289 << 20, 1120 << 20, 4 << 30),
        ubuntuImageID: (885 << 20, 2560 << 20, 4 << 30),
        "fedora-44": (600 << 20, 720 << 20, 5 << 30),
    ]

    static let ubuntuImageID = "ubuntu-26.04"

    public static let ubuntuDesktopID = "ubuntu-26.04-desktop"

    // A cloud image with a desktop installed in the creation. A 16:10 display inside screen_capture's default long
    // edge, so agents get its pixels one to one; installedSize is the set-up's growth with its packages at its peak
    // when measured, 1.72 GB for Debian's (ADR-0136). Ubuntu's has Fedora Workstation's resources, as Ubuntu Desktop
    // asks 4 GB of memory and 25 GB of disk (ADR-0234). Desktops run on the OSMates engine, which has 3D on every macOS
    // OSMates runs on (ADR-0223).
    static func desktopTemplates(images: [GuestImage]) -> [MachineTemplate] {
        var templates: [MachineTemplate] = []
        if let ubuntu = images.first(where: { $0.id == ubuntuImageID }) {
            let base = cloudImage(ubuntu)
            templates.append(
                MachineTemplate(
                    id: ubuntuDesktopID, title: "Ubuntu 26.04 LTS Desktop", system: .linux, engine: .hypervisor,
                    source: .cloudImage,
                    defaults: MachineResources(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30),
                    minimums: MachineResources(
                        cpuCount: MachineRequirements.linux.cpuCount, memorySize: 4 << 30, diskSize: 25 << 30),
                    display: DisplaySpec(width: 1280, height: 800), downloadSize: base.downloadSize,
                    unpackedSize: base.unpackedSize, installedSize: 6 << 30, image: ubuntu.id, desktop: .gnome,
                    acceleratedGraphics: true, sound: true))
        }
        if let debian = images.first(where: { $0.id == GuestImage.defaultID }) {
            let base = cloudImage(debian)
            templates.append(
                MachineTemplate(
                    id: "debian-13-desktop", title: "Debian 13 Desktop", system: .linux, engine: .hypervisor,
                    source: .cloudImage, defaults: base.defaults,
                    minimums: MachineResources(
                        cpuCount: MachineRequirements.linux.cpuCount, memorySize: 2 << 30, diskSize: 16 << 30),
                    display: DisplaySpec(width: 1280, height: 800), downloadSize: base.downloadSize,
                    unpackedSize: base.unpackedSize, installedSize: 3 << 30, image: debian.id, desktop: .xfce,
                    acceleratedGraphics: true, sound: true))
        }
        return templates
    }

    public static let agentLinuxID = "agent-linux"

    // Debian's cloud image without a desktop, at 2 vCPUs, 1 GiB and 8 GiB, which machines without a source are cloned
    // from: the creation boots it once and makes it a template (ADR-0162).
    static func agentTemplates(images: [GuestImage]) -> [MachineTemplate] {
        guard let debian = images.first(where: { $0.id == GuestImage.defaultID }) else { return [] }
        let base = cloudImage(debian)
        return [
            MachineTemplate(
                id: agentLinuxID, title: "Debian 13 for Agents", system: .linux, engine: .virtualization,
                source: .cloudImage, defaults: MachineResources(cpuCount: 2, memorySize: 1 << 30, diskSize: 8 << 30),
                minimums: base.minimums, display: nil, downloadSize: base.downloadSize,
                unpackedSize: base.unpackedSize, installedSize: base.installedSize, image: debian.id,
                becomesTemplate: true)
        ]
    }

    // Omarchy's configurator asks 32 GiB; its install used under 2 GiB of memory and 4.5 GB of disk (ADR-0156). Its
    // configuration is made for screens of two pixels a point, and Hyprland picks scale 2 from the display's size
    // (ADR-0157). Ubuntu Server asks 1.5 GB of memory and 5 GB of disk for an ISO install. Fedora Server runs in about
    // 1 GiB and occupies about 2.5 GiB; its minimum memory leaves Anaconda's package transaction room. Both are
    // headless as their cloud images are (ADR-0173). Fedora Workstation asks 4 GB of memory and 20 GB of disk, and
    // has Debian 13 Desktop's display; CentOS Stream follows Fedora Server; openSUSE asks 2 GB and 16 GB for Btrfs
    // with snapshots (ADR-0204).
    static func installerTemplates(images: [GuestImage]) -> [MachineTemplate] {
        var templates: [MachineTemplate] = []
        if let omarchy = images.first(where: { $0.id == "omarchy" }) {
            templates.append(
                MachineTemplate(
                    id: omarchy.id, title: "Omarchy", system: .linux, engine: .hypervisor, source: .cloudImage,
                    defaults: MachineResources(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30),
                    minimums: MachineResources(
                        cpuCount: MachineRequirements.linux.cpuCount, memorySize: 4 << 30, diskSize: 32 << 30),
                    display: DisplaySpec(width: 2880, height: 1800, scale: 2), downloadSize: omarchyISOSize,
                    unpackedSize: omarchyISOSize, installedSize: 6 << 30, image: omarchy.id, installer: .omarchy,
                    acceleratedGraphics: true, sound: true))
        }
        if let ubuntu = images.first(where: { $0.id == ubuntuServerISOID }) {
            templates.append(
                MachineTemplate(
                    id: ubuntu.id, title: "Ubuntu Server 26.04 LTS (ISO)", system: .linux,
                    engine: .virtualization, source: .cloudImage,
                    defaults: MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30),
                    minimums: MachineResources(
                        cpuCount: MachineRequirements.linux.cpuCount, memorySize: 2 << 30, diskSize: 8 << 30),
                    display: nil, downloadSize: ubuntuServerISOSize, unpackedSize: ubuntuServerISOSize,
                    installedSize: 6 << 30, image: ubuntu.id, installer: .ubuntuServer))
        }
        if let fedora = images.first(where: { $0.id == fedoraServerISOID }) {
            templates.append(
                MachineTemplate(
                    id: fedora.id, title: "Fedora Server 44 (ISO)", system: .linux, engine: .virtualization,
                    source: .cloudImage,
                    defaults: MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30),
                    minimums: MachineResources(
                        cpuCount: MachineRequirements.linux.cpuCount, memorySize: 2 << 30, diskSize: 8 << 30),
                    display: nil, downloadSize: fedoraServerISOSize, unpackedSize: fedoraServerISOSize,
                    installedSize: 3 << 30, image: fedora.id, installer: .fedoraServer))
        }
        if let workstation = images.first(where: { $0.id == fedoraWorkstationISOID }) {
            templates.append(
                MachineTemplate(
                    id: workstation.id, title: "Fedora Workstation 44 (ISO)", system: .linux,
                    engine: .hypervisor, source: .cloudImage,
                    defaults: MachineResources(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30),
                    minimums: MachineResources(
                        cpuCount: MachineRequirements.linux.cpuCount, memorySize: 4 << 30, diskSize: 20 << 30),
                    display: DisplaySpec(width: 1280, height: 800), downloadSize: fedoraWorkstationISOSize,
                    unpackedSize: fedoraWorkstationISOSize, installedSize: 8 << 30, image: workstation.id,
                    installer: .fedoraWorkstation, acceleratedGraphics: true, sound: true))
        }
        if let centOS = images.first(where: { $0.id == centOSStreamISOID }) {
            templates.append(
                MachineTemplate(
                    id: centOS.id, title: "CentOS Stream 10 (ISO)", system: .linux, engine: .virtualization,
                    source: .cloudImage,
                    defaults: MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30),
                    minimums: MachineResources(
                        cpuCount: MachineRequirements.linux.cpuCount, memorySize: 2 << 30, diskSize: 10 << 30),
                    display: nil, downloadSize: centOSStreamISOSize, unpackedSize: centOSStreamISOSize,
                    installedSize: 3 << 30, image: centOS.id, installer: .centOSStream))
        }
        if let leap = images.first(where: { $0.id == openSUSELeapISOID }) {
            templates.append(
                MachineTemplate(
                    id: leap.id, title: "openSUSE Leap 16.0 (ISO)", system: .linux, engine: .virtualization,
                    source: .cloudImage,
                    defaults: MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30),
                    minimums: MachineResources(
                        cpuCount: MachineRequirements.linux.cpuCount, memorySize: 2 << 30, diskSize: 16 << 30),
                    display: nil, downloadSize: openSUSELeapISOSize, unpackedSize: openSUSELeapISOSize,
                    installedSize: 4 << 30, image: leap.id, installer: .openSUSELeap))
        }
        return templates
    }

    static let omarchyISOSize: UInt64 = 6_071_351_296
    public static let ubuntuServerISOID = "ubuntu-26.04-server-iso"
    static let ubuntuServerISOSize: UInt64 = 3_076_861_952
    public static let fedoraServerISOID = "fedora-44-server-iso"
    static let fedoraServerISOSize: UInt64 = 3_662_544_896
    public static let fedoraWorkstationISOID = "fedora-44-workstation-iso"
    static let fedoraWorkstationISOSize: UInt64 = 1_247_682_560
    // The newest ISO's size when this was written; the server's Content-Length stands in at a download.
    public static let centOSStreamISOID = "centos-stream-10-iso"
    static let centOSStreamISOSize: UInt64 = 1_027_641_344
    public static let openSUSELeapISOID = "opensuse-leap-16.0-iso"
    static let openSUSELeapISOSize: UInt64 = 4_642_045_952

    // FreeBSD's cloud image on the engine, the one engine with its devices and a console FreeBSD writes to, with a
    // display for its console. Its sizes are the 15.1 image's: the download, the allocated blocks of its 6.03 GiB
    // RAW disk, and that disk, which a root disk cannot be smaller than (ADR-0207).
    static func freeBSDTemplates(images: [GuestImage]) -> [MachineTemplate] {
        guard let image = images.first(where: { $0.id == GuestImage.freeBSDID }) else { return [] }
        return [
            MachineTemplate(
                id: image.id, title: image.title, system: .freeBSD, engine: .hypervisor, source: .cloudImage,
                defaults: MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30),
                minimums: MachineResources(
                    cpuCount: MachineRequirements.linux.cpuCount, memorySize: MachineRequirements.linux.memorySize,
                    diskSize: 7 << 30),
                display: DisplaySpec(width: 1280, height: 800), downloadSize: freeBSDImageSize,
                unpackedSize: 2_296_492_032, installedSize: 1 << 30)
        ]
    }

    static let freeBSDImageSize: UInt64 = 595_324_072

    // Its download and unpacked sizes are the image's, known once it is inspected or the server answers (ADR-0090).
    public static let linuxImage = MachineTemplate(
        id: "linux", title: "Linux from a Disk Image", system: .linux, engine: .virtualization, source: .diskImage,
        defaults: MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30),
        minimums: MachineResources(
            cpuCount: MachineRequirements.linux.cpuCount, memorySize: MachineRequirements.linux.memorySize,
            diskSize: MachineConfiguration.minimumDiskSize),
        display: nil, downloadSize: 0, unpackedSize: 0, installedSize: 1 << 30)

    public static let linuxISOID = "linux-iso"

    // Any arm64 ISO the person installs by hand in the window, with Debian 13 Desktop's display; most such installs are
    // desktops, so it has their defaults, the engine among them. Nothing is downloaded or copied: the ISO stays where
    // it is (ADR-0204, ADR-0223).
    public static let linuxISO = MachineTemplate(
        id: linuxISOID, title: "Linux from an ISO", system: .linux, engine: .hypervisor, source: .installerDisc,
        defaults: MachineResources(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30),
        minimums: MachineResources(
            cpuCount: MachineRequirements.linux.cpuCount, memorySize: MachineRequirements.linux.memorySize,
            diskSize: MachineConfiguration.minimumDiskSize),
        display: DisplaySpec(width: 1280, height: 800), downloadSize: 0, unpackedSize: 0, installedSize: 8 << 30)

    // A Retina window of 1440 x 900 points at 160 pixels per inch; the restore image says the minimums (ADR-0048).
    public static let macOS = MachineTemplate(
        id: RestoreImage.catalogID, title: "macOS", system: .macOS, engine: .virtualization, source: .restoreImage,
        defaults: MachineResources(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30),
        minimums: MachineResources(cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30),
        display: DisplaySpec(width: 2880, height: 1800, scale: 2), downloadSize: 25 << 30, unpackedSize: 0,
        installedSize: 33 << 30)

    public static let macOSXcodeID = "macos-xcode"

    // macOS with the Mac's Xcode, its first launch and the iOS Simulator, signed in by itself, which only the person
    // makes and which ends as a template (ADR-0179). Its room is macOS's peak plus an estimated 20 GB for Xcode 27.1
    // and the iOS 27.1 runtime unpacked, from their sizes on this Mac; the disk leaves room for builds.
    public static let macOSXcode = MachineTemplate(
        id: macOSXcodeID, title: "macOS for Xcode", system: .macOS, engine: .virtualization, source: .restoreImage,
        defaults: MachineResources(cpuCount: 4, memorySize: 8 << 30, diskSize: 96 << 30),
        minimums: MachineResources(cpuCount: 2, memorySize: 8 << 30, diskSize: 64 << 30),
        display: macOS.display, downloadSize: macOS.downloadSize, unpackedSize: 0, installedSize: 53 << 30,
        becomesTemplate: true, setsUpXcode: true)

    // A Retina window of 1440 x 900 points, one guest pixel to a screen pixel, at 200% (ADR-0044).
    public static let windows = MachineTemplate(
        id: WindowsInstallation.catalogID, title: "Windows 11 for Arm", system: .windows, engine: .hypervisor,
        source: .installationMedia,
        defaults: MachineResources(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30),
        minimums: MachineResources(
            cpuCount: WindowsInstallation.minimumCPUCount, memorySize: WindowsInstallation.minimumMemorySize,
            diskSize: WindowsInstallation.minimumDiskSize),
        display: DisplaySpec(width: 2880, height: 1800, scale: 2), downloadSize: 0, unpackedSize: 0,
        installedSize: 24 << 30)

    // What a request names to import another app's machine: osmatesd takes the template of the system its survey
    // finds, one of `imports` (ADR-0147 point 1).
    public static let importID = "import"

    public static var imports: [MachineTemplate] { [windowsImport, linuxImport, macOSImport] }

    public static func isImport(_ id: String) -> Bool {
        id == importID || imports.contains { $0.id == id }
    }

    // Nil for FreeBSD, which no survey finds.
    public static func imported(for system: GuestOperatingSystem) -> MachineTemplate? {
        switch system {
        case .windows: windowsImport
        case .linux: linuxImport
        case .macOS: macOSImport
        case .freeBSD: nil
        }
    }

    // The Windows template's defaults and minimums; the disk is the source's (ADR-0117).
    public static let windowsImport = MachineTemplate(
        id: "windows-import", title: "Windows from Another App", system: .windows, engine: .hypervisor,
        source: .otherApp, defaults: windows.defaults,
        minimums: MachineResources(
            cpuCount: windows.minimums.cpuCount, memorySize: windows.minimums.memorySize,
            diskSize: MachineConfiguration.minimumDiskSize),
        display: windows.display,
        downloadSize: 0, unpackedSize: 0, installedSize: 0)

    // A Linux display, on Virtualization.framework, which takes one pixel to a point (ADR-0147 point 2).
    public static let linuxImport = MachineTemplate(
        id: "linux-import", title: "Linux from Another App", system: .linux, engine: .virtualization,
        source: .otherApp, defaults: MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30),
        minimums: MachineResources(
            cpuCount: MachineRequirements.linux.cpuCount, memorySize: MachineRequirements.linux.memorySize,
            diskSize: MachineConfiguration.minimumDiskSize),
        display: DisplaySpec(width: 1280, height: 800), downloadSize: 0, unpackedSize: 0, installedSize: 0)

    // The macOS template's defaults and minimums; the disk is the source's (ADR-0147 point 1).
    public static let macOSImport = MachineTemplate(
        id: "macos-import", title: "macOS from Another App", system: .macOS, engine: .virtualization,
        source: .otherApp, defaults: macOS.defaults,
        minimums: MachineResources(
            cpuCount: macOS.minimums.cpuCount, memorySize: macOS.minimums.memorySize,
            diskSize: MachineConfiguration.minimumDiskSize),
        display: macOS.display, downloadSize: 0, unpackedSize: 0, installedSize: 0)
}

extension MachineRequest {
    // The template's defaults where the person gives no CPUs, memory or disk; what they give is kept as it is, for the
    // check to refuse what the system or this Mac can't take.
    public init(
        template: MachineTemplate, name: String, hostName: String? = nil, cpuCount: Int? = nil,
        memorySize: UInt64? = nil, diskSize: UInt64? = nil
    ) {
        self.init(
            name: name, hostName: hostName, image: template.id, cpuCount: cpuCount ?? template.defaults.cpuCount,
            memorySize: memorySize ?? template.defaults.memorySize, diskSize: diskSize ?? template.defaults.diskSize,
            display: template.display)
    }
}
