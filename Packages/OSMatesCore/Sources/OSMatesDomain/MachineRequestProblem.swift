import Foundation

// Something wrong with a request for a new machine, with the field it is about. An error keeps the machine from
// being made; a warning does not (ADR-0047).
public struct MachineRequestProblem: Codable, Hashable, Sendable, CustomStringConvertible {
    public enum Field: String, Codable, Hashable, Sendable, CaseIterable {
        case name, hostName, user, password, passwordConfirmation, cpuCount, memorySize, diskSize, display,
            installationFile
        case image, userData
        // A Windows machine's edition and key (ADR-0115), and the languages, region, keyboards and time zone of a
        // Windows, macOS or Linux machine (ADR-0125, ADR-0165).
        case edition, productKey, language, region, keyboard, timeZone
        // An imported machine's identity and whether its other disks come along (ADR-0117, ADR-0147).
        case identity, otherDisks
        // A Linux machine's Secure Boot (ADR-0167).
        case secureBoot
        // The template for Xcode work's Xcode and its license (ADR-0179).
        case xcode
        case engine
        // The folders a new machine shares (ADR-0201).
        case shares
        // The start once the machine is ready (ADR-0233).
        case start
    }

    // Why a macOS machine cannot take a keyboard layout (ADR-0125).
    public enum MacKeyboardRefusal: String, Codable, Hashable, Sendable {
        // Not among the Apple layouts this Mac has installed.
        case notInstalled
        // An input method or input mode, which the person adds in System Settings.
        case inputMethod
        // Another vendor's, which a new guest lacks.
        case otherVendor
    }

    public enum Severity: String, Codable, Hashable, Sendable {
        case error, warning
    }

    public enum Reason: Error, Codable, Hashable, Sendable {
        // A name's shape and its place among the library's names, in either form (ADR-0235).
        case name(MachineName.Problem)
        case nameTaken(String)
        case nameTakenByCreation(String)
        case hostNameNotALabel
        case windowsHostNameTooLong(maximum: Int)
        case windowsHostNameAllDigits
        case invalidUser
        case rootUser
        case passwordRequired
        case passwordTooShort(minimum: Int)
        case passwordNotTypeable
        // The worker hands the password to sudo as one line (ADR-0080).
        case passwordHasLineBreak
        // The creator's check of the password typed twice.
        case passwordsDiffer
        // A Linux password, which nobody types at a login prompt with a control character in it, and whose hash
        // covers at most this many bytes of UTF-8 (ADR-0215).
        case passwordHasControlCharacter
        case passwordTooLong(maximum: Int)
        case tooFewCPUs(minimum: Int)
        case tooManyCPUs(maximum: Int)
        case tooLittleMemory(minimum: UInt64)
        case tooMuchMemory(maximum: UInt64)
        case memoryNotInMebibytes
        case diskTooSmall(minimum: UInt64)
        case diskTooLarge(maximum: UInt64)
        case diskNotInBlocks
        case display(DisplayError)
        case installationFileRequired
        // Linux from an ISO (ADR-0204).
        case discRequired
        case discNotForTemplate
        // A Linux machine from a disk image (ADR-0090).
        case imageRequired
        case imageNotHTTPS
        case imageURLHasCredentials
        case imageURLNotForTemplate
        // Nil until osmatesd looked for a checksum file beside the image.
        case checksumRequired(offered: URL?)
        case checksumInvalid
        case userDataTooLarge(maximum: UInt64)
        case userDataNotText
        case userDataUnknownType
        case userDataCompression(String)
        case userDataNotForSystem
        // A Windows ISO and the choices it allows (ADR-0115).
        case unsuitableMedia(WindowsMediaProblem)
        case editionNotOnMedia(available: [String])
        case productKeyRequired
        case productKeyMalformed
        case productKeyForUpgrade
        case languageNotOnMedia(available: [String])
        case unknownRegion
        case unknownKeyboard(String)
        case tooManyKeyboards(maximum: Int)
        case unknownTimeZone
        case windowsChoicesNotForSystem
        // Secure Boot is set on Linux machines from an image or a catalog's disk, and on only for a signed loader, which
        // the creator knows of a handed image it read (ADR-0167).
        case secureBootNotForSystem
        case secureBootNeedsSignedLoader
        // A macOS machine's languages, region, keyboards and time zone (ADR-0125).
        case unknownLanguage(String)
        case tooManyLanguages(maximum: Int)
        case unknownMacRegion(String)
        case unknownMacTimeZone(String)
        case unknownMacKeyboard(String, MacKeyboardRefusal)
        // None of the layouts types Latin letters, and ABC joins them within the most a machine takes.
        case keyboardsNeedLatin(maximum: Int)
        // Windows installs one display language.
        case oneDisplayLanguage
        // A Linux machine's locale, region, time zone and keyboards (ADR-0165): glibc's locale named, and the regions
        // glibc has one of its language in.
        case oneLinuxLanguage
        case unknownLinuxLocale(String, regions: [String])
        // The image holds the locales of these languages alone, and cloud-init generates no others.
        case linuxLanguageNotInImage(String, languages: [String])
        case unknownLinuxRegion(String)
        case unknownLinuxTimeZone(String)
        case unknownLinuxKeyboard(String)
        // None of the layouts types ASCII, and US joins them within the most a machine takes.
        case linuxKeyboardsNeedUS(maximum: Int)
        // A machine whose system is not set up by OSMates, or an agent's template; a macOS machine OSMates does not set
        // up asks in Setup Assistant (ADR-0125, ADR-0221).
        case localeNotForSystem
        case localeNeedsSetUp
        // A Windows machine from another app (ADR-0117).
        case machineRequired
        case identityRequired
        case identityNotForTemplate
        case systemUUIDNotUsable
        case identityNotForSystem
        case otherDisksNotForTemplate
        case notForImport
        // The template for Xcode work copies the Mac's Xcode, as Apple signed it, once the person agrees to its
        // license (ADR-0179).
        case xcodeNotForTemplate
        case xcodeLicenseNotAgreed
        case xcodeNotAnApp(String)
        case xcodeMissing(String)
        case xcodeNotApple(String)
        case xcodeNeedsSetUp
        case engineNotForTemplate(VirtualMachineEngineKind)
        case engineLacks(MachineCapability)
        // What this Mac's macOS lacks (ADR-0221), on Apple Virtualization where the image's other engine, the OSMates
        // engine, has it (ADR-0223).
        case needsMacOS(MacOSFeature)
        case needsMacOSOnThisEngine(MacOSFeature)
        // A share's name, folder or count, as SharedFolder checks them; and the creator's check of a suggested share
        // whose folder the person has not chosen.
        case shareRefused(String)
        case shareNeedsFolder(String)
        // A creation that ends as a template, which no start runs (ADR-0233).
        case startNotForTemplate
        // Warnings.
        case memoryLeavesTheMacLittle(left: UInt64)
        case diskLargerThanFreeSpace(available: UInt64)
        case diskSmallerThanImage(size: UInt64)
    }

