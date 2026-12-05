import Foundation
import OSMatesDomain
import OSMatesPresentation

enum MachineSettingsWords {
    // Finder's "ubuntu Info": the Window menu then never lists two windows named after one machine.
    static func title(of machine: String) -> String {
        String(localized: "\(machine) Settings", bundle: .module, comment: "A machine's Settings window, by its name")
    }

    static func limits(_ limits: ResourceLimits) -> String {
        String(
            localized:
                "This Mac has \(limits.hostProcessors) cores and \(Formats.size(limits.hostMemory)) of memory. A machine on it can have \(limits.cpuCounts.lowerBound) to \(limits.cpuCounts.upperBound) CPUs and \(Formats.size(limits.memorySizes.lowerBound)) to \(Formats.size(limits.memorySizes.upperBound)) of memory.",
            bundle: .module)
    }

    @MainActor
    static func hardwareWaits(_ model: MachineSettingsModel) -> String? {
        if model.isSuspended {
            String(
                localized: "“\(model.name)” is suspended. Resume it, then shut it down, to change its hardware.",
                bundle: .module)
        } else if model.isRunning {
            String(localized: "Shut down “\(model.name)” to change its hardware.", bundle: .module)
        } else {
            nil
        }
    }

    @MainActor
    static func hostNameWaits(_ model: MachineSettingsModel) -> String? {
        if model.isSuspended {
            String(
                localized: "“\(model.name)” is suspended. Resume it, then shut it down, to change its host name.",
                bundle: .module)
        } else if model.isRunning {
            String(localized: "Shut down “\(model.name)” to change its host name.", bundle: .module)
        } else {
            nil
        }
    }

    @MainActor
    static func accelerationWaits(_ model: MachineSettingsModel) -> String? {
        if model.isSuspended {
            String(
                localized: "“\(model.name)” is suspended. Resume it, then shut it down, to change 3D acceleration.",
                bundle: .module)
        } else if model.isRunning {
            String(localized: "Shut down “\(model.name)” to change 3D acceleration.", bundle: .module)
        } else {
            nil
        }
    }

    // As nested virtualization's note, with the macOS the setting needs (ADR-0221).
    static func secureBoot(_ note: MachineSettingsModel.MacOSNote) -> String {
        switch note {
        case .off:
            String(
                localized: "This Mac doesn’t offer Secure Boot on Apple Virtualization, which needs macOS 27 or later.",
                bundle: .module)
        case .on:
            String(
                localized:
                    "This Mac doesn’t offer Secure Boot on Apple Virtualization, which needs macOS 27 or later. Turn it off to start the machine.",
                bundle: .module)
        }
    }

    // A desktop someone put on Apple Virtualization hears where 3D is (ADR-0223).
    static func acceleratedGraphics(_ note: MachineSettingsModel.MacOSNote, desktop: Bool = false) -> String {
        switch (note, desktop) {
        case (.off, false):
            String(
                localized:
                    "This Mac doesn’t offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later.",
                bundle: .module)
        case (.off, true):
            String(
                localized:
                    "This Mac doesn’t offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later. Desktops made on the OSMates engine have it.",
                bundle: .module)
        case (.on, false):
            String(
                localized:
                    "This Mac doesn’t offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later, so the machine starts on the 2D display.",
                bundle: .module)
        case (.on, true):
            String(
                localized:
                    "This Mac doesn’t offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later, so the machine starts on the 2D display. Desktops made on the OSMates engine have it.",
                bundle: .module)
        }
    }

    static func rosetta(_ note: MachineSettingsModel.RosettaNote) -> String {
        switch note {
        case .notInstalled:
            String(localized: "Rosetta for Linux isn’t installed on this Mac.", bundle: .module)
        case .notSupported:
            String(localized: "This Mac doesn’t support Rosetta for Linux.", bundle: .module)
        case .savedMemoryNeedsIt(.notInstalled):
            String(
                localized:
                    "Its saved memory uses Rosetta, which isn’t installed on this Mac, so it starts only from its disk.",
                bundle: .module)
        case .savedMemoryNeedsIt:
            String(
                localized:
                    "Its saved memory uses Rosetta, which this Mac doesn’t support, so it starts only from its disk.",
                bundle: .module)
        case .guestFailed(let reason):
            String(localized: "The machine didn’t set up Rosetta: \(reason)", bundle: .module)
        }
    }

