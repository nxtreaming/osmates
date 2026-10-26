import Foundation

// Something wrong with a request for a new machine, with the field it is about. An error keeps the machine from
// being made; a warning does not (ADR-0047).
public struct MachineRequestProblem: Codable, Hashable, Sendable, CustomStringConvertible {
    public enum Field: String, Codable, Hashable, Sendable, CaseIterable {
        case name, user, password, passwordConfirmation, cpuCount, memorySize, diskSize, display, installationFile
    }

    public enum Severity: String, Codable, Hashable, Sendable {
        case error, warning
    }

    public enum Reason: Codable, Hashable, Sendable {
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
        // Warnings.
        case memoryLeavesTheMacLittle(left: UInt64)
        case diskLargerThanFreeSpace(available: UInt64)
    }

    public var field: Field
    public var reason: Reason

    public init(_ field: Field, _ reason: Reason) {
        self.field = field
        self.reason = reason
    }

    public var severity: Severity {
        switch reason {
        case .memoryLeavesTheMacLittle, .diskLargerThanFreeSpace: .warning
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
            "The password has characters a US keyboard layout cannot type, and OSMates types it to sign in."
        case .passwordHasLineBreak:
            "The password cannot have a line break."
        case .passwordsDiffer:
            "The passwords differ."
        case .tooFewCPUs(let minimum):
            "The machine needs at least \(minimum) CPUs."
        case .tooManyCPUs(let maximum):
            "This Mac gives a machine at most \(maximum) CPUs."
        case .tooLittleMemory(let minimum):
            "The machine needs at least \(Self.gibibytes(minimum)) of memory."
        case .tooMuchMemory(let maximum):
            "This Mac gives a machine at most \(Self.gibibytes(maximum)) of memory."
        case .memoryNotInMebibytes:
            "The memory is a whole number of MiB."
        case .diskTooSmall(let minimum):
            "The disk needs at least \(Self.gibibytes(minimum))."
        case .diskTooLarge(let maximum):
            "A new machine's disk has at most \(Self.gibibytes(maximum))."
        case .diskNotInBlocks:
            "The disk's size is a whole number of 512-byte blocks."
        case .display(let error):
            error.description
        case .installationFileRequired:
            "Choose the ISO image of Windows 11 for Arm from Microsoft."
        case .memoryLeavesTheMacLittle(let left):
            "This leaves the Mac \(Self.gibibytes(left)) of memory while the machine runs; it may become slow."
        case .diskLargerThanFreeSpace(let available):
            "The disk can grow larger than the \(Self.gibibytes(available)) free on the volume."
        }
    }

    private static func gibibytes(_ bytes: UInt64) -> String {
        let gibibytes = Double(bytes) / Double(1 << 30)
        return gibibytes == gibibytes.rounded() ? "\(Int(gibibytes)) GiB" : String(format: "%.1f GiB", gibibytes)
    }
}

extension MachineRequest {
    // Every problem with the request for its template on this Mac. `restoreImage` raises macOS's minimums to what an
    // IPSW asks; `freeSpace` is the library volume's, for a warning about the disk; `takenNames` are the names of the
    // machines and creations there are.
    public func problems(
        template: MachineTemplate, host: HostCapacity, restoreImage: RestoreImage? = nil, freeSpace: UInt64? = nil,
        takenNames: Set<String> = []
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
        return problems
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
