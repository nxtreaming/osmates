import Foundation

// One case per installer, whatever distribution ships it (ADR-0156, ADR-0173).
public enum LinuxInstaller: String, Codable, Hashable, Sendable, CaseIterable {
    case omarchy
    // Ubuntu's installer, which reads autoinstall from cloud-init's NoCloud user-data.
    case subiquity
    // Fedora's installer, which reads a kickstart from a volume labeled OEMDRV.
    case anaconda

    public var title: String {
        switch self {
        case .omarchy: "Omarchy"
        case .subiquity: "Ubuntu"
        case .anaconda: "Fedora"
        }
    }

    // What the installed system signs in to at its screen; nil for a server.
    public var desktop: String? {
        switch self {
        case .omarchy: "Hyprland"
        case .subiquity, .anaconda: nil
        }
    }

    // The installer sets the locale, time zone and keyboard up from the creation's (ADR-0165).
    public var takesLocale: Bool {
        self != .omarchy
    }

    // Run by the installed system's agent at its first answer; Omarchy's set-up turns the guest off by itself.
    public var finishScript: String? {
        switch self {
        case .omarchy: nil
        case .subiquity: AutoinstallAnswers.finishScript
        case .anaconda: KickstartAnswers.finishScript
        }
    }

    public var finishesThroughItsAgent: Bool {
        finishScript != nil
    }
}

// The answer disc of an installation: the installer's files, the guest agent and OSMates' set-up.
public enum InstallerAnswers: Hashable, Sendable {
    case omarchy(OmarchyAnswers)
    case subiquity(AutoinstallAnswers)
    case anaconda(KickstartAnswers)

    public static let setUpScriptName = "osmates-setup"
    public static let agentFileName = CloudInitSeed.agentFileName

    public static let setUpCommand = setUpCommand(finding: "findfs LABEL=cidata 2>/dev/null || findfs LABEL=CIDATA")

    // Mounts the answer disc the command finds and runs OSMates' set-up from it.
    static func setUpCommand(finding volume: String) -> String {
        "d=$(\(volume)) && mkdir -p /run/osmates && mount -o ro \"$d\" /run/osmates "
            + "&& sh /run/osmates/\(setUpScriptName)"
    }

    // The set-up's failure line names its step; any other failure of the installer gets the error command's.
    static let failureMark = "/run/osmates-setup-failed"

    static let errorCommand =
        "[ -e \(failureMark) ] || printf '\\n%s\\n' "
        + "'\(LinuxDesktop.consolePrefix)failed the installer stopped with an error' > /dev/hvc0"

    public var installer: LinuxInstaller {
        switch self {
        case .omarchy: .omarchy
        case .subiquity: .subiquity
        case .anaconda: .anaconda
        }
    }

    // Omarchy's loader and cloud-init's NoCloud read a volume labeled cidata, Anaconda's initramfs one labeled OEMDRV.
    public var volumeName: String {
        switch self {
        case .omarchy, .subiquity: "cidata"
        case .anaconda: KickstartAnswers.volumeName
        }
    }

    public var hostname: String {
        switch self {
        case .omarchy(let answers): answers.hostname
        case .subiquity(let answers): answers.seed.hostname
        case .anaconda(let answers): answers.seed.hostname
        }
    }

    public var files: [String: String] {
        switch self {
        case .omarchy(let answers): answers.files
        case .subiquity(let answers): answers.files
        case .anaconda(let answers): answers.files
        }
    }
}