    static func storage(_ availability: DiskGrowthModel.Availability, of name: String) -> String? {
        switch availability {
        case .stopFirst: String(localized: "Shut down “\(name)” to change its disk size.", bundle: .module)
        case .suspended:
            String(
                localized: "“\(name)” is suspended. Resume it, then shut it down, to change its disk size.",
                bundle: .module)
        case .busy:
            String(localized: "The disk of “\(name)” is being changed. Wait for it, or cancel it.", bundle: .module)
        case .noRoom: String(localized: "This Mac has too little room for the disk to grow.", bundle: .module)
        case .atMaximum:
            String(
                localized: "The disk is at its largest size, \(Formats.size(MachineConfiguration.maximumDiskSize)).",
                bundle: .module)
        case .canGrow, .unavailable: nil
        }
    }

    // The Hardware pane's firmware of a Windows machine (ADR-0172).
    static func firmware(_ record: FirmwareRecord?) -> String {
        guard let record else { return String(localized: "Unknown build", bundle: .module) }
        return String(localized: "EDK2 \(record.version)", bundle: .module)
    }

    static func firmwareWaits(_ availability: FirmwareUpdateModel.Availability, of name: String) -> String? {
        switch availability {
        case .stopFirst: String(localized: "Shut down “\(name)” to update its firmware.", bundle: .module)
        case .suspended:
            String(
                localized: "“\(name)” is suspended. Resume it, then shut it down, to update its firmware.",
                bundle: .module)
        case .busy: String(localized: "“\(name)” is being changed. Wait for it, or cancel it.", bundle: .module)
        case .canUpdate, .unavailable: nil
        }
    }

    static func firmwareOffered(_ version: String) -> String {
        String(localized: "A new machine gets EDK2 \(version).", bundle: .module)
    }

    static func firmwareResult(_ result: FirmwareUpdateResult) -> String {
        result.updated
            ? String(localized: "The firmware is EDK2 \(result.to.version) now.", bundle: .module)
            : String(localized: "The firmware is EDK2 \(result.to.version) already.", bundle: .module)
    }

    static func firmwareQuestion(of name: String) -> String {
        String(localized: "Update the firmware of “\(name)”?", bundle: .module)
    }

    static var firmwareDetail: String {
        String(
            localized:
                "OSMates saves a snapshot, then starts Windows without a window to suspend BitLocker for one start. It replaces the firmware and starts Windows again to resume BitLocker. This takes about 5 minutes. Until BitLocker resumes, the drive’s key is unprotected on its disk.",
            bundle: .module)
    }

    static func withoutAgentQuestion(of name: String) -> String {
        String(localized: "Update the firmware of “\(name)” without asking Windows?", bundle: .module)
    }

    static var withoutAgentDetail: String {
        String(
            localized:
                "If BitLocker protects the drive and you didn’t suspend it in Windows, Windows asks for its 48-digit recovery key at the next start. A snapshot is saved first.",
            bundle: .module)
    }

    static func revertQuestion(of name: String, to snapshot: String) -> String {
        String(localized: "Revert “\(name)” to “\(snapshot)”?", bundle: .module)
    }

    static var revertDetail: String {
        String(localized: "What the machine changed since the snapshot is lost.", bundle: .module)
    }

    static func growsAtNextStart(_ system: GuestOperatingSystem) -> String {
        switch system {
        case .windows: String(localized: "Windows grows C: to fill the disk at its next start.", bundle: .module)
        case .linux:
            String(localized: "Linux grows its root file system to fill the disk at its next start.", bundle: .module)
        case .macOS:
            String(
                localized: """
                    macOS grows its system container to fill the disk at its next start, through the OSMates agent. \
                    Without the agent, run “sudo diskutil apfs resizeContainer <APFS Container> 0” in the machine, \
                    with the container “diskutil info /” names.
                    """,
                bundle: .module)
        case .freeBSD:
            String(
                localized: """
                    FreeBSD grows its root file system once “service growfs onestart” runs as root in the \
                    machine.
                    """,
                bundle: .module)
        }
    }

    static func systemVolume(_ step: DiskGrowthModel.GuestStep, system: GuestOperatingSystem) -> String? {
        switch step {
        case .none: nil
        case .atNextStart: growsAtNextStart(system)
        case .waiting(let reason):
            String(
                localized: "The system volume didn’t grow yet: \(reason). It tries again at the next start.",
                bundle: .module)
        case .failed(let reason):
            String(localized: "The system volume didn’t grow: \(reason).", bundle: .module)
        }
    }

    static func growQuestion(of name: String, to size: UInt64) -> String {
        String(localized: "Grow the disk of “\(name)” to \(Formats.size(size))?", bundle: .module)
    }