    public var field: Field
    public var reason: Reason

    public init(_ field: Field, _ reason: Reason) {
        self.field = field
        self.reason = reason
    }

    public var severity: Severity {
        switch reason {
        case .memoryLeavesTheMacLittle, .diskLargerThanFreeSpace, .diskSmallerThanImage: .warning
        default: .error
        }
    }

    public var description: String {
        switch reason {
        case .name(let problem):
            problem.description
        case .nameTaken(let name):
            "Another machine is named \"\(name)\"."
        case .nameTakenByCreation(let name):
            "A machine being created is named \"\(name)\"."
        case .hostNameNotALabel:
            "A host name has 1 to 63 lowercase letters, digits and hyphens, and doesn't start or end with a hyphen."
        case .windowsHostNameTooLong(let maximum):
            "A Windows machine's host name has at most \(maximum) characters."
        case .windowsHostNameAllDigits:
            "A Windows machine's host name needs a letter or a hyphen."
        case .invalidUser:
            "An account name starts with a lowercase letter or underscore, then has up to 31 lowercase letters, "
                + "digits, underscores and hyphens."
        case .rootUser:
            "The account cannot be root."
        case .passwordRequired:
            "A Windows machine, a Linux desktop, or a macOS machine that OSMates sets up needs a password for its "
                + "account."
        case .passwordTooShort(let minimum):
            "The password needs at least \(minimum) characters."
        case .passwordNotTypeable:
            "The password can have only letters, digits, spaces and the punctuation of a US keyboard, which every "
                + "Windows keyboard OSMates installs types to sign in."
        case .passwordHasLineBreak:
            "The password cannot have a line break."
        case .passwordsDiffer:
            "The passwords differ."
        case .passwordHasControlCharacter:
            "The password cannot have a control character, such as a tab or a line break."
        case .passwordTooLong(let maximum):
            "The password has at most \(maximum) bytes in UTF-8."
        case .tooFewCPUs(let minimum):
            "The machine needs at least \(minimum) CPUs."
        case .tooManyCPUs(let maximum):
            "This Mac gives a machine at most \(maximum) CPUs."
        case .tooLittleMemory(let minimum):
            "The machine needs at least \(DiskGrowth.spoken(minimum)) of memory."
        case .tooMuchMemory(let maximum):
            "This Mac gives a machine at most \(DiskGrowth.spoken(maximum)) of memory."
        case .memoryNotInMebibytes:
            "The memory is a whole number of MiB."
        case .diskTooSmall(let minimum):
            "The disk needs at least \(DiskGrowth.spoken(minimum))."
        case .diskTooLarge(let maximum):
            "A new machine's disk has at most \(DiskGrowth.spoken(maximum))."
        case .diskNotInBlocks:
            "The disk's size is a whole number of 512-byte blocks."
        case .display(let error):
            error.description
        case .installationFileRequired:
            "Choose the ISO image of Windows 11 for Arm from Microsoft."
        case .discRequired:
            "Choose the arm64 ISO image to install Linux from."
        case .discNotForTemplate:
            "Only Linux from an ISO starts with a disc in its drive; any machine's drive takes one once it is made."
        case .imageRequired:
            "Give one disk image: an arm64 disk image file, or its https URL."
        case .imageNotHTTPS:
            "The image's URL is an https URL."
        case .imageURLHasCredentials:
            "The image's URL cannot hold a user name or password."
        case .imageURLNotForTemplate:
            "A URL and a checksum go with a Linux machine from a disk image's URL."
        case .checksumRequired(let offered?):
            "A download needs a checksum: OSMates found \(ImageURL.shown(offered)) beside the image, which lists it. "
                + "Check that it is the vendor's and give it as the image's checksum."
        case .checksumRequired(nil):
            "A download needs a checksum: sha256:<hex>, sha512:<hex>, or the https URL of the vendor's checksum file."
        case .checksumInvalid:
            "A checksum is sha256:<hex>, sha512:<hex>, a 64- or 128-digit hex digest, or the https URL of a checksum "
                + "file; MD5 and SHA-1 are not taken."
        case .userDataTooLarge(let maximum):
            "User-data has at most \(DiskGrowth.spoken(maximum))."
        case .userDataNotText:
            "User-data is UTF-8 text."
        case .userDataUnknownType:
            "cloud-init would ignore this user-data: it is no MIME document, and it starts with none of #cloud-config, "
                + "#!, #include, #cloud-boothook, ## template: jinja and the other types cloud-init reads."
        case .userDataCompression(let reason):
            "The gzip file cannot be read: \(reason)."
        case .userDataNotForSystem:
            "User-data is for Linux machines."
        case .unsuitableMedia(let problem):
            problem.explanation(file: "The file", creation: nil).problem.description
        case .editionNotOnMedia(let available):
            "The ISO installs \(available.joined(separator: ", ")), not that edition."
        case .productKeyRequired:
            "Microsoft publishes no setup key for this edition: enter the product key you have for it."
        case .productKeyMalformed:
            "A product key has five groups of five letters or digits, separated by hyphens."
        case .productKeyForUpgrade:
            "This edition installs Pro and upgrades at the first sign-in with Microsoft's setup key; enter your "
                + "product key in Settings > System > Activation once Windows runs."
        case .languageNotOnMedia(let available):
            "The ISO holds \(available.joined(separator: ", ")); another display language needs Microsoft's ISO in "
                + "that language."
        case .unknownRegion:
            "Windows has no such region format; give a tag such as en-US or de-DE."
        case .unknownKeyboard(let entry) where entry.isEmpty:
            "Give at least one keyboard."
        case .unknownKeyboard(let entry):
            "Windows has no keyboard \(entry): give a keyboard identifier such as 0000040C, a pair such as "
                + "0409:0000040C, or a language tag such as fr-FR."
        case .tooManyKeyboards(let maximum):
            "A machine gets at most \(maximum) keyboards."
        case .unknownTimeZone:
            "Windows has no such time zone; give a Windows time zone such as W. Europe Standard Time, or an IANA "
                + "zone such as Europe/Berlin."
        case .windowsChoicesNotForSystem:
            "Edition and product key are for Windows machines."
        case .secureBootNotForSystem:
            "Secure Boot is set at creation on Linux machines made from a disk image on Apple Virtualization. A "
                + "Windows machine always has it on, a Mac checks its own startup, an installer's or another app's "
                + "machine starts with the firmware's own store, and the OSMates engine has none for Linux."
        case .engineNotForTemplate(let engine):
            "This image does not run on \(engine.spoken). A Linux machine OSMates sets up from a cloud image, a "
                + "desktop and Linux from an ISO run on either engine."
        case .engineLacks(let capability):
            "The OSMates engine has no \(capability.spoken) for Linux; leave it out or use Apple Virtualization."
        case .needsMacOS(let feature):
            HostMacOS.unavailable(feature)
        case .needsMacOSOnThisEngine(let feature):
            "\(HostMacOS.unavailable(feature)) The OSMates engine has it."
        case .shareRefused(let reason):
            reason
        case .shareNeedsFolder(let name):
            "Choose a folder for the share \"\(name)\", or remove it."
        case .secureBootNeedsSignedLoader:
            SecureBootError.unsignedLoader(nil).description
        case .unknownLanguage(let tag) where tag.isEmpty:
            "Give at least one language."
        case .unknownLanguage(let tag):
            "\(tag) is no language tag macOS takes: give BCP 47 tags such as en-GB, fr or zh-Hans, comma-separated."
        case .oneDisplayLanguage:
            "Windows installs one display language."
        case .tooManyLanguages(let maximum):
            "A macOS machine takes at most \(maximum) languages."
        case .unknownMacRegion(let region):
            "macOS has no region \(region): give a code such as GB, US or 150, or a locale such as en_GB."
        case .unknownMacTimeZone(let zone):
            "macOS has no time zone \(zone): give an IANA zone such as Europe/London."
        case .unknownMacKeyboard(let entry, _) where entry.isEmpty:
            "Give at least one keyboard layout."
        case .unknownMacKeyboard(let entry, .notInstalled):
            "macOS has no keyboard layout \(entry): give one of Apple's, such as ABC, US, British or "
                + "com.apple.keylayout.French."
        case .unknownMacKeyboard(let entry, .inputMethod):
            "\(entry) is an input method, which you add in the machine's System Settings once it runs: give a keyboard "
                + "layout of Apple's, such as ABC."
        case .unknownMacKeyboard(let entry, .otherVendor):
            "\(entry) is not one of Apple's layouts, which a new machine has: give one such as ABC or "
                + "com.apple.keylayout.French."
        case .keyboardsNeedLatin(let maximum):
            "None of these layouts types Latin letters, so ABC joins them: give at most \(maximum), or one that types "
                + "Latin letters."
        case .oneLinuxLanguage:
            "A Linux machine takes one language."
        case .unknownLinuxLocale(let locale, let regions) where regions.isEmpty:
            "glibc has no locale for \(locale): give a language such as en, de or pt-BR."
        case .unknownLinuxLocale(let locale, let regions):
            "glibc has no locale \(locale): its language goes with \(regions.joined(separator: ", "))."
        case .linuxLanguageNotInImage(let language, let languages):
            "The image has locales of \(languages.joined(separator: ", ")) only: give one of those, or leave the "
                + "language out and install the language pack for \(language) in the guest."
        case .unknownLinuxRegion(let region):
            "There is no region \(region): give a code such as GB, US or DE, or a locale such as en_GB."
        case .unknownLinuxTimeZone(let zone):
            "There is no time zone \(zone): give an IANA zone such as Europe/London."
        case .unknownLinuxKeyboard(let entry) where entry.isEmpty:
            "Give at least one layout, such as us or fr."
        case .unknownLinuxKeyboard(let entry):
            "OSMates sets no layout \(entry) on Linux: give an xkeyboard-config layout such as fr, de or us(dvorak), "
                + "or one of Apple's, such as com.apple.keylayout.French."
        case .linuxKeyboardsNeedUS(let maximum):
            "None of these layouts types ASCII, so US joins them: give at most \(maximum), or one that types ASCII."
        case .localeNotForSystem:
            "Language, region, keyboard and time zone are for macOS, Windows and Linux machines that OSMates sets up "
                + "from an image."
        case .localeNeedsSetUp:
            "A macOS machine asks for the language, region, keyboard and time zone in Setup Assistant when its IPSW or "
                + "this Mac is older than macOS 27."
        case .machineRequired:
            "Choose another app's machine folder, or its disk file."
        case .identityRequired:
            "An imported machine keeps its system UUID, takes the one you paste, or gets a new identity."
        case .identityNotForTemplate:
            "Only a machine from another app takes an identity."
        case .startNotForTemplate:
            "This creation ends as a template, which doesn’t start: its clones do."
        case .systemUUIDNotUsable:
            "A system UUID of all zeros or all ones is none."
        case .identityNotForSystem:
            "A system UUID is Windows': a Linux or macOS machine keeps its identity or takes a new one."
        case .otherDisksNotForTemplate:
            "Only a machine from another app brings other disks."
        case .notForImport:
            "A machine from another app keeps its own system, account and disks: it takes no keys, user-data, image, "
                + "checksum, edition, product key, language, region, keyboard or time zone, and Windows no account "
                + "name."
        case .xcodeNotForTemplate:
            "Only \(MachineTemplate.macOSXcodeID) copies Xcode into its machine."
        case .xcodeLicenseNotAgreed:
            "\(MachineTemplate.macOSXcodeID) runs Xcode's first launch in its machine, which agrees to Xcode's license, "
                + "the Xcode and Apple SDKs Agreement: read it in Xcode on this Mac, then agree to it in the request."
        case .xcodeNotAnApp(let path):
            "\(path) is no app: give the path of Xcode's app on this Mac, such as /Applications/Xcode.app."
        case .xcodeMissing(let path):
            "There is no Xcode at \(path): install it from the App Store or developer.apple.com, or give the path of "
                + "another."
        case .xcodeNotApple(let path):
            "\(path) is not Xcode as Apple signed it, and only Apple's Xcode is copied whole into a machine."
        case .xcodeNeedsSetUp:
            "\(MachineTemplate.macOSXcodeID) needs an IPSW of macOS 27 or later, whose first boot makes the account and "
                + "installs the guest agent that sets Xcode up."
        case .memoryLeavesTheMacLittle(let left):
            "This leaves the Mac \(DiskGrowth.spoken(left)) of memory while the machine runs; it may become slow."
        case .diskLargerThanFreeSpace(let available):
            "The disk can grow larger than the \(DiskGrowth.spoken(available)) free on the volume."
        case .diskSmallerThanImage(let size):
            "The image's disk is \(DiskGrowth.spoken(size)), so the machine's disk takes that size."
        }
    }
}

