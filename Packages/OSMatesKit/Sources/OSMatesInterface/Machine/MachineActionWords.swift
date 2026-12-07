import Foundation
import OSMatesPresentation

// Each action's one title, with an ellipsis where it asks before it acts, and its help tag (ADR-0047 point 2).
extension MachineAction {
    public var title: String {
        switch self {
        case .start: String(localized: "Start", bundle: .module)
        case .startWithBasicDisplay: String(localized: "Start with Basic Display", bundle: .module)
        case .startInRecovery: String(localized: "Start in Recovery", bundle: .module)
        case .resume: String(localized: "Resume", bundle: .module)
        case .pause: String(localized: "Pause", bundle: .module)
        case .suspend: String(localized: "Suspend", bundle: .module)
        case .shutDown: String(localized: "Shut Down", bundle: .module)
        case .forceStop: String(localized: "Force Stop…", bundle: .module)
        case .restart: String(localized: "Restart", bundle: .module)
        case .cancelStart: String(localized: "Cancel Start", bundle: .module)
        case .showWindow: String(localized: "Show Window", bundle: .module)
        case .openTerminal: String(localized: "Open in Terminal", bundle: .module)
        case .openVSCode: String(localized: "Open in VS Code", bundle: .module)
        case .takeControl: String(localized: "Take Control", bundle: .module)
        case .resumeAgent: String(localized: "Resume Agent", bundle: .module)
        case .endAgentSession: String(localized: "End Agent Session", bundle: .module)
        case .undoAgentSession: String(localized: "Undo Agent Session…", bundle: .module)
        case .takeSnapshot: String(localized: "Take Snapshot…", bundle: .module)
        case .showSnapshots: String(localized: "Show Snapshots", bundle: .module)
        case .updateMacOS: String(localized: "Update macOS…", bundle: .module)
        case .openSettings: String(localized: "Machine Settings…", bundle: .module)
        case .isolate: String(localized: "Isolate…", bundle: .module)
        case .insertDisc: String(localized: "Insert Disc…", bundle: .module)
        case .ejectDisc: String(localized: "Eject", bundle: .module)
        case .compactDisk: String(localized: "Compact Disk…", bundle: .module)
        case .exportDisk: String(localized: "Export Disk…", bundle: .module)
        case .moveToVolume: String(localized: "Move to…", bundle: .module)
        case .showInFinder: String(localized: "Show in Finder", bundle: .module)
        case .rename: String(localized: "Rename…", bundle: .module)
        case .stopCreating: String(localized: "Stop Creating…", bundle: .module)
        case .resumeCreation: String(localized: "Resume", bundle: .module)
        case .delete: String(localized: "Delete Machine…", bundle: .module)
        case .showActivity: String(localized: "Show Agent Activity", bundle: .module)
        case .showRecordings: String(localized: "Show Recordings", bundle: .module)
        case .showInLibrary: String(localized: "Show in Library", bundle: .module)
        case .askAgent: String(localized: "Ask Your Agent", bundle: .module)
        case .makeTemplate: String(localized: "Make Template", bundle: .module)
        case .removeTemplate: String(localized: "Turn Back into Machine", bundle: .module)
        case .newFromTemplate: String(localized: "New Machine from Template…", bundle: .module)
        }
    }

    public var help: String {
        switch self {
        case .start: String(localized: "Start the machine", bundle: .module)
        case .startWithBasicDisplay:
            String(
                localized: "Start once with the firmware’s display, without Windows’ display driver", bundle: .module)
        case .startInRecovery:
            String(localized: "Start once in macOS Recovery, to repair the disk or reinstall macOS", bundle: .module)
        case .resume: String(localized: "Continue where the machine was", bundle: .module)
        case .pause: String(localized: "Stop the machine’s processors until you resume it", bundle: .module)
        case .suspend: String(localized: "Save the machine’s memory on this Mac and turn it off", bundle: .module)
        case .shutDown: String(localized: "Ask the machine’s system to shut down", bundle: .module)
        case .forceStop: String(localized: "Turn the machine off at once, as a power cut does", bundle: .module)
        case .restart: String(localized: "Shut the machine down and start it again", bundle: .module)
        case .cancelStart: String(localized: "Stop waiting to start", bundle: .module)
        case .showWindow: String(localized: "Show the machine’s window", bundle: .module)
        case .openTerminal: String(localized: "Open a Terminal window signed in to the machine", bundle: .module)
        case .openVSCode: String(localized: "Open the machine in VS Code over SSH", bundle: .module)
        case .takeControl: String(localized: "Pause the agent and use the machine yourself", bundle: .module)
        case .resumeAgent: String(localized: "Give the machine back to the agent", bundle: .module)
        case .endAgentSession: String(localized: "End the agent’s session on this machine", bundle: .module)
        case .undoAgentSession:
            String(localized: "Return the machine to where it was before the agent’s session", bundle: .module)
        case .takeSnapshot: String(localized: "Save the machine as it is now", bundle: .module)
        case .showSnapshots: String(localized: "Show the machine’s snapshots", bundle: .module)
        case .updateMacOS:
            String(
                localized: "Save the machine, then install the macOS update Software Update offers it", bundle: .module)
        case .openSettings: String(localized: "Change the machine’s settings", bundle: .module)
        case .isolate:
            String(
                localized: "Turn off what the machine shares with this Mac and block its network", bundle: .module)
        case .insertDisc: String(localized: "Put a disc image in the machine’s drive", bundle: .module)
        case .ejectDisc: String(localized: "Take the disc out of the machine’s drive", bundle: .module)
        case .compactDisk:
            String(localized: "Give the space the machine no longer uses back to this Mac", bundle: .module)
        case .exportDisk: String(localized: "Save a copy of one of the machine’s disks", bundle: .module)
        case .moveToVolume: String(localized: "Move the machine to another volume", bundle: .module)
        case .showInFinder: String(localized: "Show the machine’s file in Finder", bundle: .module)
        case .rename: String(localized: "Give the machine a new name", bundle: .module)
        case .stopCreating: String(localized: "Stop creating the machine", bundle: .module)
        case .resumeCreation: String(localized: "Go on creating the machine", bundle: .module)
        case .delete: String(localized: "Delete the machine and its snapshots", bundle: .module)
        case .showActivity: String(localized: "Show what agents did on the machine", bundle: .module)
        case .showRecordings:
            String(localized: "Show the recordings of agents’ sessions on the machine", bundle: .module)
        case .showInLibrary: String(localized: "Show the machine in the library", bundle: .module)
        case .askAgent: String(localized: "Ask your own coding agent to work on the machine", bundle: .module)
        case .makeTemplate:
            String(localized: "Keep the machine as it is, to make new machines from", bundle: .module)
        case .removeTemplate: String(localized: "Let the template start and change again", bundle: .module)
        case .newFromTemplate: String(localized: "Make a new machine from the template", bundle: .module)
        }
    }
}
