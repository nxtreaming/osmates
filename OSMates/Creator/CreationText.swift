import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// The app's words for what the presentation models give as values (ADR-0047).
enum CreationText {
    // Files and free space, as Finder counts them.
    static func bytes(_ count: UInt64) -> String {
        Int64(clamping: count).formatted(.byteCount(style: .file))
    }

    // Memory and disks, which the person sets in whole gibibytes.
    static func size(_ count: UInt64) -> String {
        Int64(clamping: count).formatted(.byteCount(style: .memory))
    }

    static func system(_ system: GuestOperatingSystem?) -> String {
        switch system {
        case .linux: String(localized: "Linux")
        case .macOS: String(localized: "macOS")
        case .windows: String(localized: "Windows")
        case nil: String(localized: "Unknown system")
        }
    }

    // No vendor's logo: a symbol for the kind of system.
    static func symbol(_ system: GuestOperatingSystem?) -> String {
        switch system {
        case .linux: "terminal"
        case .macOS: "desktopcomputer"
        case .windows: "display"
        case nil: "rectangle.on.rectangle"
        }
    }

    static func state(_ state: LibraryEntry.State) -> String {
        switch state {
        case .starting: String(localized: "Starting")
        case .running: String(localized: "Running")
        case .paused: String(localized: "Paused")
        case .stopping: String(localized: "Shutting Down")
        case .stopped: String(localized: "Stopped")
        case .failed: String(localized: "Failed")
        case .suspended: String(localized: "Suspended")
        case .creating: String(localized: "Creating")
        case .interrupted: String(localized: "Interrupted")
        }
    }

    // A row's word for a machine's state, or a creation's step, which a search matches.
    static func status(_ item: LibraryEntry) -> String {
        if item.waitsForWindows, let wait = item.shutdownWait, wait.work == .installingUpdates {
            return wait.percent.map { String(localized: "Installing Updates, \($0)%") }
                ?? String(localized: "Installing Updates")
        }
        guard let progress = item.progress else {
            let state = state(item.state)
            guard let control = item.control else { return state }
            // The agent that uses the machine, which the search finds too (ADR-0085).
            return control.isPaused
                ? String(localized: "\(state), “\(control.name)” paused")
                : String(localized: "\(state), used by “\(control.name)”")
        }
        let text = self.progress(progress, system: item.system)
        return item.installationPause == nil ? text : String(localized: "\(text), paused")
    }

    static func progress(_ progress: CreationProgress, system: GuestOperatingSystem?) -> String {
        let amount =
            if let completed = progress.completed, let total = progress.total {
                String(localized: "\(bytes(completed)) of \(bytes(total))")
            } else if let completed = progress.completed {
                bytes(completed)
            } else {
                ""
            }
        switch progress.phase {
        case .preparing: return String(localized: "Preparing")
        case .downloading:
            return amount.isEmpty ? String(localized: "Downloading") : String(localized: "Downloading, \(amount)")
        case .verifying: return String(localized: "Verifying the image")
        case .unpacking: return String(localized: "Unpacking the image")
        case .copying: return String(localized: "Copying the installation file, \(amount)")
        case .installing:
            return system == .windows ? String(localized: "Installing Windows") : String(localized: "Installing macOS")
        case .startingMacOS: return String(localized: "Starting macOS for the first time")
        case .installingGuestAgent: return String(localized: "Installing the guest agent")
        case .finishing: return String(localized: "Finishing")
        case .stopping: return String(localized: "Stopping the installation")
        }
    }

    static func interruption(_ interruption: CreationInterruption) -> String {
        switch interruption {
        case .installationFileNeeded(let name):
            String(localized: "OSMates stopped while it read \(name). Resume, and choose the file again.")
        case .installerStopped:
            String(localized: "The installation stopped, as when the Mac restarts. Resume starts it over.")
        case .setUpStopped:
            String(localized: "The set-up stopped, as when the Mac restarts. Resume starts it again.")
        case .failed(let reason):
            reason
        }
    }