extension MachineRequest {
    // Every problem with the request for its template on this Mac. `restoreImage` raises macOS's minimums to what an
    // IPSW asks; `freeSpace` is the library volume's, for a warning about the disk; `taken` holds the names of the
    // machines and creations there are; `imageSize` is a disk image's, once it is known.
    // `media` is what osmatesd read of a Windows ISO (ADR-0115). `keyboardLayouts` are the Mac's installed layouts,
    // without which a macOS machine's layouts are checked by their shape (ADR-0125).
    public func problems(
        template: MachineTemplate, host: HostCapacity, media: WindowsMediaReading? = nil,
        restoreImage: RestoreImage? = nil, freeSpace: UInt64? = nil,
        taken: MachineNameIndex = MachineNameIndex(), imageSize: UInt64? = nil,
        keyboardLayouts: [HostKeyboardLayout]? = nil
    ) -> [MachineRequestProblem] {
        var problems: [MachineRequestProblem] = []
        if let engine, !template.engines.contains(engine) {
            problems.append(MachineRequestProblem(.engine, .engineNotForTemplate(engine)))
        }
        let template = self.template(from: template)
        if acceleratedGraphics == true, template.system == .linux {
            if !template.engine.has(.acceleratedGraphics, for: template.system) {
                problems.append(MachineRequestProblem(.engine, .engineLacks(.acceleratedGraphics)))
            } else if let feature = MachineCapability.acceleratedGraphics.macOSFeature(
                engine: template.engine, system: template.system), !host.macOS.has(feature)
            {
                let otherEngineHasIt = template.engines.contains {
                    $0 != template.engine && host.offers(.acceleratedGraphics, engine: $0, system: template.system)
                }
                problems.append(
                    MachineRequestProblem(
                        .engine, otherEngineHasIt ? .needsMacOSOnThisEngine(feature) : .needsMacOS(feature)))
            }
        }
        problems += Self.nameProblems(
            names: MachineNames(name: name, hostName: hostName ?? derivedHostName(template: template)),
            hostNameGiven: hostName != nil, template: template, taken: taken)
        // An imported Linux or macOS account is the one it has, by POSIX's portable rule (ADR-0147 point 3).
        if let user, !(template.source == .otherApp && template.system == .windows) {
            let valid =
                template.source == .otherApp
                ? PosixAccountName.isValid(user) : (try? GuestUserName.validate(user)) != nil
            if !valid {
                problems.append(MachineRequestProblem(.user, .invalidUser))
            } else if user == "root", template.system != .linux {
                problems.append(MachineRequestProblem(.user, .rootUser))
            }
        }
        problems += passwordProblems(template: template, restoreImage: restoreImage, host: host.macOS)

        // The rule every later clone, start and change checks (ADR-0079).
        let limits = ResourceLimits(of: template, restoreImage: restoreImage, host: host)
        if cpuCount < limits.cpuCounts.lowerBound {
            problems.append(MachineRequestProblem(.cpuCount, .tooFewCPUs(minimum: limits.cpuCounts.lowerBound)))
        } else if cpuCount > limits.cpuCounts.upperBound {
            problems.append(MachineRequestProblem(.cpuCount, .tooManyCPUs(maximum: limits.cpuCounts.upperBound)))
        }
        if memorySize % ResourceLimits.mebibyte != 0 {
            problems.append(MachineRequestProblem(.memorySize, .memoryNotInMebibytes))
        } else if memorySize < limits.memorySizes.lowerBound {
            problems.append(
                MachineRequestProblem(.memorySize, .tooLittleMemory(minimum: limits.memorySizes.lowerBound)))
        } else if memorySize > limits.memorySizes.upperBound {
            problems.append(MachineRequestProblem(.memorySize, .tooMuchMemory(maximum: limits.memorySizes.upperBound)))
        } else if host.memorySize < memorySize + HostCapacity.memoryKeptForTheMac {
            problems.append(
                MachineRequestProblem(
                    .memorySize, .memoryLeavesTheMacLittle(left: host.memorySize - min(memorySize, host.memorySize))))
        }
        // An imported machine's disk is its source's.
        if template.source != .otherApp {
            if diskSize < template.minimums.diskSize {
                problems.append(MachineRequestProblem(.diskSize, .diskTooSmall(minimum: template.minimums.diskSize)))
            } else if diskSize > MachineConfiguration.maximumDiskSize {
                problems.append(
                    MachineRequestProblem(.diskSize, .diskTooLarge(maximum: MachineConfiguration.maximumDiskSize)))
            } else if diskSize % 512 != 0 {
                problems.append(MachineRequestProblem(.diskSize, .diskNotInBlocks))
            } else if let freeSpace, diskSize > freeSpace {
                problems.append(MachineRequestProblem(.diskSize, .diskLargerThanFreeSpace(available: freeSpace)))
            }
        }
        if let display {
            do {
                try display.validate(engine: template.engine, system: template.system)
            } catch let error as DisplayError {
                problems.append(MachineRequestProblem(.display, .display(error)))
            } catch {}
        }
        if template.needsInstallationFile, installationFileName == nil {
            problems.append(MachineRequestProblem(.installationFile, .installationFileRequired))
        }
        if template.needsDisc != (disc != nil) {
            problems.append(
                MachineRequestProblem(.installationFile, template.needsDisc ? .discRequired : .discNotForTemplate))
        }
        problems += importProblems(template: template)
        if let shares {
            do {
                try SharedFolder.validate(shares)
            } catch let error as SharedFolderError {
                problems.append(MachineRequestProblem(.shares, .shareRefused(error.description)))
            } catch {}
        }
        if start != nil, template.becomesTemplate {
            problems.append(MachineRequestProblem(.start, .startNotForTemplate))
        }
        if secureBoot != nil, !template.takesSecureBoot {
            problems.append(MachineRequestProblem(.secureBoot, .secureBootNotForSystem))
        } else if secureBoot == true, !host.offers(.secureBoot, engine: template.engine, system: template.system) {
            problems.append(MachineRequestProblem(.secureBoot, .needsMacOS(.linuxSecureBootOnVirtualization)))
        }
        guard template.source != .otherApp else { return problems }
        problems += imageProblems(template: template)
        problems += windowsProblems(template: template, media: media)
        problems += localeProblems(
            template: template, restoreImage: restoreImage, keyboardLayouts: keyboardLayouts, host: host.macOS)
        if userData != nil, !template.takesUserData {
            problems.append(MachineRequestProblem(.userData, .userDataNotForSystem))
        }
        problems += xcodeProblems(template: template)
        if template.setsUpXcode {
            if !host.macOS.has(.macGuestProvisioning) {
                problems.append(MachineRequestProblem(.xcode, .needsMacOS(.macGuestProvisioning)))
            } else if restoreImage?.providesAccount(on: host.macOS) == false {
                problems.append(MachineRequestProblem(.installationFile, .xcodeNeedsSetUp))
            }
        }
        if let imageSize, imageSize > diskSize {
            problems.append(
                MachineRequestProblem(
                    .diskSize, .diskSmallerThanImage(size: MachineRequest.diskSize(forImage: imageSize))))
        }
        return problems
    }

