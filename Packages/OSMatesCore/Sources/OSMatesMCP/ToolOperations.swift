import OSMatesDomain

// What each tool may do to a machine. A profile lists a tool only when it allows all of them, and osmatesd holds the
// session to the same profile whatever reaches it (ADR-0077 point 5).
extension VirtualMachineToolbox {
    public static let operations: [String: Set<AgentOperation.Kind>] = [
        "vm_list": [.observe], "vm_info": [.observe], "vm_logs": [.observe], "vm_events": [.observe],
        "vm_snapshots": [.observe], "vm_read_clipboard": [.observe], "screen_capture": [.observe],
        "screen_wait": [.observe], "screen_text": [.observe], "screen_elements": [.observe], "job_status": [.observe],
        "job_output": [.observe], "vm_read_file": [.readFiles],
        "vm_start": [.start], "vm_stop": [.stop], "vm_suspend": [.stop], "vm_grow_disk": [.growDisk],
        "vm_sign_in": [.input], "vm_resize": [.input], "vm_apps_only": [.input],
        "vm_write_clipboard": [.input], "input_actions": [.input], "type_text": [.input], "element_action": [.input],
        "vm_snapshot": [.snapshot], "vm_revert": [.revert], "vm_exec": [.execute], "vm_write_file": [.writeFiles],
        "vm_push": [.copy], "vm_pull": [.copy], "vm_workspace_push": [.copy], "vm_workspace_diff": [.copy],
        "vm_forward": [.forward], "vm_egress": [.egress], "job_cancel": [.cancel], "control_acquire": [.control],
        "vm_usb_devices": [.observe], "vm_usb_attach": [.usb], "vm_usb_detach": [.usb],
        "control_release": [.control],
        "vm_create": [.create], "vm_import": [.create], "vm_clone": [.clone], "vm_delete": [.delete],
        "vm_rename": [.rename],
        "vm_run": [.run, .copy],
    ]

    public static func allows(_ profile: AgentProfile, _ tool: String) -> Bool {
        guard let kinds = operations[tool] else { return false }
        return kinds.allSatisfy(profile.allows)
    }
}
