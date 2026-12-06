import Foundation
import OSMatesDomain
import OSMatesPresentation

// The Welcome window's words: the journey's actions and states, which the engine leaves to the interface
// (ADR-0236). "Settings > General" and the like keep no-break spaces, so a path never breaks in the middle.
public enum WelcomeWords {
    public static var windowTitle: String { String(localized: "Welcome to OSMates", bundle: .module) }

    static func title(of action: WelcomeAction) -> String {
        switch action {
        case .continue: String(localized: "Continue", bundle: .module)
        case .createMachines(let count):
            count > 1
                ? String(localized: "Create Machines", bundle: .module)
                : String(localized: "Create Machine", bundle: .module)
        case .createLater: String(localized: "Create Later", bundle: .module)
        case .openLoginItems: BackgroundServiceWords.title(of: .openLoginItems)
        case .openDownloadPage: BackgroundServiceWords.title(of: .openDownloadPage)
        case .reportProblem: String(localized: "Report a Problem…", bundle: .module)
        case .tryAgain: String(localized: "Try Again", bundle: .module)
        case .chooseAnotherSystem: String(localized: "Choose Another System", bundle: .module)
        case .signIn: String(localized: "Sign In…", bundle: .module)
        case .signInLater: String(localized: "Sign In Later", bundle: .module)
        case .setUpLater: String(localized: "Set Up Later", bundle: .module)
        case .done: String(localized: "Done", bundle: .module)
        }
    }

    static var back: String { String(localized: "Back", bundle: .module) }

    static func announcement(_ announcement: WelcomeJourney.Announcement) -> String {
        switch announcement {
        case .serviceOn: BackgroundServiceWords.description(.running)
        case .signedIn: String(localized: "Signed in.", bundle: .module)
        case .machineReady(let name): CreationWords.ready(name)
        case .creationFailed(let name): CreationWords.failed(name)
        }
    }

    // MARK: - Start

    static var startLead: String {
        String(
            localized: "OSMates runs Linux, Windows and macOS on this Mac, in machines you and your AI agents can use.",
            bundle: .module)
    }

    static var goalQuestion: String { String(localized: "What do you want to use OSMates for?", bundle: .module) }

    static func title(of goal: WelcomeGoal) -> String {
        switch goal {
        case .desktop: String(localized: "A desktop for me", bundle: .module)
        case .agents: String(localized: "Machines for my AI agents", bundle: .module)
        case .both: String(localized: "Both", bundle: .module, comment: "The welcome's goal: a desktop and agents")
        }
    }

    static func detail(of goal: WelcomeGoal) -> String {
        switch goal {
        case .desktop: String(localized: "Linux, Windows or macOS in a window on your Mac.", bundle: .module)
        case .agents:
            String(
                localized: "Claude Code, Codex and other agents run code in machines instead of on your Mac.",
                bundle: .module)
        case .both: String(localized: "A desktop for you, and machines your agents can use.", bundle: .module)
        }
    }

    static func symbol(of goal: WelcomeGoal) -> String {
        switch goal {
        case .desktop: "macwindow"
        case .agents: "apple.terminal.on.rectangle"
        case .both: "macwindow.stack"
        }
    }

    static var startFooter: String { String(localized: "You can create any kind of machine later.", bundle: .module) }

    // MARK: - Service

    static var serviceTitle: String { String(localized: "Run Machines in the Background", bundle: .module) }

    static var serviceBody: String {
        String(
            localized:
                "When you click Continue, macOS adds OSMates to Login Items & Extensions and may show a notification about it. You can turn it off there or in Settings\u{A0}>\u{A0}General.",
            bundle: .module)
    }

    static var serviceOffFooter: String {
        String(localized: "To turn it off, choose OSMates\u{A0}>\u{A0}Settings, then General.", bundle: .module)
    }

    static var approvalStatus: String {
        String(localized: "This page continues by itself once OSMates is allowed.", bundle: .module)
    }

    static func serviceFailed(_ reason: String) -> String {
        String(localized: "macOS didn’t turn on OSMates’ background service: \(reason)", bundle: .module)
    }

    static var serviceMissing: String {
        String(localized: "This copy of OSMates is missing its background service.", bundle: .module)
    }

    static var downloadAgain: String { String(localized: "Download OSMates again.", bundle: .module) }

    // MARK: - First machine

    static var desktopTitle: String { String(localized: "Choose Your Desktop", bundle: .module) }
    static var desktopLead: String {
        String(
            localized: "OSMates downloads the system, sets it up and opens its window when it’s ready.",
            bundle: .module)
    }