    private func windowsProblems(template: MachineTemplate, media: WindowsMediaReading?) -> [MachineRequestProblem] {
        guard template.system == .windows else {
            return windows != nil || productKey != nil
                ? [MachineRequestProblem(.edition, .windowsChoicesNotForSystem)] : []
        }
        switch media {
        case nil:
            return []
        case .unsuitable(let problem)?:
            return [MachineRequestProblem(.installationFile, .unsuitableMedia(problem))]
        case .media(let media)?:
            // Only the edition, key and language depend on the media here; the host's defaults never fail.
            do {
                _ = try WindowsSetup.resolve(
                    windows ?? WindowsChoices(), locale: locale ?? LocaleChoices(), productKey: productKey,
                    media: media, host: .anywhere, forAgent: creator != nil)
                return []
            } catch {
                return error.problems
            }
        }
    }

    // Windows checks its locale against the ISO; macOS against the Mac's layouts, where this Mac sets it up and a handed
    // IPSW is not known to be too old; Linux against glibc's locales and the layouts OSMates maps to, where cloud-init
    // sets the machine up. The Mac's own values fill only what the request leaves out (ADR-0125, ADR-0165).
    private func localeProblems(
        template: MachineTemplate, restoreImage: RestoreImage?, keyboardLayouts: [HostKeyboardLayout]?,
        host: HostMacOS
    ) -> [MachineRequestProblem] {
        guard let locale, !locale.isEmpty else { return [] }
        switch template.system {
        case .windows:
            return []
        case .freeBSD:
            return [MachineRequestProblem(.language, .localeNotForSystem)]
        case .linux:
            guard template.takesLocale else { return [MachineRequestProblem(.language, .localeNotForSystem)] }
            do {
                _ = try LinuxLocale.resolve(
                    locale, host: .anywhere, forAgent: creator != nil, languages: template.localeLanguages)
                return []
            } catch {
                return error.problems
            }
        case .macOS:
            if !host.has(.macGuestProvisioning) || restoreImage?.providesAccount(on: host) == false {
                return [MachineRequestProblem(.language, .localeNeedsSetUp)]
            }
            do {
                _ = try MacOSLocale.resolve(
                    locale, host: .anywhere, installed: keyboardLayouts, forAgent: creator != nil)
                return []
            } catch {
                return error.problems
            }
        }
    }

