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

    // A desktop is a window, whatever its system (ADR-0136).
    static func symbol(_ template: MachineTemplate) -> String {
        template.isDesktop ? "macwindow" : symbol(template.system)
    }

    // An import is of any system until its survey (ADR-0147).
    static func symbol(_ choice: MachineCreatorModel.Choice) -> String {
        choice.isImport ? symbol(nil as GuestOperatingSystem?) : symbol(choice.template)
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
        case .waitingToStart: String(localized: "Waiting to Start")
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
        case .waitingForMacOS: return String(localized: "Waiting for a macOS machine to stop")
        case .installing:
            return system == .windows ? String(localized: "Installing Windows") : String(localized: "Installing macOS")
        case .installingDesktop:
            return progress.fraction.map { String(localized: "Installing the desktop, \(Int(($0 * 100).rounded()))%") }
                ?? String(localized: "Installing the desktop")
        case .startingMacOS: return String(localized: "Starting macOS for the first time")
        case .installingGuestAgent: return String(localized: "Installing the guest agent")
        case .readingMachine: return String(localized: "Reading the machine")
        case .converting: return String(localized: "Converting the disk, \(amount)")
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
        case .failed(let explanation):
            explanation.description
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
            String(localized: "Use letters, digits, spaces and US punctuation: OSMates types the password to sign in.")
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
        case .machineRequired:
            String(localized: "Choose the machine's folder, or one of its disk files.")
        case .identityRequired:
            String(localized: "Paste the system UUID Prepare for OSMates printed, or give it a new identity.")
        case .identityNotForTemplate:
            String(localized: "Only a machine from another app takes an identity.")
        case .systemUUIDNotUsable:
            String(localized: "Paste a UUID such as B6D43842-9000-753E-9406-B310EAFA2B1E.")
        case .identityNotForSystem:
            String(localized: "A system UUID is Windows'; this machine keeps its identity or takes a new one.")
        case .otherDisksNotForTemplate:
            String(localized: "Only a machine from another app brings other disks.")
        case .notForImport:
            String(localized: "A machine from another app keeps its own system, account and disks.")
        case .unsuitableMedia(let reason):
            reason.explanation(file: String(localized: "This file"), creation: nil).text.description
        case .editionNotOnMedia(let available):
            String(localized: "This ISO installs \(available.formatted(.list(type: .and))).")
        case .productKeyRequired:
            String(localized: "Enter the product key you have for this edition.")
        case .productKeyMalformed:
            String(localized: "Use five groups of five letters or digits, separated by hyphens.")
        case .productKeyForUpgrade:
            String(localized: "Enter a key for this edition in Settings > System > Activation once Windows runs.")
        case .languageNotOnMedia(let available):
            String(localized: "This ISO holds \(available.formatted(.list(type: .and))).")
        case .unknownRegion:
            String(localized: "Windows has no such region format.")
        case .unknownKeyboard:
            String(localized: "Windows has no such keyboard.")
        case .tooManyKeyboards(let maximum):
            String(localized: "Choose at most \(maximum) keyboards.")
        case .unknownTimeZone:
            String(localized: "Windows has no such time zone.")
        case .windowsChoicesNotForSystem:
            String(localized: "These settings are for Windows machines.")
        case .unknownLanguage(let tag) where tag.isEmpty:
            String(localized: "Choose at least one language.")
        case .unknownLanguage:
            String(localized: "macOS has no such language.")
        case .tooManyLanguages(let maximum):
            String(localized: "Choose at most \(maximum) languages.")
        case .unknownMacRegion:
            String(localized: "macOS has no such region.")
        case .unknownMacTimeZone:
            String(localized: "macOS has no such time zone.")
        case .unknownMacKeyboard(_, .notInstalled):
            String(localized: "This Mac has no such keyboard layout of Apple's.")
        case .unknownMacKeyboard(_, .inputMethod):
            String(localized: "Choose a keyboard layout; add input methods in the machine's System Settings.")
        case .unknownMacKeyboard(_, .otherVendor):
            String(localized: "Choose one of Apple's keyboard layouts, which a new machine has.")
        case .keyboardsNeedLatin(let maximum):
            String(localized: "Choose at most \(maximum) layouts, or one that types Latin letters, as ABC joins them.")
        case .oneDisplayLanguage:
            String(localized: "Windows installs one display language.")
        case .localeNotForSystem:
            String(localized: "These settings are for macOS and Windows machines.")
        case .localeNeedsSetUp:
            String(localized: "An IPSW older than macOS 27 asks for these in Setup Assistant.")
        case .memoryLeavesTheMacLittle(let left):
            String(localized: "This leaves the Mac \(size(left)) while the machine runs; it may become slow.")
        case .diskLargerThanFreeSpace(let available):
            String(localized: "The disk can grow past the \(bytes(available)) free on the volume.")
        case .diskSmallerThanImage(let size):
            String(localized: "The image's disk is \(self.size(size)), so the machine's disk takes that size.")
        }
    }

    // What osmatesd read of a Windows ISO: its build, Arm64, the editions OSMates names and its languages (ADR-0115).
    static func windowsMedia(_ media: WindowsMedia, size: UInt64) -> String {
        let editions = WindowsEdition.choices(in: media).filter { !$0.isUpgrade }.map(\.name)
        let languages = media.languages.map { Locale.current.localizedString(forIdentifier: $0) ?? $0 }
        return String(
            localized:
                "Build \(media.version ?? ""), Arm64: \(editions.formatted(.list(type: .and))); \(languages.formatted(.list(type: .and))). \(bytes(size)), copied first."
        )
    }

    static func language(_ tag: String) -> String {
        Locale.current.localizedString(forIdentifier: tag) ?? tag
    }

    static func region(_ tag: String) -> String {
        guard let name = Locale.current.localizedString(forIdentifier: tag), name != tag else { return tag }
        return "\(name) (\(tag))"
    }

    // A region by its ISO 3166 code, as a macOS machine takes it.
    static func regionName(_ code: String) -> String {
        Locale.current.localizedString(forRegionCode: code) ?? code
    }

    static func byName(_ values: [String], _ name: (String) -> String) -> [String] {
        values.map { (value: $0, name: name($0)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map(\.value)
    }

    // The first item of each pop-up of a macOS machine's form, naming what the Mac has (ADR-0125).
    static func thisMacsLanguages(_ tags: [String]) -> String {
        guard !tags.isEmpty else { return String(localized: "This Mac's Languages") }
        return String(localized: "This Mac's Languages (\(tags.map(language).formatted(.list(type: .and))))")
    }

    static func thisMacsRegion(_ code: String?) -> String {
        guard let code else { return String(localized: "This Mac's Region") }
        return String(localized: "This Mac's Region (\(regionName(code)))")
    }

    static func thisMacsTimeZone(_ zone: String?) -> String {
        guard let zone else { return String(localized: "This Mac's Time Zone") }
        return String(localized: "This Mac's Time Zone (\(zone))")
    }

    static func thisMacsLayouts(_ layouts: [HostKeyboardLayout]) -> String {
        guard !layouts.isEmpty else { return String(localized: "This Mac's Layouts") }
        return String(
            localized: "This Mac's Layouts (\(layouts.map { $0.name ?? $0.id }.formatted(.list(type: .and))))")
    }

    // What a macOS guest lacked, which its set-up left as provisioning set it (ADR-0125).
    static func notSet(_ notSet: MacOSLocale.NotSet, names: [String: String]) -> String {
        var parts: [String] = []
        if let zone = notSet.timeZone {
            parts.append(String(localized: "time zone \(zone)"))
        }
        if let code = notSet.systemLanguage {
            parts.append(String(localized: "login window language \(language(code))"))
        }
        parts += notSet.keyboardLayouts.map { String(localized: "keyboard \(names[$0] ?? $0)") }
        return String(localized: "The guest lacked \(parts.formatted(.list(type: .and))), so its set-up left them.")
    }

    static func keyboards(_ keyboards: [WindowsKeyboard]) -> String {
        keyboards.map(\.name).formatted(.list(type: .and))
    }

    // What an edition the ISO reaches only by an upgrade does, and where its key goes.
    static func edition(_ choice: WindowsEditionChoice) -> String {
        if choice.isUpgrade {
            return String(localized: "\(choice.name), from Pro")
        }
        if choice.needsProductKey {
            return String(localized: "\(choice.name), with your product key")
        }
        return choice.name
    }

    static func regionReason(_ source: WindowsSetup.RegionSource?) -> String? {
        switch source {
        case .macLocale?: String(localized: "This Mac's region format.")
        case .macRegion?:
            String(
                localized:
                    "Windows has no format for this Mac's language in its region, so it takes the region's own language."
            )
        case .displayLanguage?:
            String(localized: "The display language's region, as this Mac's region has no format in Windows.")
        case .chosen?, nil: nil
        }
    }

    static func timeZoneReason(_ source: WindowsSetup.TimeZoneSource?) -> String? {
        source == .unmapped
            ? String(localized: "Windows has no time zone that matches this Mac's, so it takes UTC.") : nil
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

    static func display(_ display: DisplaySpec?) -> String {
        guard let display else { return String(localized: "None (headless)") }
        let width = display.width.formatted(.number.grouping(.never))
        let height = display.height.formatted(.number.grouping(.never))
        return display.scale > 1
            ? String(localized: "\(width) × \(height) at \(display.scale * 100)%")
            : String(localized: "\(width) × \(height)")
    }
}