    static var agentsMachineTitle: String { String(localized: "Set Up a Machine for Your Agents", bundle: .module) }
    static var agentsMachineLead: String {
        String(
            localized:
                "Agents start a copy of this small Linux machine for each task, so they never run code on your Mac. OSMates makes it now, once.",
            bundle: .module)
    }

    static var loadingSystems: String {
        String(localized: "Getting the systems from OSMates’ background service", bundle: .module)
    }

    static var notAnswering: String {
        String(localized: "OSMates’ background service isn’t responding.", bundle: .module)
    }

    static var cannotVirtualize: String { String(localized: "This Mac can’t run virtual machines.", bundle: .module) }

    static func couldNotBeCreated(_ name: String) -> String {
        String(localized: "“\(name)” Couldn’t Be Created", bundle: .module)
    }

    static func inLibrary(_ name: String) -> String {
        String(localized: "“\(name)” is in your library.", bundle: .module)
    }

    static var showInLibrary: String { String(localized: "Show in Library", bundle: .module) }
    static func showInLibrary(_ name: String) -> String {
        String(localized: "Show “\(name)” in Library", bundle: .module)
    }
    static var otherSystems: String { String(localized: "Other Systems…", bundle: .module) }
    static var customize: String { String(localized: "Customize…", bundle: .module) }
    static var chooseFileAndResume: String { String(localized: "Choose the File and Resume…", bundle: .module) }
    static var collectDiagnostics: String { BackgroundServiceWords.title(of: .collectDiagnostics) }

    static var system: String { String(localized: "System", bundle: .module) }
    static var desktop: String { String(localized: "Desktop", bundle: .module) }
    static var installationFile: String { String(localized: "Installation File", bundle: .module) }
    static var none: String { String(localized: "None", bundle: .module, comment: "No installation file chosen") }
    static var chooseISO: String { String(localized: "Choose ISO…", bundle: .module) }
    static var downloadFromMicrosoft: String { String(localized: "Download from Microsoft…", bundle: .module) }
    static var version: String { String(localized: "Version", bundle: .module) }
    static var askingApple: String { String(localized: "Asking Apple for the size…", bundle: .module) }
    static var appleDidNotAnswer: String { String(localized: "Apple didn’t answer.", bundle: .module) }
    static var machineName: String { String(localized: "Machine Name", bundle: .module) }
    static var user: String { String(localized: "User", bundle: .module) }
    static var password: String { String(localized: "Password", bundle: .module) }
    static var verify: String { String(localized: "Verify", bundle: .module) }
    static var uses: String { String(localized: "Uses", bundle: .module) }
    static var forYourAgents: String { String(localized: "For Your Agents", bundle: .module) }
    static var download: String { String(localized: "Download", bundle: .module) }
    static var eachCopyUses: String { String(localized: "Each Copy Uses", bundle: .module) }

    static func systemName(_ system: GuestOperatingSystem) -> String {
        switch system {
        case .linux: String(localized: "Linux", bundle: .module)
        case .windows: String(localized: "Windows 11", bundle: .module)
        case .macOS: String(localized: "macOS", bundle: .module)
        case .freeBSD: String(localized: "FreeBSD", bundle: .module)
        }
    }

    // The Desktop pop-up's names: the distribution, then its desktop.
    static func desktopName(_ offer: FirstMachineOffer) -> String {
        let template = offer.template
        switch template.installer {
        case .omarchy?: return String(localized: "Omarchy with Hyprland", bundle: .module)
        case .fedoraWorkstation?: return String(localized: "Fedora Workstation 44 with GNOME", bundle: .module)
        default: break
        }
        switch template.id {
        case MachineTemplate.ubuntuDesktopID: return String(localized: "Ubuntu 26.04 LTS with GNOME", bundle: .module)
        case "debian-13-desktop": return String(localized: "Debian 13 with Xfce", bundle: .module)
        default: return template.title
        }
    }

    // What the offer downloads and how long its set-up takes after that, in times that hold on any network.
    static func offerDetail(_ offer: FirstMachineOffer) -> String? {
        let size = offer.download.map(approximately)
        switch (offer.setup, size) {
        case (.fewMinutes, let size?):
            return String(localized: "Downloads about \(size). Ready in a few minutes.", bundle: .module)
        case (.upToAnHour, let size?):
            return String(
                localized: "Downloads about \(size), then packages. Setup can take up to an hour.", bundle: .module)
        case (.shortlyAfterDownload, let size?):
            return String(
                localized: "Downloads about \(size). Ready a minute or two after the download.", bundle: .module)
        case (.about20Minutes, _):
            return String(
                localized:
                    "Needs Microsoft’s Windows 11 for Arm ISO and a Windows license. Setup runs about 20 minutes on its own.",
                bundle: .module)
        case (_, let size?):
            return String(localized: "Downloads about \(size).", bundle: .module)
        case (_, nil):
            return nil
        }
    }