    // The path is checked by its shape here; osmatesd reads the app itself (ADR-0179).
    private func xcodeProblems(template: MachineTemplate) -> [MachineRequestProblem] {
        guard template.setsUpXcode else {
            return xcode == nil ? [] : [MachineRequestProblem(.xcode, .xcodeNotForTemplate)]
        }
        guard let xcode, xcode.agreesToLicense else { return [MachineRequestProblem(.xcode, .xcodeLicenseNotAgreed)] }
        let path = xcode.path
        guard xcode.app.isFileURL, SharedFolder.components(of: path)?.isEmpty == false, path.hasSuffix(".app") else {
            return [MachineRequestProblem(.xcode, .xcodeNotAnApp(path))]
        }
        return []
    }

    // A machine from another app takes its identity and nothing it brings itself; a Linux or macOS one names its
    // account (ADR-0117, ADR-0147).
    private func importProblems(template: MachineTemplate) -> [MachineRequestProblem] {
        guard template.source == .otherApp else {
            return (importIdentity == nil ? [] : [MachineRequestProblem(.identity, .identityNotForTemplate)])
                + (importOtherDisks == nil ? [] : [MachineRequestProblem(.otherDisks, .otherDisksNotForTemplate)])
        }
        var problems: [MachineRequestProblem] = []
        switch importIdentity {
        case nil:
            problems.append(MachineRequestProblem(.identity, .identityRequired))
        case .systemUUID? where template.system != .windows:
            problems.append(MachineRequestProblem(.identity, .identityNotForSystem))
        case .systemUUID(let uuid)? where !uuid.isUsableSystemUUID:
            problems.append(MachineRequestProblem(.identity, .systemUUIDNotUsable))
        default:
            break
        }
        if user != nil && template.system == .windows || !authorizedKeys.isEmpty {
            problems.append(MachineRequestProblem(.user, .notForImport))
        }
        if userData != nil {
            problems.append(MachineRequestProblem(.userData, .notForImport))
        }
        if imageURL != nil || checksum != nil {
            problems.append(MachineRequestProblem(.image, .notForImport))
        }
        if windows != nil || productKey != nil {
            problems.append(MachineRequestProblem(.edition, .notForImport))
        }
        if let locale, !locale.isEmpty {
            problems.append(MachineRequestProblem(.language, .notForImport))
        }
        return problems
    }