    static func problem(_ problem: MachineRequestProblem) -> String {
        switch problem.reason {
        case .nameNotALabel:
            String(localized: "Use lowercase letters, digits and hyphens, not at the start or the end.")
        case .nameTaken:
            String(localized: "A machine or a creation has this name.")
        case .windowsNameTooLong(let maximum):
            String(localized: "A Windows machine's name has at most \(maximum) characters.")
        case .windowsNameAllDigits:
            String(localized: "A Windows machine's name needs a letter or a hyphen.")
        case .invalidUser:
            String(localized: "Start with a lowercase letter, then use lowercase letters, digits, - and _.")
        case .rootUser:
            String(localized: "The account cannot be root.")
        case .passwordRequired:
            String(localized: "This system needs a password for its account.")
        case .passwordTooShort(let minimum):
            String(localized: "Use at least \(minimum) characters.")
        case .passwordNotTypeable:
            String(localized: "Use characters a US keyboard has: OSMates types the password to sign in.")
        case .passwordHasLineBreak:
            String(localized: "Use a password without a line break.")
        case .passwordsDiffer:
            String(localized: "The passwords differ.")
        case .tooFewCPUs(let minimum):
            String(localized: "This system needs at least \(minimum) CPUs.")
        case .tooManyCPUs(let maximum):
            String(localized: "This Mac gives a machine at most \(maximum) CPUs.")
        case .tooLittleMemory(let minimum):
            String(localized: "This system needs at least \(size(minimum)) of memory.")
        case .tooMuchMemory(let maximum):
            String(localized: "This Mac gives a machine at most \(size(maximum)) of memory.")
        case .memoryNotInMebibytes:
            String(localized: "Use a whole number of MB.")
        case .diskTooSmall(let minimum):
            String(localized: "This system needs a disk of at least \(size(minimum)).")
        case .diskTooLarge(let maximum):
            String(localized: "A new machine's disk has at most \(size(maximum)).")
        case .diskNotInBlocks:
            String(localized: "Use a whole number of 512-byte blocks.")
        case .display:
            String(localized: "This system cannot show that display.")
        case .installationFileRequired:
            String(localized: "Choose the installation file.")
        case .imageRequired:
            String(localized: "Choose a disk image OSMates can read, or give its URL.")
        case .imageNotHTTPS:
            String(localized: "Give an https URL.")
        case .imageURLHasCredentials:
            String(localized: "Give a URL without a user name or password.")
        case .imageURLNotForTemplate:
            String(localized: "A URL and a checksum are for a disk image's URL.")
        case .checksumRequired(let offered?):
            String(localized: "Give a checksum; \(offered.lastPathComponent) beside the image lists it.")
        case .checksumRequired(nil):
            String(localized: "Give a checksum: a digest, or the URL of the vendor's checksum file.")
        case .checksumInvalid:
            String(
                localized:
                    "Give sha256:<hex>, sha512:<hex>, a 64- or 128-digit digest, or the https URL of a checksum file.")
        case .userDataTooLarge(let maximum):
            String(localized: "Use user-data of at most \(bytes(maximum)).")
        case .userDataNotText:
            String(localized: "Use user-data that is UTF-8 text.")
        case .userDataUnknownType:
            String(
                localized:
                    "cloud-init would ignore this file: it is no MIME document and starts with none of #cloud-config, #!, #include and the other types cloud-init reads."
            )
        case .userDataCompression(let reason):
            String(localized: "The gzip file cannot be read: \(reason).")
        case .userDataNotForSystem:
            String(localized: "User-data is for Linux machines.")
        case .memoryLeavesTheMacLittle(let left):
            String(localized: "This leaves the Mac \(size(left)) while the machine runs; it may become slow.")
        case .diskLargerThanFreeSpace(let available):
            String(localized: "The disk can grow past the \(bytes(available)) free on the volume.")
        case .diskSmallerThanImage(let size):
            String(localized: "The image's disk is \(self.size(size)), so the machine's disk takes that size.")
        }
    }

    // What inspection found of a disk image the person chose (ADR-0090).
    static func diskImage(_ info: DiskImageInfo) -> String {
        let format =
            switch info.format {
            case .qcow2: "qcow2"
            case .raw: "RAW"
            case .asif: "ASIF"
            case .xz: "xz"
            }
        guard let size = info.virtualSize else {
            return String(localized: "\(format); OSMates checks that it starts once it is unpacked.")
        }
        return info.bootLoader == nil
            ? String(localized: "\(format), a \(self.size(size)) disk")
            : String(localized: "\(format), a \(self.size(size)) disk that starts arm64 UEFI")
    }

    static func userData(_ kind: GuestUserData.Kind, compressed: Bool) -> String {
        let type =
            switch kind {
            case .cloudConfig: "#cloud-config"
            case .script: String(localized: "a script")
            case .include: "#include"
            case .includeOnce: "#include-once"
            case .boothook: "#cloud-boothook"
            case .jinja: String(localized: "a Jinja template")
            case .archive: "#cloud-config-archive"
            case .partHandler: "#part-handler"
            case .jsonPatch: "#cloud-config-jsonp"
            case .mime: String(localized: "a MIME document")
            }
        return compressed ? String(localized: "\(type), from gzip") : type
    }

    // osmatesd's own words for what failed, except where they name a command of the CLI.
    static func failure(_ error: any Error) -> String {
        switch error as? ServiceError {
        case .creationExists(let name, interrupted: true):
            String(
                localized:
                    "“\(name)” stopped while it was being created. Select it in the library to resume or delete it.")
        case .creationExists(let name, interrupted: false):
            String(localized: "“\(name)” is being created. Select it in the library to follow or stop it.")
        case .installationFileNeeded(let name):
            String(localized: "OSMates needs \(name) again. Resume, and choose the file again.")
        case .unsupportedImage(let problem):
            problem.description
        case .imageChecksumRequired(let offered?):
            String(localized: "The download needs a checksum; \(offered.lastPathComponent) beside the image lists it.")
        case .unknownImage(let image):
            String(localized: "OSMates has no image named “\(image)”.")
        case .noPassword(let machine):
            String(localized: "Your Keychain has no password for \(machine).")
        case .guestNotSignedIn(nil, _):
            String(localized: "Nobody is signed in at the machine’s screen.")
        case .guestScreenLocked(let user):
            String(localized: "\(user)’s screen in the machine is locked.")
        case .sshHostKeyChanged(let name):
            String(
                localized:
                    "\(name) reports a host key other than the one OSMates pinned at its first connection, so ssh refuses it. Use the new key only if the guest made new keys, as a revert to an older snapshot can."
            )
        default:
            String(describing: error)
        }
    }

    static func display(_ display: DisplaySpec?) -> String {
        guard let display else { return String(localized: "None (headless)") }
        let width = display.width.formatted(.number.grouping(.never))
        let height = display.height.formatted(.number.grouping(.never))
        return display.scale > 1
            ? String(localized: "\(width) × \(height) at \(display.scale * 100)%")
            : String(localized: "\(width) × \(height)")
    }
}
