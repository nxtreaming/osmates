import Foundation

// What an agent's tool, a request to osmatesd and an event of the trail did, in Activity's Action column and a
// recording's steps. A name a newer osmatesd writes shows as the trail has it (ADR-0098, ADR-0107 point 7).
public enum AuditActionWords {
    // The MCP tools, which `osmates agent` runs too (ADR-0143).
    public static func tool(_ name: String) -> String? {
        switch name {
        case "control_acquire": String(localized: "Take the machine", bundle: .module)
        case "control_release": String(localized: "Give the machine back", bundle: .module)
        case "element_action": String(localized: "Act on a control", bundle: .module)
        case "input_actions": String(localized: "Use the keyboard and pointer", bundle: .module)
        case "job_cancel": String(localized: "Cancel a job", bundle: .module)
        case "job_output": String(localized: "Read a job’s output", bundle: .module)
        case "job_status": String(localized: "Follow a job", bundle: .module)
        case "screen_capture": String(localized: "Capture the screen", bundle: .module)
        case "screen_elements": String(localized: "List the screen’s controls", bundle: .module)
        case "screen_text": String(localized: "Read the screen’s text", bundle: .module)
        case "screen_wait": String(localized: "Wait for the screen", bundle: .module)
        case "type_text": String(localized: "Type text", bundle: .module)
        case "vm_clone": String(localized: "Clone", bundle: .module)
        case "vm_create": String(localized: "Create a machine", bundle: .module)
        case "vm_delete": String(localized: "Delete", bundle: .module)
        case "vm_egress": String(localized: "Narrow network access", bundle: .module)
        case "vm_events": String(localized: "List events", bundle: .module)
        case "vm_exec": String(localized: "Run a program", bundle: .module)
        case "vm_forward": String(localized: "Forward ports", bundle: .module)
        case "vm_grow_disk": String(localized: "Grow the disk", bundle: .module)
        case "vm_import": String(localized: "Import a machine", bundle: .module)
        case "vm_info": String(localized: "Read its details", bundle: .module)
        case "vm_list": String(localized: "List machines", bundle: .module)
        case "vm_logs": String(localized: "Read logs", bundle: .module)
        case "vm_pull": String(localized: "Copy to this Mac", bundle: .module)
        case "vm_push": String(localized: "Copy from this Mac", bundle: .module)
        case "vm_read_clipboard": String(localized: "Read the clipboard", bundle: .module)
        case "vm_read_file": String(localized: "Read a file", bundle: .module)
        case "vm_resize": String(localized: "Resize the display", bundle: .module)
        case "vm_revert": String(localized: "Revert to a snapshot", bundle: .module)
        case "vm_run": String(localized: "Run in a throwaway clone", bundle: .module)
        case "vm_sign_in": String(localized: "Sign in", bundle: .module)
        case "vm_snapshot": String(localized: "Take a snapshot", bundle: .module)
        case "vm_snapshots": String(localized: "List snapshots", bundle: .module)
        case "vm_start": String(localized: "Start", bundle: .module)
        case "vm_stop": String(localized: "Shut down", bundle: .module)
        case "vm_suspend": String(localized: "Suspend", bundle: .module)
        case "vm_workspace_diff": String(localized: "Take the workspace’s changes", bundle: .module)
        case "vm_workspace_push": String(localized: "Copy in a workspace", bundle: .module)
        case "vm_write_clipboard": String(localized: "Write the clipboard", bundle: .module)
        case "vm_write_file": String(localized: "Write a file", bundle: .module)
        default: nil
        }
    }

    // A request to osmatesd by its name, a job by its kind, a guest agent's request, or an event osmatesd recorded.
    public static func operation(_ op: String) -> String? {
        request(op) ?? job(op) ?? guest(op) ?? event(op)
    }

