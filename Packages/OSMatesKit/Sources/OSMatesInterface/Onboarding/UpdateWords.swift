import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// The update's words, which the sheet, the library's pending view and the menu bar extra share. A machine's state and
// steps use the shared status words.
public enum UpdateWords {
    public static func title(of situation: UpdateSituation) -> String {
        switch situation {
        case .replaced: String(localized: "OSMates Was Updated", bundle: .module)
        case .finishing, .bringingBack: String(localized: "Finishing the Update", bundle: .module)
        case .needsApproval: String(localized: "OSMates Needs Your Approval", bundle: .module)
        case .failed: String(localized: "The Update Is Not Finished", bundle: .module)
        case .readOnly: String(localized: "OSMates Can’t Finish the Update Here", bundle: .module)
        case .otherCopy: String(localized: "Another OSMates Runs the Service", bundle: .module)
        default: String(localized: "Finish Updating OSMates", bundle: .module)
        }
    }

    public static func symbolName(of situation: UpdateSituation) -> String {
        switch situation {
        case .replaced: "arrow.clockwise"
        case .finishing, .bringingBack: "arrow.triangle.2.circlepath"
        case .needsApproval: "lock"
        case .failed: "exclamationmark.triangle"
        case .readOnly: "externaldrive"
        case .otherCopy: "doc.on.doc"
        default: "arrow.down.circle"
        }
    }

    // What holds the update and what the person does about it; a failure is the transition's own words.
    public static func message(of situation: UpdateSituation, installed: String?, running: String?) -> String {
        switch situation {
        case .replaced:
            String(
                localized: "This copy of OSMates was replaced while it ran. Relaunch to use the new one.",
                bundle: .module)
        case .readOnly:
            String(
                localized:
                    "OSMates runs from a disk image or a read-only volume. Move OSMates to the Applications folder and open it from there.",
                bundle: .module)
        case .otherCopy(let identity):
            String(
                localized:
                    "OSMates \(identity.build.version) at \(identity.application) runs the service. Open that copy to finish its update.",
                bundle: .module)
        case .needsApproval:
            String(
                localized:
                    "Allow OSMates in System Settings > General > Login Items & Extensions. Your machines come back once it runs.",
                bundle: .module)
        case .failed(let reason):
            reason
        case .finishing, .bringingBack:
            String(
                localized: "OSMates ends what you chose, then starts its new service and brings the machines back.",
                bundle: .module)
        default:
            summary(installed: installed, running: running)
        }
    }

    public static func available(_ release: ReleaseOffer) -> String {
        String(localized: "OSMates \(release.shown) is available.", bundle: .module)
    }

    // As About writes it (ADR-0092).
    public static func version(of bundle: Bundle) -> String {
        bundle.releaseStage == .beta
            ? String(localized: "\(bundle.releaseVersion) beta", bundle: .module) : bundle.releaseVersion
    }

    public static func summary(installed: String?, running: String?) -> String {
        guard let installed, let running else {
            return String(localized: "OSMates was updated. Choose what happens to what still runs.", bundle: .module)
        }
        return String(
            localized:
                "OSMates \(installed) is installed, and version \(running) still runs these machines and jobs. The machines you suspend or shut down come back once the update is finished.",
            bundle: .module
        )
    }

    public static func label(of choice: UpdateChoice) -> String {
        switch choice {
        case .suspend: String(localized: "Suspend", bundle: .module)
        case .shutDown: String(localized: "Shut Down", bundle: .module)
        case .wait: String(localized: "Wait", bundle: .module)
        case .cancel: String(localized: "Cancel", bundle: .module)
        }
    }

    // A job's or a creation's state is osmatesd's.
    public static func state(of row: UpdateModel.Row) -> String {
        switch row.kind {
        case .foreignMachine:
            String(localized: "\(machineState(row.state)) in OSMates \(row.build ?? "")", bundle: .module)
        case .machine:
            machineState(row.state)
        default:
            row.state
        }
    }

    // A state this build does not know shows as osmatesd gives it.
    private static func machineState(_ raw: String) -> String {
        VirtualMachineState(rawValue: raw).map { MachineStatus.Phase(MachineCondition.Phase($0)).title() } ?? raw
    }

    // The step of a row once the update goes on; nil while the person still chooses.
    public static func progress(of step: UpdateStep) -> String? {
        switch step {
        case .holds: nil
        case .suspending: String(localized: "Suspending", bundle: .module)
        case .shuttingDown: MachineStatus.Phase.stopping.title()
        case .cancelling: String(localized: "Cancelling", bundle: .module)
        case .suspended: MachineStatus.Phase.suspended.title()
        case .stopped: MachineStatus.Phase.stopped.title()
        case .ended: String(localized: "Ended", bundle: .module)
        case .paused: String(localized: "Goes on after the update", bundle: .module)
        case .failed: MachineStatus.Phase.failed.title()
        }
    }
}
