import Foundation

// A machine the welcome offers for the person's goal, read from the catalog osmatesd lists and the Mac's macOS alone:
// nothing goes online but Apple's answer for macOS (ADR-0236).
public struct FirstMachineOffer: Hashable, Sendable, Identifiable {
    public enum Role: Hashable, Sendable {
        case desktop
        case agents
    }

    public enum Availability: Hashable, Sendable {
        case ready
        // Windows installs from the person's ISO.
        case needsFile(InstallationFileKind)
        // macOS from Apple, until Apple names its newest image for this Mac.
        case waitingForApple
        // Apple's newest image needs a later macOS on this Mac, as macOS 27 does on 26.4 and 26.5 (ADR-0221).
        case needsMacOS(MacOSVersion)
    }

    // What follows the download, in times that hold on any network.
    public enum Setup: Hashable, Sendable {
        case fewMinutes
        case shortlyAfterDownload
        case upToAnHour
        case about20Minutes
        // The template for agents boots once to set itself up (ADR-0162 point 2).
        case setUpBoot
        case unmeasured
    }

    public var template: MachineTemplate
    public var role: Role
    public var availability: Availability
    // The image and a desktop's packages; nil where only a server knows, as for the person's ISO and Apple's image.
    public var download: UInt64?
    public var setup: Setup
    // OSMates makes the account with the person's password. macOS does from macOS 27 on the Mac; before it, the person
    // finishes Setup Assistant in the machine's window (ADR-0221).
    public var asksPassword: Bool

    public init(
        template: MachineTemplate, role: Role, availability: Availability, download: UInt64?, setup: Setup,
        asksPassword: Bool
    ) {
        self.template = template
        self.role = role
        self.availability = availability
        self.download = download
        self.setup = setup
        self.asksPassword = asksPassword
    }

    public var id: String { template.id }

    // A second creation of a cached image downloads nothing, so the welcome makes the two in turn.
    public func sharesImage(with other: FirstMachineOffer) -> Bool {
        template.source == .cloudImage && other.template.source == .cloudImage && template.image == other.template.image
    }

    // The desktops in the order the welcome offers them, the default first, then the template for agents.
    public static func offers(
        goal: WelcomeGoal, host: HostCapacity, templates: [MachineTemplate], restoreImage: RestoreImage?
    ) -> [FirstMachineOffer] {
        var offers: [FirstMachineOffer] = []
        if goal.includesDesktop {
            offers += linuxDesktops(in: templates)
            if let windows = templates.first(where: { $0.system == .windows && $0.source == .installationMedia }) {
                offers.append(
                    FirstMachineOffer(
                        template: windows, role: .desktop, availability: .needsFile(.iso), download: nil,
                        setup: .about20Minutes, asksPassword: true))
            }
            if let macOS = templates.first(where: { $0.id == RestoreImage.catalogID }) {
                offers.append(Self.macOS(macOS, host: host.macOS, restoreImage: restoreImage))
            }
        }
        if goal.includesAgents, let agents = templates.first(where: { $0.id == MachineTemplate.agentLinuxID }) {
            offers.append(
                FirstMachineOffer(
                    template: agents, role: .agents, availability: .ready, download: agents.downloadSize,
                    setup: .setUpBoot, asksPassword: false))
        }
        return offers
    }

    // Ubuntu's desktop leads once the catalog has one; until then Debian's does.
    private static func linuxDesktops(in templates: [MachineTemplate]) -> [FirstMachineOffer] {
        templates.enumerated()
            .filter { _, template in
                template.system == .linux && template.isDesktop && template.source == .cloudImage
                    && !template.becomesTemplate
            }
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map { _, template in
                FirstMachineOffer(
                    template: template, role: .desktop, availability: .ready,
                    download: template.downloadSize + (template.desktop?.packagesDownload ?? 0),
                    setup: setup(of: template), asksPassword: template.takesPassword)
            }
    }

    private static func rank(_ template: MachineTemplate) -> Int {
        switch template.image {
        case let image where image.hasPrefix("ubuntu"): 0
        case GuestImage.defaultID: 1
        case MachineTemplate.fedoraWorkstationISOID: 2
        case LinuxInstaller.omarchy.rawValue: 3
        default: 4
        }
    }

    private static func setup(of template: MachineTemplate) -> Setup {
        switch template.installer {
        case .omarchy?: .shortlyAfterDownload
        case .fedoraWorkstation?: .upToAnHour
        case .none where template.desktop != nil: .fewMinutes
        default: .unmeasured
        }
    }

    private static func macOS(_ template: MachineTemplate, host: HostMacOS, restoreImage: RestoreImage?)
        -> FirstMachineOffer
    {
        let availability: Availability =
            switch restoreImage?.problem(on: host) {
            case .needsMacOS(let version)?: .needsMacOS(version)
            case _ where restoreImage == nil: .waitingForApple
            default: .ready
            }
        return FirstMachineOffer(
            template: template, role: .desktop, availability: availability, download: nil, setup: .unmeasured,
            asksPassword: restoreImage?.providesAccount(on: host) ?? host.has(.macGuestProvisioning))
    }
}