    static func growDetail(from current: UInt64, system: GuestOperatingSystem) -> String {
        String(
            localized:
                "A disk can’t be made smaller. Reverting to a snapshot taken before brings back \(Formats.size(current)). \(growsAtNextStart(system))",
            bundle: .module)
    }

    // What Custom… takes, in the machine's pixels at its scale.
    static func customDisplayLimits(_ size: CustomDisplaySize) -> String {
        let limits = size.limits
        let widths = (
            limits.widths.lowerBound.formatted(.number.grouping(.never)),
            limits.widths.upperBound.formatted(.number.grouping(.never))
        )
        let heights = (
            limits.heights.lowerBound.formatted(.number.grouping(.never)),
            limits.heights.upperBound.formatted(.number.grouping(.never))
        )
        let pixels =
            limits.step > 1
            ? String(
                localized:
                    "In pixels: \(widths.0) to \(widths.1) wide, in steps of \(limits.step), and \(heights.0) to \(heights.1) high.",
                bundle: .module)
            : String(
                localized: "In pixels: \(widths.0) to \(widths.1) wide and \(heights.0) to \(heights.1) high.",
                bundle: .module)
        guard size.scale > 1 else { return pixels }
        return pixels + " "
            + String(
                localized: "At \(size.scale * 100)%, the window shows it at half that many points.", bundle: .module)
    }

    static func customDisplay(_ problem: CustomDisplaySize.Problem) -> String {
        switch problem {
        case .notANumber: String(localized: "Give the width and the height as whole numbers.", bundle: .module)
        case .outsideLimits:
            String(
                localized: "This machine doesn’t take that size. Choose one within the sizes below.", bundle: .module)
        }
    }

    // Why a machine has one display (ADR-0226).
    static func oneDisplay(_ reason: OneDisplayReason) -> String {
        switch reason {
        case .macOS:
            String(localized: "Apple Virtualization gives a macOS machine one display.", bundle: .module)
        case .linuxWithout3D:
            String(
                localized:
                    "Apple Virtualization shows one display for Linux without 3D acceleration. With 3D acceleration on, it shows up to 4.",
                bundle: .module)
        case .linux3DNeedsMacOS:
            String(
                localized:
                    "Apple Virtualization shows one display for Linux without 3D acceleration, which needs macOS 27 or later. The OSMates engine shows up to 4.",
                bundle: .module)
        case .windows: String(localized: "Windows’ display driver draws one display.", bundle: .module)
        case .freeBSD: String(localized: "FreeBSD’s display driver draws one display.", bundle: .module)
        case .otherSystem: String(localized: "The guest’s display driver draws one display.", bundle: .module)
        case .noDisplay: String(localized: "The machine has no display.", bundle: .module)
        }
    }

    static func display(_ result: DisplayResizeResult) -> String {
        let size = CreatorWords.display(result.display)
        return switch result.outcome {
        case .failed(let reason):
            String(localized: "The display didn’t change to \(size): \(reason)", bundle: .module)
        case .pending(.noDriver(let reason)):
            String(
                localized:
                    "No display driver took \(size) yet (\(reason)). The machine gets it when its driver starts next.",
                bundle: .module)
        case .pending(.noAgent):
            String(localized: "The machine changes to \(size) once its OSMates agent answers.", bundle: .module)
        case .pending(.noDesktop):
            String(
                localized: "The machine changes to \(size) once someone’s desktop is on its screen again.",
                bundle: .module)
        case .pending(.machineStopped), .shown:
            String(localized: "The machine starts with \(size).", bundle: .module)
        }
    }

    static func soundApplies(atNextStart: Bool) -> String {
        atNextStart
            ? String(localized: "Changes apply from the machine’s next start.", bundle: .module)
            : String(localized: "Changes apply at once.", bundle: .module)
    }

    static func soundFacts(atNextStart: Bool) -> String {
        atNextStart
            ? String(
                localized:
                    "Unmuted, the Mac plays the machine on its default output; OSMates shows no levels for it. With the microphone on, the machine hears the Mac’s default input, and macOS asks once for OSMates. No agent drives the machine while its run hears the microphone, and a run started while an agent’s session holds the machine records silence. Machines that agents make or clone, and throwaway runs, start muted, and every machine starts with its microphone off.",
                bundle: .module)
            : String(
                localized:
                    "Muted, the Mac plays nothing from the machine, and the machine still plays. With the microphone on, macOS asks once for OSMates, and the machine hears the Mac’s microphone only while it records and no agent drives it. Machines that agents make or clone, and throwaway runs, start muted, and every machine starts with its microphone off.",
                bundle: .module)
    }
}
