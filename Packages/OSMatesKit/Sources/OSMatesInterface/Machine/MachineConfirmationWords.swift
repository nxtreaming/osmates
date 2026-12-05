import Foundation
import OSMatesDomain
import OSMatesPresentation

// What the library asks before it deletes a machine, compacts its disk, undoes an agent's session, starts it from its
// disk or stops its creation.
extension ConfirmationWords {
    // A deleted machine takes its disk, its snapshots and its saved password; a deleted creation what it made so far.
    // `snapshots` nil: osmatesd did not say how many.
    public static func delete(
        machine: String, isCreation: Bool, snapshots: Int?, savesPassword: Bool
    ) -> ConfirmationWords {
        let message: String
        if isCreation {
            message = String(localized: "What it made so far is deleted. You can’t undo this.", bundle: .module)
        } else {
            message =
                switch (snapshots, savesPassword) {
                case (0?, false): String(localized: "Its disk is deleted. You can’t undo this.", bundle: .module)
                case (0?, true):
                    String(
                        localized: "Its disk and its saved password are deleted. You can’t undo this.", bundle: .module)
                case (1?, false):
                    String(localized: "Its disk and its snapshot are deleted. You can’t undo this.", bundle: .module)
                case (1?, true):
                    String(
                        localized: "Its disk, its snapshot and its saved password are deleted. You can’t undo this.",
                        bundle: .module)
                case (let count?, false):
                    String(
                        localized: "Its disk and its \(count) snapshots are deleted. You can’t undo this.",
                        bundle: .module)
                case (let count?, true):
                    String(
                        localized:
                            "Its disk, its \(count) snapshots and its saved password are deleted. You can’t undo this.",
                        bundle: .module)
                case (nil, false):
                    String(
                        localized: "Its disk and its snapshots are deleted. You can’t undo this.", bundle: .module)
                case (nil, true):
                    String(
                        localized: "Its disk, its snapshots and its saved password are deleted. You can’t undo this.",
                        bundle: .module)
                }
        }
        return ConfirmationWords(
            title: String(localized: "Delete “\(machine)”?", bundle: .module), message: message,
            action: String(localized: "Delete", bundle: .module))
    }

    // Nothing is lost, but it takes minutes and room for the disk's data (ADR-0053).
    public static func compact(machine: String, plan: LibraryModel.CompactionPlan?) -> ConfirmationWords {
        var lines = [
            String(
                localized:
                    "OSMates rewrites the disk image in larger pieces, so snapshots and clones pause it for less time.",
                bundle: .module)
        ]
        if let needed = plan?.neededSpace {
            lines.append(
                String(
                    localized: "It needs \(Formats.fileSize(needed)) free while it works and takes several minutes.",
                    bundle: .module))
        } else {
            lines.append(String(localized: "It takes several minutes.", bundle: .module))
        }
        if let left = plan?.littleRoomLeft {
            lines.append(
                String(
                    localized:
                        "Only \(Formats.fileSize(left)) would stay free after the copy. How few pieces the disk ends in depends on the free space, so it may stay fragmented.",
                    bundle: .module))
        }
        if let kept = plan?.keptByCopies {
            lines.append(
                String(
                    localized:
                        "Its snapshots and clones keep the old blocks, so the Mac may use up to \(Formats.fileSize(kept)) more until they are deleted.",
                    bundle: .module))
        }
        return ConfirmationWords(
            title: String(localized: "Compact the disk of “\(machine)”?", bundle: .module),
            message: lines.joined(separator: " "), action: String(localized: "Compact", bundle: .module))
    }

    // Each ask reads the machine as osmatesd last gave it: a newer session snapshot may come with a machine that started
    // since the first ask (ADR-0077 point 10).
    @MainActor
    public static func undoAgentSession(
        of machine: String, to snapshot: SnapshotRecord, info: MachineInfo?
    ) -> ConfirmationWords {
        undoAgentSession(
            agent: snapshot.session?.clientName ?? String(localized: "the agent", bundle: .module), machine: machine,
            returnsTo: snapshot.createdAt, isRunning: info.map { !$0.status.state.isFinal },
            savedFirst: info.flatMap(SnapshotsModel.savedFirst(by:)))
    }

    // A start from the disk discards the saved memory, with what was open in the guest (ADR-0104), also one in macOS
    // Recovery (ADR-0237).
    public static func startFromDisk(machine: String, inRecovery: Bool = false) -> ConfirmationWords {
        ConfirmationWords(
            title: inRecovery
                ? String(localized: "Start “\(machine)” in macOS Recovery from its disk?", bundle: .module)
                : String(localized: "Start “\(machine)” from its disk?", bundle: .module),
            message: String(
                localized: "Its saved memory is discarded, with what was open in it. You can’t undo this.",
                bundle: .module),
            action: inRecovery
                ? String(localized: "Start in Recovery", bundle: .module)
                : String(localized: "Start From Disk", bundle: .module))
    }

    // Stopping a download loses nothing kept; stopping an installation or a set-up loses the machine, which the person
    // confirms first. The title names what is installing.
    public static func stopCreating(_ entry: LibraryEntry) -> ConfirmationWords? {
        guard entry.cancellingLosesAnInstallation else { return nil }
        let title =
            switch entry.system {
            case .windows: String(localized: "Stop installing Windows on “\(entry.name)”?", bundle: .module)
            case .macOS: String(localized: "Stop installing macOS on “\(entry.name)”?", bundle: .module)
            case .linux, .freeBSD, nil: String(localized: "Stop setting up “\(entry.name)”?", bundle: .module)
            }
        return ConfirmationWords(
            title: title, message: String(localized: "The machine is deleted.", bundle: .module),
            action: String(localized: "Stop Creating", bundle: .module))
    }
}
