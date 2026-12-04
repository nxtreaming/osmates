import Foundation

// One case per system an official ISO installs, each with the installer it runs (ADR-0156, ADR-0173, ADR-0204).
public enum LinuxInstaller: String, Codable, Hashable, Sendable, CaseIterable {
    case omarchy
    case ubuntuServer
    case fedoraServer
    case fedoraWorkstation
    case centOSStream
    case openSUSELeap

    // The program on the ISO that reads the answer disc.
    public enum Program: Sendable {
        case omarchy
        // Ubuntu's installer, which reads autoinstall from cloud-init's NoCloud user-data.
        case subiquity
        // Fedora's and CentOS's installer, which reads a kickstart from a volume labeled OEMDRV.
        case anaconda
        // openSUSE's installer, which reads a profile from a volume labeled OEMDRV.
        case agama
    }

    public var program: Program {
        switch self {
        case .omarchy: .omarchy
        case .ubuntuServer: .subiquity
        case .fedoraServer, .fedoraWorkstation, .centOSStream: .anaconda
        case .openSUSELeap: .agama
        }
    }

    public var title: String {
        switch self {
        case .omarchy: "Omarchy"
        case .ubuntuServer: "Ubuntu"
        case .fedoraServer, .fedoraWorkstation: "Fedora"
        case .centOSStream: "CentOS Stream"
        case .openSUSELeap: "openSUSE"
        }
    }

    // What the installed system signs in to at its screen; nil for a server.
    public var desktop: String? {
        switch self {
        case .omarchy: "Hyprland"
        case .fedoraWorkstation: "GNOME"
        case .ubuntuServer, .fedoraServer, .centOSStream, .openSUSELeap: nil
        }
    }

    // A network install ISO, whose installer takes the system's packages from the distribution's mirrors.
    public var downloadsPackages: Bool {
        self == .fedoraWorkstation || self == .centOSStream
    }

    // The installer sets the locale, time zone and keyboard up from the creation's (ADR-0165).
    public var takesLocale: Bool {
        self != .omarchy
    }

    // Run by the installed system's agent at its first answer; Omarchy's set-up turns the guest off by itself.
    public var finishScript: String? {
        switch program {
        case .omarchy: nil
        case .subiquity: AutoinstallAnswers.finishScript
        case .anaconda: KickstartAnswers.finishScript
        case .agama: AgamaAnswers.finishScript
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
    case agama(AgamaAnswers)

    public static let setUpScriptName = "osmates-setup"
    public static let agentFileName = CloudInitSeed.agentFileName

    public static let setUpCommand = setUpCommand(finding: "findfs LABEL=cidata 2>/dev/null || findfs LABEL=CIDATA")

    // Mounts the answer disc the command finds and runs OSMates' set-up from it.
    static func setUpCommand(finding volume: String) -> String {
        "d=$(\(volume)) && mkdir -p /run/osmates && mount -o ro \"$d\" /run/osmates "
            + "&& sh /run/osmates/\(setUpScriptName)"
    }

    // SSH keeps to keys when the account has a password, in a script that has `target` and `fail` (ADR-0215).
    static let sshdSetUp = #"""
        sshd_settings=\#(LinuxPassword.sshdSettingsPath)
        { mkdir -p "$target${sshd_settings%/*}" \
            && printf '%s' '\#(LinuxPassword.sshdSettings)' > "$target$sshd_settings"; } || fail ssh $?

        """#

    // The set-up's failure line names its step; any other failure of the installer gets the error command's.
    static let failureMark = "/run/osmates-setup-failed"

    // An installed system's first boot ends as systemd starts the serial gettys, which hang up hvc0 so that a write in
    // flight there fails with EIO: each line is written again until hvc0 takes it.
    static let consoleLine = #"""
        say() {
            tries=1
            until { printf '\n\#(LinuxDesktop.consolePrefix)%s\n' "$1" > /dev/hvc0; } 2> /dev/null; do
                [ "$tries" -lt 10 ] || return 1
                tries=$((tries + 1))
                sleep 1
            done
        }

        """#

    static let errorCommand =
        "[ -e \(failureMark) ] || printf '\\n%s\\n' "
        + "'\(LinuxDesktop.consolePrefix)failed the installer stopped with an error' > /dev/hvc0"

    // Omarchy's loader and cloud-init's NoCloud read a volume labeled cidata; Anaconda's initramfs and Agama one
    // labeled OEMDRV.
    public var volumeName: String {
        switch self {
        case .omarchy, .subiquity: "cidata"
        case .anaconda: KickstartAnswers.volumeName
        case .agama: AgamaAnswers.volumeName
        }
    }

    public var files: [String: String] {
        switch self {
        case .omarchy(let answers): answers.files
        case .subiquity(let answers): answers.files
        case .anaconda(let answers): answers.files
        case .agama(let answers): answers.files
        }
    }
}
