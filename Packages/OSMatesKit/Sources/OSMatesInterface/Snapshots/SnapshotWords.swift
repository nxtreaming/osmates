import Foundation
import OSMatesDomain
import OSMatesPresentation

// What the Snapshots view says of a snapshot, and its alerts (ADR-0079, ADR-0155 point 10).
public enum SnapshotWords {
    public static func column(_ key: SnapshotSort.Key) -> String {
        switch key {
        case .name: String(localized: "Name", bundle: .module)
        case .created: String(localized: "Created", bundle: .module)
        case .contents: String(localized: "Contents", bundle: .module)
        case .origin: String(localized: "Origin", bundle: .module)
        case .size: String(localized: "Size", bundle: .module)
        case .kept: String(localized: "Keep", bundle: .module)
        }
    }

    public static func contents(_ record: SnapshotRecord) -> String {
        contents(includesMemory: record.includesMemory, isCrashConsistent: record.isCrashConsistent)
    }

    public static func contents(includesMemory: Bool, isCrashConsistent: Bool = false) -> String {
        if includesMemory {
            return String(localized: "Memory and disk", bundle: .module)
        }
        return isCrashConsistent
            ? String(localized: "Disk, as after a power cut", bundle: .module)
            : String(localized: "Disk", bundle: .module)
    }

    // Taken without the guest agent writing out what the machine held (`Snapshot.swift`), which its row reads too.
    public static var caveat: String {
        String(
            localized:
                "The guest agent did not write the machine’s cached data out first, so it holds only what was on the disk, as after a power cut.",
            bundle: .module)
    }

    public static func origin(_ origin: SnapshotOrigin) -> String {
        switch origin {
        case .manual: String(localized: "Manual", bundle: .module)
        case .beforeRevert, .beforeGuestRevert: String(localized: "Before Revert", bundle: .module)
        case .agentSession: String(localized: "Agent Session", bundle: .module)
        case .agent: String(localized: "Agent", bundle: .module)
        case .schedule(.hourly): String(localized: "Hourly", bundle: .module)
        case .schedule(.daily): String(localized: "Daily", bundle: .module)
        case .schedule(.never): String(localized: "Scheduled", bundle: .module)
        case .beforeUpdate: String(localized: "Update", bundle: .module)
        case .beforeDrivers: String(localized: "Windows Drivers", bundle: .module)
        case .guest: String(localized: "Program in the Machine", bundle: .module)
        case .codeSession: String(localized: "Coding Session", bundle: .module)
        case .beforeMacOSUpdate: String(localized: "macOS Update", bundle: .module)
        case .beforeFirmwareUpdate: String(localized: "Firmware Update", bundle: .module)
        }
    }

    // Why it was taken, in a sentence, for the inspector and the Origin column's help tag.
    public static func originDetail(_ origin: SnapshotOrigin) -> String {
        switch origin {
        case .manual:
            return String(localized: "Taken by you", bundle: .module)
        case .agentSession(let mark):
            let start = Formats.time(mark.startedAt)
            guard let end = mark.endedAt else {
                return String(localized: "Before \(mark.clientName)’s session, since \(start)", bundle: .module)
            }
            return String(
                localized: "Before \(mark.clientName)’s session, \(start) to \(Formats.time(end))", bundle: .module)
        case .agent(let client):
            return String(localized: "Taken by \(client)", bundle: .module)
        case .beforeRevert(let target, nil):
            return String(localized: "Saved before reverting to “\(target)”", bundle: .module)
        case .beforeRevert(_, let client?):
            return String(localized: "Saved before undoing \(client)’s session", bundle: .module)
        case .schedule(.hourly):
            return String(localized: "Hourly snapshot", bundle: .module)
        case .schedule(.daily):
            return String(localized: "Daily snapshot", bundle: .module)
        case .schedule(.never):
            return String(localized: "Scheduled snapshot", bundle: .module)
        case .beforeUpdate(_, let to):
            return String(localized: "Saved before OSMates \(to.version) first started it", bundle: .module)
        case .beforeDrivers(let set, _):
            return String(localized: "Saved before OSMates installed Windows drivers \(set)", bundle: .module)
        case .guest(let account):
            return String(localized: "Asked for by \(GuestText.quoted(account)) in the machine", bundle: .module)
        case .beforeGuestRevert(let target):
            return String(
                localized: "Saved before a program in the machine reverted to \(GuestText.quoted(target))",
                bundle: .module)
        case .codeSession(let agent, let date):
            return String(localized: "Taken as you opened \(agent.title) at \(Formats.time(date))", bundle: .module)
        case .beforeMacOSUpdate(let mark):
            return macOSUpdateDetail(mark)
        case .beforeFirmwareUpdate(_, let to):
            return String(localized: "Saved before OSMates updated the firmware to EDK2 \(to)", bundle: .module)
        }
    }

    // Versions are checked numbers, never the guest's words (ADR-0133).
    private static func macOSUpdateDetail(_ mark: MacOSUpdateMark) -> String {
        switch (mark.requested, mark.to ?? mark.upgrade) {
        case (true, let version?):
            String(localized: "Saved before Update macOS installed \(version.description)", bundle: .module)
        case (true, nil):
            String(localized: "Saved before Update macOS installed an update", bundle: .module)
        case (false, let version?):
            String(localized: "Saved while Software Update offered macOS \(version.description)", bundle: .module)
        case (false, nil):
            String(localized: "Saved while Software Update offered a macOS update", bundle: .module)
        }
    }