    static func macOSDetail(_ offer: FirstMachineOffer) -> String? {
        switch offer.availability {
        case .needsMacOS(let version):
            return String(
                localized:
                    "This Mac doesn’t install or run macOS \(version.major), which needs macOS 26.6 or later. Update this Mac, or choose an IPSW file of macOS 26 in Other Systems.",
                bundle: .module)
        case .ready where offer.asksPassword:
            return String(
                localized: "Downloads from Apple, then sets up its account and signs in by itself.", bundle: .module)
        case .ready:
            return String(
                localized:
                    "Downloads from Apple. In its window, you finish Setup Assistant, then install OSMates Agent.",
                bundle: .module)
        case .waitingForApple, .needsFile:
            return nil
        }
    }

    static func newestMacOS(_ version: String) -> String {
        String(localized: "macOS \(version), the newest for this Mac", bundle: .module)
    }

    static var setupAssistantAccount: String {
        String(localized: "You make the account in Setup Assistant, in the machine’s window.", bundle: .module)
    }

    static func passwordDetail(linux: Bool) -> String {
        linux
            ? String(
                localized: "You use this password to sign in and unlock the screen. SSH takes your keys from ~/.ssh.",
                bundle: .module)
            : String(localized: "You use this password to sign in and unlock the screen.", bundle: .module)
    }

    static func resources(_ resources: MachineResources) -> String {
        String(
            localized:
                "\(resources.cpuCount) CPUs, \(Formats.size(resources.memorySize)) memory, up to \(Formats.size(resources.diskSize)) of disk",
            bundle: .module)
    }

    static func copyResources(_ resources: MachineResources) -> String {
        String(
            localized:
                "\(resources.cpuCount) CPUs, \(Formats.size(resources.memorySize)) memory, \(Formats.size(resources.diskSize)) disk",
            bundle: .module)
    }

    static func alsoForAgents(_ title: String) -> String {
        String(localized: "Also set up \(title)", bundle: .module)
    }

    static func agentsDetail(sharesDownload: Bool, download: UInt64?) -> String {
        if sharesDownload {
            return String(
                localized: "A small Linux machine agents copy for each task. It shares the Debian download.",
                bundle: .module)
        }
        let size = approximately(download ?? 0)
        return String(
            localized: "A small Linux machine agents copy for each task. It downloads about \(size).", bundle: .module)
    }

    static func about(_ bytes: UInt64) -> String {
        String(localized: "About \(approximately(bytes))", bundle: .module)
    }

    // A size the words call "about", to two figures: 630 MB, 2.7 GB.
    static func approximately(_ bytes: UInt64) -> String {
        guard bytes >= 100 else { return Formats.fileSize(bytes) }
        let unit = pow(10, (log10(Double(bytes))).rounded(.down) - 1)
        return Formats.fileSize(UInt64((Double(bytes) / unit).rounded() * unit))
    }

    static var agentsMachineFooter: String {
        String(
            localized: "It has no window. Agents can also use any machine you create, once you allow them.",
            bundle: .module)
    }

    // MARK: - Account

    static var accountTitle: String { String(localized: "Sign In for OSMates Pro", bundle: .module) }
    static var accountLead: String {
        String(
            localized:
                "If you bought OSMates Pro, sign in with the TablePro Account you bought it on. Your purchase is on that account, which TablePro uses too.",
            bundle: .module)
    }

    static var accountBody: String {
        String(
            localized:
                "Pro keeps credentials out of your machines, exports recordings and agent trajectories, and runs a test matrix. OSMates Free is for any use and needs no account.",
            bundle: .module)
    }

    static var thisMac: String { String(localized: "This Mac", bundle: .module) }

    static func runs(_ edition: Edition) -> String {
        String(localized: "Runs \(EditionWords.edition(edition))", bundle: .module)
    }

    static var accountFooter: String {
        String(
            localized:
                "To sign in later, choose OSMates\u{A0}>\u{A0}Settings, then Account. A Mac without internet can be activated there too.",
            bundle: .module)
    }

    static func signedIn(as address: String?) -> String {
        guard let address else { return String(localized: "Signed in.", bundle: .module) }
        return String(localized: "Signed in as \(address).", bundle: .module)
    }

    static func thisMacRuns(_ edition: Edition) -> String {
        String(localized: "This Mac runs \(EditionWords.edition(edition)).", bundle: .module)
    }

