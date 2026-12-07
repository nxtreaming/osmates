import Foundation
import OSMatesDomain

// The button for each action a failure offers: short, named by its result (ADR-0104). `needsFile`: the creation waits
// for its installation file, which the person chooses again.
extension RecoveryAction {
    public func title(needsFile: Bool = false) -> String {
        switch self {
        case .start(_, true, _): String(localized: "Start Without Network", bundle: .module)
        case .start(_, _, true): String(localized: "Wait to Start", bundle: .module)
        case .start: String(localized: "Start", bundle: .module)
        case .startFromDisk(_, false): String(localized: "Start From Disk…", bundle: .module)
        case .startFromDisk(_, true): String(localized: "Start in Recovery From Disk…", bundle: .module)
        case .shutDown: String(localized: "Shut Down", bundle: .module)
        case .resumeCreation(_, let file):
            file != nil && needsFile
                ? String(localized: "Choose the File and Resume…", bundle: .module)
                : String(localized: "Resume", bundle: .module)
        case .delete: String(localized: "Delete…", bundle: .module)
        case .signIn: String(localized: "Sign In", bundle: .module)
        case .setPassword: String(localized: "Set Password…", bundle: .module)
        case .renewHostKey: String(localized: "Use the New Key", bundle: .module)
        case .snapshotWithoutMemory: String(localized: "Take Snapshot Without Memory", bundle: .module)
        case .pushWorkspace: String(localized: "Copy the Workspace", bundle: .module)
        case .listImages: String(localized: "Show Images", bundle: .module)
        case .openPage(.windowsArm64Download): String(localized: "Open Download Page", bundle: .module)
        case .openPage(.plans): String(localized: "See Plans", bundle: .module)
        case .openLoginItems: String(localized: "Open Login Items Settings", bundle: .module)
        case .captureScreen: String(localized: "Capture the Screen", bundle: .module)
        case .changeDiscAnyway(_, .eject): String(localized: "Eject Anyway", bundle: .module)
        case .changeDiscAnyway(_, .insert): String(localized: "Change Anyway", bundle: .module)
        case .insertDisc: String(localized: "Insert Disc…", bundle: .module)
        case .accountSettings: String(localized: "Account Settings…", bundle: .module)
        case .updateFirmwareWithoutAgent: String(localized: "Update Without Asking Windows…", bundle: .module)
        case .revert: String(localized: "Revert…", bundle: .module)
        case .compactDisk: String(localized: "Shut Down and Compact", bundle: .module)
        case .goAheadWhileRunning(_, .snapshot): String(localized: "Take Snapshot Anyway", bundle: .module)
        case .goAheadWhileRunning(_, .clone): String(localized: "Clone Anyway", bundle: .module)
        case .goAheadWhileRunning(_, .deleteSnapshot): String(localized: "Delete Anyway", bundle: .module)
        }
    }
}