    // "Today at 10:41": a cell keeps its words until the rows change, so they name the day, not the minutes since.
    public static func created(_ date: Date, locale: Locale = .autoupdatingCurrent) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }

    // What its files take, blocks shared with the machine's disk included (ADR-0124); nil when unread.
    public static func size(_ details: SnapshotDetails) -> String? {
        details.space.map { Formats.fileSize($0.allocated) }
    }

    public static var sizeHelp: String {
        String(
            localized:
                "What the snapshot’s files take on this Mac, blocks they share with the machine’s disk included.",
            bundle: .module)
    }

    public static var saving: String { String(localized: "Saving", bundle: .module) }

    public static var newSnapshot: String { String(localized: "New Snapshot", bundle: .module) }

    public static func keep(_ record: SnapshotRecord) -> String {
        String(localized: "Keep “\(record.name)”", bundle: .module)
    }

    // VoiceOver reads a row as one line; a crash-consistent snapshot's caveat is its value.
    public static func label(_ details: SnapshotDetails) -> String {
        let record = details.record
        return [
            record.name, created(record.createdAt), contents(record), origin(record.origin),
            record.isKept ? String(localized: "Kept", bundle: .module) : nil,
        ]
        .compactMap(\.self).joined(separator: ", ")
    }

    public static func value(_ details: SnapshotDetails) -> String? {
        details.record.isCrashConsistent ? caveat : nil
    }

    // What going back to it does, which depends on what it saved and whether the machine runs.
    public static func revertNote(_ afterwards: SnapshotsModel.RevertPlan.Afterwards) -> String {
        switch afterwards {
        case .resumes:
            String(
                localized: "Reverting to it returns the machine to this moment, with its apps open.", bundle: .module)
        case .restarts:
            String(localized: "Reverting to it restarts the machine from the snapshot’s disk.", bundle: .module)
        case .staysStopped:
            String(
                localized: "Reverting to it puts back the snapshot’s disk, and the machine stays stopped.",
                bundle: .module)
        }
    }

    // MARK: - Alerts

    public static func revert(_ plan: SnapshotsModel.RevertPlan) -> ConfirmationWords {
        let machine = plan.machine
        var lines = [
            String(
                localized: "What “\(machine)” wrote since \(Formats.precise(plan.target.createdAt)) is lost.",
                bundle: .module)
        ]
        if plan.afterwards != .staysStopped {
            lines.append(
                String(
                    localized:
                        "If it’s running, it’s turned off without shutting down, and writes to shared folders it hadn’t finished are lost.",
                    bundle: .module))
        }
        switch plan.afterwards {
        case .resumes: lines.append(String(localized: "The machine resumes where it was then.", bundle: .module))
        case .restarts:
            lines.append(String(localized: "The machine restarts from the snapshot’s disk.", bundle: .module))
        case .staysStopped: break
        }
        if let change = plan.hardware {
            let hardware = String(
                localized: "\(change.to.cpuCount) processors and \(Formats.size(change.to.memorySize))",
                bundle: .module)
            if let name = change.to.processor?.name, name != change.from.processor?.name {
                lines.append(
                    String(
                        localized: "“\(machine)” goes back to \(hardware), and the processor name “\(name)”.",
                        bundle: .module))
            } else {
                lines.append(String(localized: "“\(machine)” goes back to \(hardware).", bundle: .module))
            }
        }
        lines.append(ConfirmationWords.savedFirst(plan.savedFirst))
        return ConfirmationWords(
            title: String(localized: "Revert “\(machine)” to “\(plan.target.name)”?", bundle: .module),
            message: lines.joined(separator: " "), action: String(localized: "Revert", bundle: .module))
    }

    public static func delete(_ details: SnapshotDetails) -> ConfirmationWords {
        let message =
            if let bytes = details.reclaimableBytes {
                String(
                    localized: "This frees about \(Formats.fileSize(bytes)). You can’t undo this action.",
                    bundle: .module)
            } else {
                String(localized: "You can’t undo this action.", bundle: .module)
            }
        return ConfirmationWords(
            title: String(localized: "Delete “\(details.record.name)”?", bundle: .module), message: message,
            action: String(localized: "Delete", bundle: .module))
    }

    public static func failureTitle(_ action: SnapshotsModel.Action, machine: String) -> String {
        switch action {
        case .preview: String(localized: "The snapshot’s screen could not be shown", bundle: .module)
        case .take: String(localized: "The snapshot of “\(machine)” was not taken", bundle: .module)
        case .revert: String(localized: "“\(machine)” was not reverted", bundle: .module)
        case .delete: String(localized: "The snapshot was not deleted", bundle: .module)
        case .rename: String(localized: "The snapshot was not renamed", bundle: .module)
        case .keep: String(localized: "The snapshot did not change", bundle: .module)
        case .compact: String(localized: "The disk of “\(machine)” was not compacted", bundle: .module)
        }
    }
}
