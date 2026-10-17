// Which tools a client registered with OSMates may list and call (ADR-0036). Until per-machine permissions exist,
// the profile is a filter in `osmates mcp`, not a boundary the daemon enforces.
public enum ToolProfile: String, Sendable, CaseIterable {
    // Looks without changing anything: lists, information, screenshots, controls, files and clipboards read, logs,
    // events, jobs.
    case readOnly = "read-only"
    // Uses the machines there are: starts and stops them, types, clicks and acts on controls, runs programs, moves files,
    // takes and reverts snapshots, signs in, resizes their displays.
    case `operator`
    // Also creates, clones, deletes and runs throwaway machines.
    case full

    public func allows(_ tool: String) -> Bool {
        switch self {
        case .readOnly: Self.readOnlyTools.contains(tool)
        case .operator: Self.readOnlyTools.contains(tool) || Self.operatorTools.contains(tool)
        case .full: true
        }
    }

    static let readOnlyTools: Set<String> = [
        "vm_list", "vm_info", "vm_logs", "vm_events", "vm_snapshots", "vm_read_file", "vm_read_clipboard",
        "screen_capture", "screen_wait", "screen_text", "screen_elements", "job_status", "job_output",
    ]

    static let operatorTools: Set<String> = [
        "vm_start", "vm_stop", "vm_sign_in", "vm_resize", "vm_snapshot", "vm_revert", "vm_exec", "vm_write_file",
        "vm_write_clipboard", "vm_push", "vm_pull", "input_actions", "type_text", "element_action", "job_cancel",
    ]
}