    // A disk image is a file or an https URL with its checksum (ADR-0090).
    private func imageProblems(template: MachineTemplate) -> [MachineRequestProblem] {
        guard template.source == .diskImage else {
            return imageURL != nil || checksum != nil ? [MachineRequestProblem(.image, .imageURLNotForTemplate)] : []
        }
        guard let imageURL else {
            if checksum != nil { return [MachineRequestProblem(.image, .imageURLNotForTemplate)] }
            return installationFileName == nil ? [MachineRequestProblem(.image, .imageRequired)] : []
        }
        guard installationFileName == nil else { return [MachineRequestProblem(.image, .imageRequired)] }
        do {
            try ImageURL.check(imageURL)
        } catch {
            return [MachineRequestProblem(.image, error)]
        }
        guard let checksum else { return [MachineRequestProblem(.image, .checksumRequired(offered: nil))] }
        return checksum.isWellFormed ? [] : [MachineRequestProblem(.image, .checksumInvalid)]
    }

    // A machine's disk is at least its image's size, in whole MiB.
    public static func diskSize(forImage size: UInt64) -> UInt64 {
        (size + DiskGrowth.unit - 1) / DiskGrowth.unit * DiskGrowth.unit
    }

    // Without a file, macOS is the newest this Mac runs, 27 or later; a handed IPSW is known once copied (ADR-0080).
    // A Mac older than macOS 27 sets up no macOS machine (ADR-0221).
    public func needsPassword(template: MachineTemplate, restoreImage: RestoreImage?, host: HostMacOS) -> Bool {
        guard template.system == .macOS else { return template.needsPassword }
        guard host.has(.macGuestProvisioning) else { return false }
        return restoreImage?.providesAccount(on: host) ?? (installationFileName == nil)
    }