    static func request(_ op: String) -> String? {
        switch op {
        case "start", "startMachine": String(localized: "Start", bundle: .module)
        case "stop": String(localized: "Stop", bundle: .module)
        case "restartMachine": String(localized: "Restart", bundle: .module)
        case "suspendMachine": String(localized: "Suspend", bundle: .module)
        case "pause": String(localized: "Pause", bundle: .module)
        case "resume": String(localized: "Resume", bundle: .module)
        case "changeSetting": String(localized: "Change a setting", bundle: .module)
        case "remountShares": String(localized: "Mount shared folders again", bundle: .module)
        case "perform": String(localized: "Use the keyboard and pointer", bundle: .module)
        case "resizeDisplay": String(localized: "Resize the display", bundle: .module)
        case "signIn": String(localized: "Sign in", bundle: .module)
        case "setPassword": String(localized: "Set the password", bundle: .module)
        case "sshEndpoint": String(localized: "Connect with ssh", bundle: .module)
        case "openGuestStream": String(localized: "Open a connection in the machine", bundle: .module)
        case "changeForwards": String(localized: "Change port forwards", bundle: .module)
        case "cloneMachine": String(localized: "Clone", bundle: .module)
        case "makeTemplate": String(localized: "Make a template", bundle: .module)
        case "removeTemplate": String(localized: "Turn a template back into a machine", bundle: .module)
        case "deleteMachine": String(localized: "Delete", bundle: .module)
        case "createSnapshot": String(localized: "Take a snapshot", bundle: .module)
        case "revertSnapshot": String(localized: "Revert to a snapshot", bundle: .module)
        case "deleteSnapshot": String(localized: "Delete a snapshot", bundle: .module)
        case "editSnapshot": String(localized: "Change a snapshot", bundle: .module)
        case "cancelJob": String(localized: "Cancel a job", bundle: .module)
        case "acquireControl": String(localized: "Take the machine", bundle: .module)
        case "releaseControl": String(localized: "Give the machine back", bundle: .module)
        case "personControl": String(localized: "Take or give back control", bundle: .module)
        case "undoAgentSession": String(localized: "Undo the agent’s session", bundle: .module)
        case "answerApproval": String(localized: "Answer a question", bundle: .module)
        case "grant": String(localized: "Allow an agent", bundle: .module)
        case "revoke": String(localized: "Revoke an agent’s access", bundle: .module)
        case "setClientProfile": String(localized: "Change an agent’s access limit", bundle: .module)
        case "setMachineBackups": String(localized: "Change backups of machines", bundle: .module)
        case "startAtLogin": String(localized: "Start the machines set to start at login", bundle: .module)
        case "changeRemoteSettings": String(localized: "Change Remote settings", bundle: .module)
        case "createRemoteToken": String(localized: "Make a Remote token", bundle: .module)
        case "revokeRemoteToken": String(localized: "Revoke a Remote token", bundle: .module)
        case "unpairDevice", "forgetPairedMac": String(localized: "Forget a paired Mac", bundle: .module)
        case "openPairingWindow": String(localized: "Start pairing", bundle: .module)
        case "typePairingCode": String(localized: "Type a pairing code", bundle: .module)
        case "closePairingWindow": String(localized: "Stop pairing", bundle: .module)
        case "connectRemoteMac": String(localized: "Connect to a Mac", bundle: .module)
        case "rememberRemoteMac": String(localized: "Pair with a Mac", bundle: .module)
        case "allowDeviceKey": String(localized: "Allow a paired Mac’s key", bundle: .module)
        case "renewDeviceKey": String(localized: "Renew a paired Mac’s key", bundle: .module)
        case "invitePasskey": String(localized: "Make a link that adds a passkey", bundle: .module)
        case "registerPasskey": String(localized: "Add a passkey", bundle: .module)
        case "addPushSubscription": String(localized: "Turn on a browser’s notifications", bundle: .module)
        case "removePushSubscription": String(localized: "Turn off a browser’s notifications", bundle: .module)
        case "addCredential": String(localized: "Add a credential", bundle: .module)
        case "changeCredential": String(localized: "Change a credential", bundle: .module)
        case "removeCredential": String(localized: "Remove a credential", bundle: .module)
        case "grantCredential": String(localized: "Grant a credential", bundle: .module)
        case "revokeCredential": String(localized: "Revoke a credential", bundle: .module)
        case "trustCredentialAuthority": String(localized: "Change the credential authority’s trust", bundle: .module)
        case "info": String(localized: "Read its details", bundle: .module)
        case "screenshot", "thumbnail": String(localized: "Capture the screen", bundle: .module)
        case "listSnapshots": String(localized: "List snapshots", bundle: .module)
        case "snapshotScreen": String(localized: "Read a snapshot’s screen", bundle: .module)
        case "resourceLimits": String(localized: "Read its limits", bundle: .module)
        case "log": String(localized: "Read logs", bundle: .module)
        default: nil
        }
    }

    // `JobKind`'s names.
    static func job(_ op: String) -> String? {
        switch op {
        case "create": String(localized: "Create a machine", bundle: .module)
        case "resume": String(localized: "Resume a creation", bundle: .module)
        case "clone": String(localized: "Clone", bundle: .module)
        case "delete": String(localized: "Delete", bundle: .module)
        case "suspend": String(localized: "Suspend", bundle: .module)
        case "snapshot": String(localized: "Take a snapshot", bundle: .module)
        case "revert": String(localized: "Revert to a snapshot", bundle: .module)
        case "exec": String(localized: "Run a program", bundle: .module)
        case "run": String(localized: "Run in a throwaway clone", bundle: .module)
        case "transfer": String(localized: "Copy files", bundle: .module)
        case "clipboard": String(localized: "Copy to the clipboard", bundle: .module)
        case "compact": String(localized: "Compact the disk", bundle: .module)
        case "grow-disk": String(localized: "Grow the disk", bundle: .module)
        case "workspace-push": String(localized: "Copy in a workspace", bundle: .module)
        case "workspace-diff": String(localized: "Take the workspace’s changes", bundle: .module)
        case "export-disk": String(localized: "Export the disk", bundle: .module)
        case "move": String(localized: "Move to another volume", bundle: .module)
        case "update-macos": String(localized: "Update macOS", bundle: .module)
        case "update-firmware": String(localized: "Update the firmware", bundle: .module)
        case "move-image-cache": String(localized: "Move downloaded images", bundle: .module)
        default: nil
        }
    }

