import Foundation
import OSMatesDomain
import OSMatesPresentation

// The app's words for snapshots, agent sessions and the alerts about them (ADR-0079).
enum SnapshotText {
    static func contents(_ details: SnapshotDetails) -> String {
        let snapshot = details.record
        if snapshot.includesMemory {
            guard let state = details.savedStateBytes else { return String(localized: "Memory and disk") }
            return String(localized: "Memory (\(CreationText.bytes(state))) and disk")
        }
        return String(localized: "Disk")
    }

    static func origin(_ snapshot: SnapshotRecord) -> String? {
        switch snapshot.origin {
        case .manual:
            return nil
        case .agentSession(let mark):
            let start = mark.startedAt.formatted(date: .omitted, time: .shortened)
            guard let end = mark.endedAt else {
                return String(localized: "Before \(mark.clientName)’s session, since \(start)")
            }
            return String(
                localized:
                    "Before \(mark.clientName)’s session, \(start) to \(end.formatted(date: .omitted, time: .shortened))"
            )
        case .beforeRevert(let target, nil):
            return String(localized: "Saved before reverting to “\(target)”")
        case .beforeRevert(_, let client?):
            return String(localized: "Saved before undoing \(client)’s session")
        case .schedule(.hourly):
            return String(localized: "Hourly snapshot")
        case .schedule(.daily):
            return String(localized: "Daily snapshot")
        case .schedule(.never):
            return String(localized: "Scheduled snapshot")
        case .beforeUpdate(_, let to):
            return String(localized: "Saved before OSMates \(to.version) first started it")
        case .beforeDrivers(let set, _):
            return String(localized: "Saved before OSMates installed Windows drivers \(set)")
        case .guest(let account):
            return String(localized: "Asked for by \(GuestText.quoted(account)) in the machine")
        case .beforeGuestRevert(let target):
            return String(localized: "Saved before a program in the machine reverted to \(GuestText.quoted(target))")
        }
    }

    static func frees(_ details: SnapshotDetails) -> String? {
        details.reclaimableBytes.map { String(localized: "Frees about \(CreationText.bytes($0))") }
    }

    // What its files take, blocks shared with the machine's disk included (ADR-0124).
    static func files(_ details: SnapshotDetails) -> String? {
        details.space.map { String(localized: "Files: \(CreationText.bytes($0.allocated))") }
    }

    static let filesHelp = String(
        localized: "What the snapshot’s files take on this Mac, blocks they share with the machine’s disk included.")

    // One label for VoiceOver, as the row reads.
    static func accessibilityLabel(_ details: SnapshotDetails) -> String {
        let snapshot = details.record
        return [
            snapshot.name, snapshot.createdAt.formatted(.relative(presentation: .named)), contents(details),
            snapshot.caveat, origin(snapshot), snapshot.isKept ? String(localized: "Kept") : nil, files(details),
            frees(details),
        ].compactMap(\.self).joined(separator: ", ")
    }

    static func hardware(_ hardware: MachineHardware) -> String {
        String(
            localized: "\(hardware.cpuCount) processors and \(CreationText.size(hardware.memorySize))")
    }

    // MARK: - Alerts

    static func revertTitle(_ plan: SnapshotsModel.RevertPlan) -> String {
        if let mark = plan.undoes {
            return String(localized: "Undo \(mark.clientName)’s session on \(plan.machine)?")
        }
        return String(localized: "Revert \(plan.machine) to “\(plan.target.name)”?")
    }

    static func revertMessage(_ plan: SnapshotsModel.RevertPlan) -> String {
        let date = plan.target.createdAt.formatted(date: .abbreviated, time: .shortened)
        var lines: [String] = []
        if plan.undoes != nil {
            lines.append(
                String(
                    localized:
                        "\(plan.machine)’s disks return to \(plan.target.createdAt.formatted(date: .omitted, time: .shortened)). Changes since then are lost, yours included. If it’s running, it’s turned off without shutting down, and writes to shared folders it hadn’t finished are lost too. Copies on this Mac stay as they are."
                ))
        } else {
            lines.append(String(localized: "What \(plan.machine) wrote since \(date) is lost."))
            if plan.afterwards != .staysStopped {
                lines.append(
                    String(
                        localized:
                            "If it’s running, it’s turned off without shutting down, and writes to shared folders it hadn’t finished are lost."
                    ))
            }
        }
        switch plan.afterwards {
        case .resumes: lines.append(String(localized: "The machine resumes where it was then."))
        case .restarts: lines.append(String(localized: "The machine restarts from the snapshot’s disk."))
        case .staysStopped: break
        }
        if let change = plan.hardware {
            if let name = change.to.processor?.name, name != change.from.processor?.name {
                lines.append(
                    String(
                        localized:
                            "\(plan.machine) goes back to \(hardware(change.to)), and the processor name “\(name)”."))
            } else {
                lines.append(String(localized: "\(plan.machine) goes back to \(hardware(change.to))."))
            }
        }
        lines.append(savedFirst(plan.savedFirst))
        if plan.undoes != nil, plan.savedFirst != .notAsked {
            lines.append(String(localized: "You can take the undo back from the snapshot it saves."))
        }
        return lines.joined(separator: " ")
    }

    static func savedFirst(_ saved: SavedBeforeRevert) -> String {
        switch saved {
        case .disk(runningWorkIsLost: true):
            String(localized: "OSMates saves the disk first. Unsaved work in open apps is lost.")
        case .disk(runningWorkIsLost: false):
            String(localized: "OSMates saves the disk first.")
        case .wholeMachine:
            String(localized: "OSMates saves the machine as it is first.")
        case .nothing(.volumeFull):
            String(localized: "OSMates can’t save the current state first, because the disk is full.")
        case .nothing(.volumeLow):
            String(localized: "OSMates can’t save the current state first, because the disk is nearly full.")
        case .nothing(let reason):
            String(localized: "OSMates can’t save the current state first, because \(reason.cause).")
        case .notAsked:
            String(localized: "Nothing is saved first.")
        }
    }

    static func deleteTitle(_ snapshot: SnapshotRecord) -> String {
        String(localized: "Delete “\(snapshot.name)”?")
    }

    static func deleteMessage(_ details: SnapshotDetails) -> String {
        guard let bytes = details.reclaimableBytes else { return String(localized: "You can’t undo this action.") }
        return String(localized: "This frees about \(CreationText.bytes(bytes)). You can’t undo this action.")
    }

    static func takeFailure(_ name: String) -> String {
        String(localized: "The snapshot of \(name) was not taken")
    }

    static func failureTitle(_ action: SnapshotsModel.Action, machine: String) -> String {
        switch action {
        case .preview: String(localized: "The snapshot’s screen could not be shown")
        case .take: takeFailure(machine)
        case .revert: String(localized: "\(machine) was not reverted")
        case .delete: String(localized: "The snapshot was not deleted")
        case .rename: String(localized: "The snapshot was not renamed")
        case .keep: String(localized: "The snapshot did not change")
        case .undo: String(localized: "The agent’s session on \(machine) was not undone")
        }
    }

    static func banner(_ mark: AgentSessionMark, machine: String) -> String {
        let start = mark.startedAt.formatted(date: .omitted, time: .shortened)
        return mark.isLive
            ? String(localized: "\(mark.clientName) has been changing \(machine) since \(start).")
            : String(localized: "\(mark.clientName) changed \(machine) at \(start).")
    }
}