    private func passwordProblems(template: MachineTemplate, restoreImage: RestoreImage?, host: HostMacOS)
        -> [MachineRequestProblem]
    {
        guard template.takesPassword else { return [] }
        guard let password, !password.isEmpty else {
            return needsPassword(template: template, restoreImage: restoreImage, host: host)
                ? [MachineRequestProblem(.password, .passwordRequired)] : []
        }
        // OSMates never types a Linux password: the guest takes its hash (ADR-0215).
        if template.system == .linux {
            if password.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
                return [MachineRequestProblem(.password, .passwordHasControlCharacter)]
            }
            if password.utf8.count > SHA512Crypt.maximumPasswordBytes {
                return [
                    MachineRequestProblem(.password, .passwordTooLong(maximum: SHA512Crypt.maximumPasswordBytes))
                ]
            }
            return []
        }
        if password.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) {
            return [MachineRequestProblem(.password, .passwordHasLineBreak)]
        }
        if !USKeyboardLayout.canType(password) {
            return [MachineRequestProblem(.password, .passwordNotTypeable)]
        }
        // macOS's Setup Assistant takes no shorter password (GuestProvisioning); an imported account has its own.
        if template.system == .macOS, template.source != .otherApp,
            password.count < GuestProvisioning.minimumPasswordLength
        {
            return [
                MachineRequestProblem(.password, .passwordTooShort(minimum: GuestProvisioning.minimumPasswordLength))
            ]
        }
        return []
    }
}

