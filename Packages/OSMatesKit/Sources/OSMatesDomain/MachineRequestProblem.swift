import Foundation

// Something wrong with a request for a new machine, with the field it is about. An error keeps the machine from
// being made; a warning does not (ADR-0047).
public struct MachineRequestProblem: Codable, Hashable, Sendable, CustomStringConvertible {
    public enum Field: String, Codable, Hashable, Sendable, CaseIterable {
        case name, user, password, passwordConfirmation, cpuCount, memorySize, diskSize, display, installationFile
        case image, userData
        // A Windows machine's choices (ADR-0115).
        case edition, productKey, language, region, keyboard, timeZone
    }

    public enum Severity: String, Codable, Hashable, Sendable {
        case error, warning
    }

    public enum Reason: Error, Codable, Hashable, Sendable {
        case nameNotALabel
        case nameTaken
        case windowsNameTooLong(maximum: Int)
        case windowsNameAllDigits
        case invalidUser
        case rootUser
        case passwordRequired
        case passwordTooShort(minimum: Int)
        case passwordNotTypeable
        // The worker hands the password to sudo as one line (ADR-0080).
        case passwordHasLineBreak
        // The creator's check of the password typed twice.
        case passwordsDiffer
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
        case .nameNotALabel:
            "A name has 1 to 63 lowercase letters, digits and hyphens, and does not start or end with a hyphen."
        case .nameTaken:
            "A machine or a creation has this name."
        case .windowsNameTooLong(let maximum):
            "A Windows machine's name has at most \(maximum) characters."
        case .windowsNameAllDigits:
            "A Windows machine's name needs a letter or a hyphen."
        case .invalidUser:
            "An account name starts with a lowercase letter or underscore, then has up to 31 lowercase letters, "
                + "digits, underscores and hyphens."
        case .rootUser:
            "The account cannot be root."
        case .passwordRequired:
            "A Windows machine, or a macOS machine of macOS 27 or later, needs a password for its account."
        case .passwordTooShort(let minimum):
            "The password needs at least \(minimum) characters."
        case .passwordNotTypeable:
            "The password can have only letters, digits, spaces and the punctuation of a US keyboard, which every "
                + "Windows keyboard OSMates installs types to sign in."
        case .passwordHasLineBreak:
            "The password cannot have a line break."
        case .passwordsDiffer:
            "The passwords differ."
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
            "Edition, product key, language, region, keyboard and time zone are for Windows machines."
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
    // IPSW asks; `freeSpace` is the library volume's, for a warning about the disk; `takenNames` are the names of the
    // machines and creations there are; `imageSize` is a disk image's, once it is known.
    // `media` is what osmatesd read of a Windows ISO (ADR-0115).
    public func problems(
        template: MachineTemplate, host: HostCapacity, media: WindowsMediaReading? = nil,
        restoreImage: RestoreImage? = nil, freeSpace: UInt64? = nil,
        takenNames: Set<String> = [], imageSize: UInt64? = nil
    ) -> [MachineRequestProblem] {
        var problems: [MachineRequestProblem] = []
        if (try? MachineName.validate(name)) == nil {
            problems.append(MachineRequestProblem(.name, .nameNotALabel))
        } else if takenNames.contains(name) {
            problems.append(MachineRequestProblem(.name, .nameTaken))
        }
        if template.system == .windows {
            if name.count > WindowsInstallation.maximumNameLength {
                problems.append(
                    MachineRequestProblem(.name, .windowsNameTooLong(maximum: WindowsInstallation.maximumNameLength)))
            } else if !name.isEmpty, name.allSatisfy(\.isNumber) {
                problems.append(MachineRequestProblem(.name, .windowsNameAllDigits))
            }
        }
        if let user {
            if (try? GuestUserName.validate(user)) == nil {
                problems.append(MachineRequestProblem(.user, .invalidUser))
            } else if user == "root", template.system != .linux {
                problems.append(MachineRequestProblem(.user, .rootUser))
            }
        }
        problems += passwordProblems(template: template, restoreImage: restoreImage)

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
        problems += imageProblems(template: template)
        problems += windowsProblems(template: template, media: media)
        if userData != nil, !template.takesUserData {
            problems.append(MachineRequestProblem(.userData, .userDataNotForSystem))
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
                    windows ?? WindowsChoices(), productKey: productKey, media: media, host: WindowsSetup.anywhere,
                    forAgent: creator != nil)
                return []
            } catch {
                return error.problems
            }
        }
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
    public func needsPassword(template: MachineTemplate, restoreImage: RestoreImage?) -> Bool {
        guard template.system == .macOS else { return template.needsPassword }
        return restoreImage?.providesAccount ?? (installationFileName == nil)
    }

    private func passwordProblems(template: MachineTemplate, restoreImage: RestoreImage?) -> [MachineRequestProblem] {
        guard template.takesPassword else { return [] }
        guard let password, !password.isEmpty else {
            return needsPassword(template: template, restoreImage: restoreImage)
                ? [MachineRequestProblem(.password, .passwordRequired)] : []
        }
        if password.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) {
            return [MachineRequestProblem(.password, .passwordHasLineBreak)]
        }
        if !USKeyboardLayout.canType(password) {
            return [MachineRequestProblem(.password, .passwordNotTypeable)]
        }
        // macOS's Setup Assistant takes no shorter password (GuestProvisioning).
        if template.system == .macOS, password.count < GuestProvisioning.minimumPasswordLength {
            return [
                MachineRequestProblem(.password, .passwordTooShort(minimum: GuestProvisioning.minimumPasswordLength))
            ]
        }
        return []
    }
}