    // `AuditDetail.guestOp`'s names.
    static func guest(_ op: String) -> String? {
        switch op {
        case "startProcess": String(localized: "Start a program", bundle: .module)
        case "signalProcess": String(localized: "Signal a program", bundle: .module)
        case "readFile": String(localized: "Read a file", bundle: .module)
        case "writeFile": String(localized: "Write a file", bundle: .module)
        case "fileStatus", "fileDigest": String(localized: "Check a file", bundle: .module)
        case "guestInfo": String(localized: "Read the system’s details", bundle: .module)
        case "sessionState", "loginFocus": String(localized: "Check who is signed in", bundle: .module)
        case "clipboardState", "readClipboard": String(localized: "Read the clipboard", bundle: .module)
        case "stageClipboard", "setClipboard": String(localized: "Write the clipboard", bundle: .module)
        case "accessibilityTree": String(localized: "List the screen’s controls", bundle: .module)
        case "elementAction": String(localized: "Act on a control", bundle: .module)
        // What a program in the machine asked of osmatesd (ADR-0131).
        case "guest.status": String(localized: "Read its details", bundle: .module)
        case "guest.list": String(localized: "List snapshots", bundle: .module)
        case "guest.snapshot": String(localized: "Take a snapshot", bundle: .module)
        case "guest.revert": String(localized: "Revert to a snapshot", bundle: .module)
        case "guest.restart": String(localized: "Restart", bundle: .module)
        default: nil
        }
    }

    // `VirtualMachineEvent.Kind.audited`'s names, the recordings' and the snapshots' osmatesd took.
    static func event(_ op: String) -> String? {
        switch op {
        case "created": String(localized: "Created", bundle: .module)
        case "deleted": String(localized: "Deleted", bundle: .module)
        case "state": String(localized: "State changed", bundle: .module)
        case "creationStarted": String(localized: "Creation started", bundle: .module)
        case "creationInterrupted": String(localized: "Creation stopped", bundle: .module)
        case "restarted": String(localized: "Restarted by itself", bundle: .module)
        case "resumedFromMemory": String(localized: "Resumed from its saved memory", bundle: .module)
        case "suspensionDiscarded": String(localized: "Saved memory discarded", bundle: .module)
        case "stopCodeShown": String(localized: "Windows stopped with an error", bundle: .module)
        case "guestKernelFault": String(localized: "Its system stopped with an error", bundle: .module)
        case "microphone": String(localized: "Microphone changed", bundle: .module)
        case "suspendable": String(localized: "Can suspend changed", bundle: .module)
        case "notStartedAtLogin": String(localized: "Not started at login", bundle: .module)
        case "windowsDriversInstalling": String(localized: "Installing Windows drivers", bundle: .module)
        case "windowsDriversInstalled": String(localized: "Windows drivers installed", bundle: .module)
        case "guestRequest": String(localized: "A program in the machine asked", bundle: .module)
        case "guestRequestsRefused": String(localized: "Requests from the machine refused", bundle: .module)
        case "guestRequestsLimited": String(localized: "Requests from the machine limited", bundle: .module)
        case "egressBlocked": String(localized: "Network access blocked", bundle: .module)
        case "egressChanged": String(localized: "Network access changed", bundle: .module)
        case "credential": String(localized: "Credential grant changed", bundle: .module)
        case "controlStarted": String(localized: "Took the machine", bundle: .module)
        case "controlPaused": String(localized: "You took control", bundle: .module)
        case "controlResumed": String(localized: "You gave the machine back", bundle: .module)
        case "controlEnded": String(localized: "Gave the machine back", bundle: .module)
        case "personTookControl": String(localized: "You used the machine’s window", bundle: .module)
        case "keptCloneUnseen": String(localized: "Kept clone not yet seen", bundle: .module)
        case "networkChanged": String(localized: "Network changed", bundle: .module)
        case "workspacePushed": String(localized: "Workspace copied in", bundle: .module)
        case "workspaceDiffTaken": String(localized: "Workspace changes taken", bundle: .module)
        case "workspaceKept": String(localized: "Workspace kept", bundle: .module)
        case "workspaceForgotten": String(localized: "Workspace forgotten", bundle: .module)
        case "returnPathChanged": String(localized: "Changed a shared file this Mac runs", bundle: .module)
        case "returnPathsLeftOut": String(localized: "Changed more shared files this Mac runs", bundle: .module)
        case "returnPathsUnwatched": String(localized: "Shared folder not checked", bundle: .module)
        case "recordingOpened": String(localized: "Recording started", bundle: .module)
        case "recordingClosed": String(localized: "Recording ended", bundle: .module)
        case "recordingRemoved": String(localized: "Recording removed", bundle: .module)
        case "snapshotsPruned": String(localized: "Old snapshots deleted", bundle: .module)
        case "macOSChanged": String(localized: "macOS version changed", bundle: .module)
        case "firmwareUpdated": String(localized: "Firmware updated", bundle: .module)
        default: nil
        }
    }
}