extension MachineRequest {
    // The host name osmatesd makes for a request that gives none: from its name, unnumbered (ADR-0235 point 5).
    public func derivedHostName(template: MachineTemplate) -> String {
        HostName.base(
            from: MachineName.normalized(name), system: template.system, windowsFromISO: template.namesWindowsPC)
    }

    // A name's shape, a host name's shape and its Windows limits, and their place among the names in use (ADR-0235).
    public static func nameProblems(
        names: MachineNames, hostNameGiven: Bool = true, template: MachineTemplate?, taken: MachineNameIndex,
        besides id: VirtualMachineID? = nil
    ) -> [MachineRequestProblem] {
        var problems: [MachineRequestProblem] = []
        let name = MachineName.normalized(names.name)
        if let problem = MachineName.problem(of: name) {
            problems.append(MachineRequestProblem(.name, .name(problem)))
        }
        // A host name made from a refused name is the name's problem alone.
        if hostNameGiven || problems.isEmpty {
            if !HostName.isValid(names.hostName) {
                problems.append(MachineRequestProblem(.hostName, .hostNameNotALabel))
            } else if template?.namesWindowsPC == true, let reason = HostName.windowsProblem(of: names.hostName) {
                problems.append(MachineRequestProblem(.hostName, reason))
            }
        }
        // osmatesd numbers a host name it makes past the ones in use.
        if problems.isEmpty,
            let problem = taken.problem(
                with: MachineNames(name: name, hostName: names.hostName), checkingHostName: hostNameGiven, besides: id)
        {
            problems.append(problem)
        }
        return problems
    }
}