    // Pro early access: "Your year of updates starts at OSMates 1.0." (ADR-0222).
    static func updatesFrom(_ release: String) -> String {
        String(localized: "Your year of updates starts at OSMates \(release).", bundle: .module)
    }

    static var manageMacs: String { String(localized: "Manage Macs…", bundle: .module) }

    // MARK: - Reports

    static var reportsTitle: String { String(localized: "Help Improve OSMates", bundle: .module) }

    static var reportsFooter: String {
        String(
            localized:
                "From its first launch, OSMates checks for updates once a day and downloads the systems you choose. Change these in Settings\u{A0}>\u{A0}Privacy and Settings\u{A0}>\u{A0}Updates.",
            bundle: .module)
    }

    static var reportsFooterWithoutUpdates: String {
        String(
            localized:
                "This build doesn’t update itself. Updates come to the copy of OSMates downloaded from osmates.com. Change these in Settings\u{A0}>\u{A0}Privacy and Settings\u{A0}>\u{A0}Updates.",
            bundle: .module)
    }

    static var privacyPolicy: String { String(localized: "Privacy Policy", bundle: .module) }
    static var termsOfService: String { String(localized: "Terms of Service", bundle: .module) }

    // MARK: - Agents

    static var agentsTitle: String { String(localized: "Connect Your AI Agents", bundle: .module) }
    static var agentsLead: String {
        String(
            localized:
                "A connected agent can create machines and use them. The first time it uses a machine, OSMates asks you in a separate window.",
            bundle: .module)
    }

    static var noAgentApp: String {
        String(
            localized:
                "OSMates didn’t find an agent app on this Mac. It works with Claude Code, Codex, Cursor, VS Code, Zed and others.",
            bundle: .module)
    }

    static var learnMore: String { String(localized: "Learn More", bundle: .module) }

    static var agentsFooter: String {
        String(
            localized:
                "Change connections later in Settings\u{A0}>\u{A0}Agents. Agents that only run shell commands use the osmates command, which you turn on in Settings\u{A0}>\u{A0}Command\u{A0}Line.",
            bundle: .module)
    }

    // MARK: - Finish

    static func finishTitle(_ finish: WelcomeJourney.Finish) -> String {
        switch finish {
        case .creating(let name): String(localized: "Creating “\(name)”", bundle: .module)
        case .ready(let name): String(localized: "“\(name)” Is Ready", bundle: .module)
        case .agentsCreating: String(localized: "Setting Up Machines for Your Agents", bundle: .module)
        case .agentsReady: String(localized: "Your Agents Are Ready", bundle: .module)
        case .noMachine: String(localized: "OSMates Is Ready", bundle: .module)
        case .failed(let name, _): couldNotBeCreated(name)
        }
    }

    // The lead's sentences, one line each, so a centered lead never ends on a word of its own.
    static func finishLead(_ finish: WelcomeJourney.Finish) -> [String] {
        switch finish {
        case .creating:
            [
                String(localized: "Its window opens when it’s ready.", bundle: .module),
                String(localized: "You can close this window; creating goes on.", bundle: .module),
                String(localized: "It starts when it’s ready, even if you quit OSMates.", bundle: .module),
            ]
        case .ready: [String(localized: "Its window opens when you click Done.", bundle: .module)]
        case .agentsCreating, .agentsReady:
            [String(localized: "Agents now start copies of Debian 13 for Agents.", bundle: .module)]
        case .noMachine:
            [String(localized: "Create a machine any time with File\u{A0}>\u{A0}New\u{A0}Machine.", bundle: .module)]
        case .failed: []
        }
    }

    static var finishSetupAssistant: String {
        String(
            localized: "In its window, finish Setup Assistant, then install OSMates Agent from My Shared Files.",
            bundle: .module)
    }

    static func asking(_ agent: String) -> String {
        String(localized: "\(agent) is asking to use a machine.", bundle: .module)
    }

    static var answer: String { String(localized: "Answer…", bundle: .module) }
    static var tryIt: String { String(localized: "Try It", bundle: .module) }

    static func tryItIntro(_ agent: String) -> String {
        String(localized: "In \(agent), start a new session and ask:", bundle: .module)
    }

    static func prompt(_ prompt: WelcomeJourney.TryIt.Prompt) -> String {
        switch prompt {
        case .runInNewMachine: String(localized: "Use OSMates to run uname -a in a new machine.", bundle: .module)
        case .screenshot(let name): String(localized: "Use OSMates to take a screenshot of \(name).", bundle: .module)
        }
    }

    static var copy: String { String(localized: "Copy", bundle: .module) }
    static var copied: String { String(localized: "Copied", bundle: .module) }
}
