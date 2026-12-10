import OSMatesDomain

// Schemas keep to what every client takes (ADR-0036, `ToolSchemaRules`): an object at the root, one string type per
// node, string enums only, no combinators. Bounds are documentation; the tools check them.
extension VirtualMachineToolbox {
    public static let allTools: [MCPTool] =
        machineTools + snapshotTools + guestTools + screenTools + elementTools + jobTools

    private static func object(
        _ properties: [String: JSONValue], required: [String] = [], description: String? = nil
    ) -> JSONValue {
        var schema: [String: JSONValue] = [
            "type": "object", "properties": .object(properties), "additionalProperties": false,
        ]
        if !required.isEmpty {
            schema["required"] = .array(required.map(JSONValue.string))
        }
        schema["description"] = description.map(JSONValue.string)
        return .object(schema)
    }

    private static func annotations(readOnly: Bool, destructive: Bool = false, openWorld: Bool = false) -> JSONValue {
        var hints: [String: JSONValue] = ["readOnlyHint": .bool(readOnly), "openWorldHint": .bool(openWorld)]
        if readOnly {
            hints["idempotentHint"] = true
        } else {
            hints["destructiveHint"] = .bool(destructive)
        }
        return .object(hints)
    }

    private static func string(_ description: String, _ values: [String]? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": "string", "description": .string(description)]
        schema["enum"] = values.map { .array($0.map(JSONValue.string)) }
        return .object(schema)
    }

    private static func integer(_ description: String, _ range: ClosedRange<Int>) -> JSONValue {
        [
            "type": "integer", "description": .string(description),
            "minimum": .number(Double(range.lowerBound)), "maximum": .number(Double(range.upperBound)),
        ]
    }

    private static func boolean(_ description: String) -> JSONValue {
        ["type": "boolean", "description": .string(description)]
    }

    private static func strings(_ description: String) -> JSONValue {
        ["type": "array", "items": ["type": "string"], "description": .string(description)]
    }

    private static let vm = string("Name, host name or ID.")
    private static let usbDevice = string("vendor:product in hex.")
    private static let usbSerial = string("If two share the ID.")
    private static let queue = boolean(
        "Waits while two macOS machines run, Apple's limit; false refuses. Default true.")
    private static let waitSeconds = integer("Seconds to wait before answering with a job; default 20.", 0...30)
    private static let coordinateSpace = string(
        "display: pixels of what the display shows now (default). screenshot: pixels of a scaled screenshot "
            + "screenshot_width wide. normalized_1000: 0 to 999 across each side.", CoordinateSpace.Kind.names)
    private static let screenshotWidth = integer("The width of the screenshot the coordinates are in.", 1...8192)
    private static let display = integer(
        "Which display, from 0 (default). A Linux machine can have up to 4, and on Apple Virtualization that "
            + "needs 3D acceleration.",
        0...(DisplaySpec.counts.upperBound - 1))
    private static let inputDisplay = integer(
        "The display the coordinates, frame_id and screenshot_after are of, from 0 (default). Displays after 0 take "
            + "the pointer once the guest agent reports the desktop's layout.", 0...(DisplaySpec.counts.upperBound - 1))
    private static let maxLongEdge = integer("Longest side of the image in pixels; default 1280.", 256...2576)
    private static let format = string("Default jpeg.", ["jpeg", "png"])
    private static let region: JSONValue = [
        "type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4,
        "description": "[x0, y0, x1, y1], top-left and bottom-right corners in coordinate_space.",
    ]
    private static let environment = strings("Variables to add to the environment, as NAME=value.")
    private static let copies: JSONValue = [
        "type": "array",
        "items": object(
            [
                "host_path": string("An absolute path on this Mac."),
                "guest_path": string("An absolute path in the guest."),
            ], required: ["host_path", "guest_path"]),
    ]
    private static let copiesOut: JSONValue = copies.merging([
        "description": "Copied to the Mac afterwards; what arrives is quarantined, as a download is."
    ])

    private static let machineTools: [MCPTool] = [
        MCPTool(
            name: "vm_list", title: "List virtual machines",
            description: """
                Lists the running and suspended virtual machines, with their state and display size, the machines \
                being created, with their progress or why they were interrupted, and the templates: stopped machines \
                that never start, which vm_clone makes new machines from. Pass include_stopped to also list the \
                machines that are stopped.
                """,
            inputSchema: object(["include_stopped": boolean("Default false.")]),
            annotations: annotations(readOnly: true)),
        MCPTool(
            name: "vm_info", title: "Describe a virtual machine",
            description: """
                Describes a machine: its state, system, resources, origin, display and frame, its guest agent with \
                the guest's system and addresses and, in macOS, whether OSMates Agent may use accessibility \
                features, who is signed in at its screen and any prompt there, what it reaches past its disks with \
                the guest's drive for each share, its snapshots, the space its disk takes on the Mac, a grown disk \
                its guest has yet to fill, and a disk image in so many pieces that snapshots and clones hold it \
                longer. Sound gives the mute, the microphone's state and macOS's \
                answer, for Windows while it runs each stream's frames, peak and latency, without naming the Mac's \
                devices, and for the others, running or suspended, thisRun, which holds until it stops; camera gives \
                its state, which only the person turns on; while it runs unpaused, activity gives the guest's CPU \
                over the last 5 seconds and its process's CPU and power on the Mac.
                """,
            inputSchema: object(["vm": vm], required: ["vm"]), annotations: annotations(readOnly: true)),
        MCPTool(
            name: "vm_forward", title: "Forward this Mac's ports to a virtual machine",
            description: """
                Forwards ports of this Mac's localhost (127.0.0.1 and ::1) to the guest through its guest agent, to \
                the guest's localhost unless an address the guest has is given, now and at its next starts. add takes \
                "8080:80", "15353:53/udp" or "9000:[::1]:9000"; remove takes "8080" or "15353/udp"; with neither it \
                lists them. Mac ports below 1024 are refused: only root binds them there. The person approves each \
                addition. A program on this Mac that binds the same port later loses its localhost clients to the \
                forward until the forward goes. Clones get none.
                """,
            inputSchema: object(
                [
                    "vm": vm,
                    "add": strings(
                        "Forwards to add, such as \"8080:80\", \"15353:53/udp\" or \"9000:[::1]:9000\"."),
                    "remove": strings("Forwards to remove, such as \"8080\" or \"15353/udp\"."),
                ], required: ["vm"]),
            // A removal resets the forward's connections, and an addition replaces the forward of its port.
            annotations: annotations(readOnly: false, destructive: true)),
        MCPTool(
            name: "vm_egress", title: "Narrow or ask for a virtual machine's network access",
            description: """
                Narrows what a machine may reach: mode allowlist lets out only its rules, blocked nothing; remove \
                takes rules out. Only the person widens it: request asks them for one rule. Alone it says the mode, \
                rules, path, and what the filter allowed and refused. On NAT or a shared network a running Linux or \
                macOS machine loses its network when blocked, and with allowlist until vm_stop, then vm_start.
                """,
            inputSchema: object(
                [
                    "vm": vm, "mode": string("Narrower than the machine's now.", ["allowlist", "blocked"]),
                    "remove": strings("Rules to take out, such as \"example.com\" or \"tcp host:8080\"."),
                    "request": string("A rule to ask the person for, as \"pypi.org\"."),
                    "reason": string("Why the task needs it, for the person."),
                ], required: ["vm"]),
            annotations: annotations(readOnly: false, destructive: true)),
        MCPTool(
            name: "vm_usb_devices", title: "List USB devices",
            description: """
                Lists the USB devices given to OSMates in macOS's Virtual Machine Accessories menu and those the \
                machine remembers.
                """,
            inputSchema: object(["vm": vm], required: ["vm"]), annotations: annotations(readOnly: true)),
        MCPTool(
            name: "vm_usb_attach", title: "Attach a USB device",
            description: """
                Attaches a USB device to a running machine, which remembers it and saves no memory meanwhile. A \
                limited network refuses network devices.
                """,
            inputSchema: object(["vm": vm, "device": usbDevice, "serial": usbSerial], required: ["vm", "device"]),
            annotations: annotations(readOnly: false)),
        MCPTool(
            name: "vm_usb_detach", title: "Detach a USB device", description: "Detaches a USB device and forgets it.",
            inputSchema: object(["vm": vm, "device": usbDevice, "serial": usbSerial], required: ["vm", "device"]),
            annotations: annotations(readOnly: false, destructive: true)),
        MCPTool(
            name: "vm_create", title: "Create a virtual machine",
            description: """
                Creates a virtual machine from an image: a Linux image such as debian-13, an arm64 Linux disk image by \
                https URL with checksum or by path, macos for the newest macOS this Mac runs or one from an IPSW file, \
                or windows for Windows 11 from an ISO image. ubuntu-26.04-desktop (GNOME), debian-13-desktop (Xfce), \
                omarchy (Hyprland) and fedora-44-workstation-iso (GNOME) are desktops that sign in by themselves and \
                need a password. Other images ending in -iso install from the distribution's official ISO; linux-iso is \
                the person's to install by hand. Resources left out take the image's defaults. The first machine from \
                an image downloads it; macos downloads tens of GB, installs for minutes and boots once to set up its \
                account, agent, locale and U.S. keyboard; windows installs for about 20 minutes. start starts it once \
                made, waiting for a place. An interrupted creation, which vm_list shows, goes on with resume or goes \
                with vm_delete.
                """,
            inputSchema: object(
                [
                    "name": string("Any name, such as \"Build Server\"."),
                    "image": string(
                        "A catalog image (default debian-13), the https URL of an arm64 Linux disk image (qcow2, RAW, "
                            + "xz or ASIF), or its absolute path on this Mac, which asks the person."),
                    "checksum": string(
                        "With an image URL: sha256:<hex>, sha512:<hex>, or the https URL of the vendor's checksum file. "
                            + "Required; a missing one's error names the file found beside the image."),
                    "user_data": [
                        "type": "string", "maxLength": .number(Double(GuestUserData.maximumSize)),
                        "description": .string(
                            "Linux, but not omarchy or an -iso image: cloud-init user-data, such as a #cloud-config "
                                + "document, applied at the first boot with the account and agent OSMates sets up."),
                    ],
                    "password": string(
                        "The account's password. macos and windows: kept in the Keychain for vm_sign_in; required for "
                            + "windows, and for macos unless an IPSW older than macOS 27 is handed or the Mac is older "
                            + "than macOS 27. linux: hashed, never kept; required for a desktop, optional for a server; "
                            + "SSH takes keys only."),
                    "installation_media": string(
                        "windows: the path of Microsoft's Windows 11 multi-edition ISO for Arm64, read before its "
                            + "copy. macos: an IPSW file instead of the newest macOS. With resume: the file again."),
                    "edition": string(
                        "windows: pro (default), home, home-single-language, pro-workstations, pro-education, "
                            + "education or enterprise; the last four install Pro and upgrade at its first sign-in."),
                    "product_key": string(
                        "windows: the user's product key, only when they give one; required for home."),
                    "language": string(
                        "macos: languages, comma-separated, such as en-GB,fr, the first the menus'; default the Mac's. "
                            + "linux: one, such as de; default the Mac's. windows: a display language the ISO holds, "
                            + "such as de-DE; default the ISO's."),
                    "region": string(
                        "macos and linux: a region such as GB, or a locale such as en_GB. windows: region formats, "
                            + "such as en-DE. Default the Mac's."),
                    "keyboard": string(
                        "Comma-separated, the first in use; default US. macos: Apple's layouts, such as Dvorak or "
                            + "com.apple.keylayout.French. linux: at most 4 layouts such as fr or us(dvorak). windows: "
                            + "keyboard IDs (0000040C), LANGID:KLID pairs or languages (fr)."),
                    "time_zone": string(
                        "An IANA time zone, such as Europe/Berlin, or for windows a Windows one; default the Mac's."),
                    "resume": boolean("Go on with the interrupted creation of this name."),
                    "start": boolean("Default false."),
                    "engine": string(
                        "Linux: hypervisor for the OSMates engine or virtualization for Apple Virtualization. Default: "
                            + "hypervisor for a desktop or an ISO installed by hand, virtualization otherwise. The "
                            + "OSMates engine has 3D on every macOS, sound, a camera and a security key; Apple "
                            + "Virtualization has Rosetta.",
                        VirtualMachineEngineKind.allCases.map(\.rawValue)),
                    "remote_login": boolean("macos: turn on Remote Login (SSH)."),
                    "cpus": integer("The image's default: 4.", 1...32),
                    "memory_gib": integer("The image's default: 4, or 8 for macos and windows.", 1...256),
                    "disk_gib": integer(
                        "The image's default: 32, or 64 for macos and windows.",
                        Int(
                            MachineConfiguration.minimumDiskSize >> 30)...Int(
                                MachineConfiguration.maximumDiskSize >> 30)),
                    "display": object(
                        [
                            "width": integer(
                                "Pixels; on windows a multiple of 8, at least 1024 times the scale.", 320...8192),
                            "height": integer("Pixels; on windows at least 720 times the scale.", 320...8192),
                            "scale": integer(
                                "2 draws at 200% in a window of half as many points, 1 at 100%. Default 1.", 1...2),
                        ],
                        required: ["width", "height"], description: "windows: 2880x1800 at scale 2 when left out."),
                    "egress": object(
                        [
                            "mode": string("Default open.", EgressMode.allCases.map(\.rawValue)),
                            "allow": strings("allowlist's rules, such as \"example.com\" or \"preset:packages\"."),
                        ], required: ["mode"], description: "Its network access from its first boot."),
                    "wait_seconds": waitSeconds,
                ], required: ["name"]),
            annotations: annotations(readOnly: false, openWorld: true), supportsTasks: true),
        MCPTool(
            name: "vm_import", title: "Import a machine from another app",
            description: """
                Imports a Windows 11 for Arm, Linux for Arm or macOS machine another Mac app made, from its folder or \
                a disk file, without starting it. Its disks' current state is converted; the source is not changed, \
                and the person approves the path each time. It keeps its identity unless new_identity. Windows' TPM \
                stays behind, and BitLocker asks for its recovery key unless the old machine ran the preparation \
                first. check reads it and says what was found, what stays behind and the preparation, creating \
                nothing.
                """,
            inputSchema: object(
                [
                    "path": string(
                        "The machine's folder or disk file, an absolute path on this Mac: VMDK with a VMX file, a "
                            + ".hdd folder, a config.plist bundle, or a folder with HardwareModel, MachineIdentifier, "
                            + "AuxiliaryStorage and Disk.img."),
                    "name": string("Default: from its settings or folder name."),
                    "new_identity": boolean(
                        "Windows a new system UUID, Linux a new MAC address, macOS a new machine identifier. Default "
                            + "false."),
                    "system_uuid": string(
                        "Windows: the UUID Prepare for OSMates printed, when its settings do not give it."),
                    "user": string("Linux and macOS: its account in the guest. Default: the first one signed in."),
                    "other_disks": boolean("Its other disks come along as disk 2 and on. Default true."),
                    "cpus": integer("Default: its settings', at least 4 for macOS, within this Mac's.", 1...32),
                    "memory_gib": integer("Default: its settings', within this Mac's.", 1...256),
                    "password": string(
                        "The Windows or macOS account's password, kept in the Keychain for vm_sign_in."),
                    "check": boolean("Read it and create nothing; default false."),
                    "resume": boolean("Run the interrupted import of name again from path; default false."),
                    "wait_seconds": waitSeconds,
                ], required: ["path"]),
            annotations: annotations(readOnly: false), supportsTasks: true),
        MCPTool(
            name: "vm_clone", title: "Clone a virtual machine",
            description: """
                Makes a new machine from another, as it is now or as one of its snapshots was, without copying its \
                disk. A running source keeps running, held while its disk is copied. The clone has a new name and \
                MAC address, a new identity unless keep_identifier, keeps its source's shared folders of the Mac, \
                which it can change, does not share the clipboard, has none of its source's forwards of this Mac's \
                ports, and is muted on the Mac. A template's clone is a machine like any other.
                """,
            inputSchema: object(
                [
                    "source": string("The machine to clone; default the template for agents."),
                    "snapshot": string("A snapshot of it to clone instead of its current state."),
                    "name": string("The clone's name."),
                    "ephemeral": boolean("Delete the clone once it stops; default false."),
                    "bind_to_session": boolean("Stop the clone when this MCP session ends; default false."),
                    "keep_identifier": boolean(
                        "Keep a macOS source's machine identifier, so Xcode's provisioning UDID stays; only one "
                            + "machine with it runs at a time. Default false."),
                    "preset": string(
                        "Settings the clone takes together. agent-sandbox: ephemeral, no shares, the clipboard off, "
                            + "the screen kept on and unlocked, and a network never open: the source's allowlist "
                            + "without rules that reach this Mac or a local network, or package registries, GitHub and "
                            + "model APIs for an open source.", MachinePreset.allCases.map(\.rawValue)),
                    "egress_mode": string(
                        "The source's rules, or a sandbox's, under a narrower mode; default the source's network "
                            + "access, or a sandbox's.",
                        ["allowlist", "blocked"]),
                    "force": boolean("Go ahead even if it may stall Windows; default false."),
                ], required: ["name"]),
            annotations: annotations(readOnly: false)),
        MCPTool(
            name: "vm_rename", title: "Rename a virtual machine",
            description: """
                Renames a machine: up to 64 characters, no slash or colon. Its host name stays.
                """,
            inputSchema: object(["vm": vm, "name": string("The new name.")], required: ["vm", "name"]),
            annotations: annotations(readOnly: false)),
        MCPTool(
            name: "vm_delete", title: "Delete a virtual machine",
            description: """
                Deletes a stopped machine with its disk and snapshots, or stops and deletes a creation, as a job. A \
                machine that is shutting down is deleted once it has stopped, turned off after 2 minutes and 50 \
                seconds. This cannot be undone.
                """,
            inputSchema: object(["vm": vm, "wait_seconds": waitSeconds], required: ["vm"]),
            annotations: annotations(readOnly: false, destructive: true), supportsTasks: true),
        MCPTool(
            name: "vm_grow_disk", title: "Grow a virtual machine's disk",
            description: """
                Grows a stopped machine's disk to size_gib, as a job; stop it with vm_stop first. A disk only grows: \
                a smaller size is refused. The guest grows its system volume to fill the disk at its next start; \
                until it has, vm_info shows the growth and why it waits, and vm_events says when the volume grew. \
                The same size asks the guest again. Snapshots keep the size they were taken with, which vm_revert \
                and a clone of one give back. It needs room on the Mac for the growth.
                """,
            inputSchema: object(
                [
                    "vm": vm,
                    "size_gib": integer("The disk's new size.", growthSizes),
                    "wait_seconds": waitSeconds,
                ], required: ["vm", "size_gib"]),
            annotations: annotations(readOnly: false), supportsTasks: true),
        MCPTool(
            name: "vm_start", title: "Start a virtual machine",
            description: """
                Starts a machine by name, or from a spec file, as a job; a suspended machine resumes where it was, \
                with its clock set. wait_for agent also waits for the guest agent, which vm_exec uses, and returns \
                the guest's addresses, network and clock. A machine whose network did not start fails with why. \
                open_window false starts it with its window closed, its screen and input working. A macOS machine \
                waits while two run, and the job's progress says for which.
                """,
            inputSchema: object(
                [
                    "name": string("The name of a machine that vm_list shows."),
                    "wait_for": string("Default running.", MachineReadiness.allCases.map(\.rawValue)),
                    "open_window": boolean("Default true."),
                    "network": boolean(
                        "false starts the machine once without its network device, as after a network failure; "
                            + "default true."),
                    "recovery": boolean("Once in macOS Recovery, for a shut-down macOS machine."),
                    "queue": queue,
                    "wait_seconds": waitSeconds,
                ], required: ["name"]),
            annotations: annotations(readOnly: false), supportsTasks: true),
        MCPTool(
            name: "vm_stop", title: "Shut a virtual machine down",
            description: """
                Asks a machine's guest to shut down and returns at once; a guest still running 30 seconds later is \
                turned off, which vm_info and the events say. During a snapshot the 30 seconds start once it ends, \
                up to 2 minutes later. A Windows whose guest agent took the shutdown, or that shows it is installing \
                updates, is waited for while it makes progress, up to 2 hours; vm_info's status says how far it is. \
                A guest turned off loses its unsaved work. An ephemeral machine with a workspace takes its diff while \
                it stops, and the answer names where the patch goes; one whose diff cannot be taken, that the host \
                holds paused, or that is forced off, is kept until vm_workspace_diff takes it or vm_delete drops it. \
                A suspended machine is refused unless discard_memory is true, which throws its saved memory away.
                """,
            inputSchema: object(
                [
                    "vm": vm,
                    "force": boolean(
                        "Powers the machine off at once without asking the guest; it loses what it has not written "
                            + "and, while Windows installs updates, can leave Windows unable to start."),
                    "discard_memory": boolean(
                        "Stops a suspended machine by throwing its saved memory away; what it had not written to its "
                            + "disks is lost. Default false."),
                ], required: ["vm"]),
            annotations: annotations(readOnly: false, destructive: true)),
        MCPTool(
            name: "vm_suspend", title: "Suspend a virtual machine",
            description: """
                Saves a running machine's memory and devices to its bundle and turns it off, as a job; vm_start \
                resumes it where it was, also after the Mac restarts. The guest agent writes the guest's cached \
                data to its disks first when it answers. The result says when the memory was saved and how much it \
                takes. It needs the machine's memory and 1 GiB more free on the Mac. A temporary machine, one that \
                is still starting or one paused because its volume is full cannot be suspended, nor a Linux machine \
                whose guest has no driver for its USB controller; the refusal says why.
                """,
            inputSchema: object(["vm": vm, "wait_seconds": waitSeconds], required: ["vm"]),
            annotations: annotations(readOnly: false), supportsTasks: true),
        MCPTool(
            name: "control_acquire", title: "Take a virtual machine's lease",
            description: """
                Takes the machine's lease, which one session holds at a time, or renews this session's, for minutes \
                (default 30). Changes take it by themselves when it is free, and each call of its holder renews it; \
                this waits up to wait_seconds for another session's to end, and names the holder when it does not. \
                The first lease of a session starts with a snapshot of the machine's disks. The person can pause it \
                from the machine's window.
                """,
            inputSchema: object(
                [
                    "vm": vm, "minutes": integer("Default 30.", MachineLease.minutes),
                    "wait_seconds": integer("Default 0.", 0...30),
                ], required: ["vm"]),
            annotations: annotations(readOnly: false)),
        MCPTool(
            name: "control_release", title: "Give a virtual machine's lease back",
            description:
                "Ends this session's lease of the machine, so that another session or the person can drive it.",
            inputSchema: object(["vm": vm], required: ["vm"]),
            annotations: annotations(readOnly: false)),
        MCPTool(
            name: "vm_sign_in", title: "Sign in to a virtual machine",
            description: """
                Types the account's password, which OSMates keeps in the Keychain, at a macOS or Windows machine's \
                login or lock screen, and reports whether the guest agent then sees the account signed in. The \
                password never appears in a result. Nothing is typed when the account is already signed in. On \
                Windows it types once the login screen's password box has the keyboard, which can take up to a \
                minute after a slow start. macOS does not tell whether its screen is locked: look at the screen, and \
                pass locked when it shows the lock screen.
                """,
            inputSchema: object(
                [
                    "vm": vm,
                    "locked": boolean("The screen shows the lock screen, for a guest that cannot tell. Default false."),
                ], required: ["vm"]), annotations: annotations(readOnly: false)),
        MCPTool(
            name: "vm_resize", title: "Resize a virtual machine's display",
            description: """
                Changes the size of a machine's display in pixels, and a Windows or Linux machine's scale, 1 for \
                100% or 2 for 200%. A running Windows machine shows the size within a second at a user's desktop or \
                its lock screen; at the login screen or a User Account Control prompt it waits for the desktop, and it \
                draws at a new scale from the next sign-in. A Linux X11 desktop changes its mode and keeps one scale; \
                GNOME, Plasma and Hyprland take both, for each display; a Linux console keeps its own, with bars \
                around it; a macOS machine keeps the scale its window gave it. A stopped machine starts with the new \
                display 0; one after it takes its window's size again at the next start. The result says whether the \
                display shows it, or what it waits for. Coordinates are of the new size: take a new screenshot.
                """,
            inputSchema: object(
                [
                    "vm": vm,
                    "width": integer(
                        """
                        Pixels, a multiple of 8 for Linux and on the OSMates engine, at most 4088 there; for Windows \
                        8184, and 16777216 pixels in all; on the OSMates engine at least 640, and for Windows \
                        at least 1024 times the scale.
                        """, 320...8192),
                    "height": integer(
                        """
                        Pixels; for Linux and on the OSMates engine at most 4095, even for Linux at scale 2; for \
                        Windows 8184; on the OSMates engine at least 480, and for Windows at least 720 times the scale.
                        """, 320...8192),
                    "scale": integer("Windows and Linux: 1 for 100%, 2 for 200%; default the machine's.", 1...2),
                    "display": display,
                ], required: ["vm", "width", "height"]),
            annotations: annotations(readOnly: false)),
        MCPTool(
            name: "vm_apps_only", title: "Show a Windows machine's apps alone",
            description: """
                On, a running Windows machine on the OSMates engine shows each window of its apps as a Mac window of \
                its own, without its desktop; off shows the desktop again. The result says why when it can't.
                """,
            inputSchema: object(
                ["vm": vm, "on": boolean("True for the apps alone, false for the desktop.")], required: ["vm", "on"]),
            annotations: annotations(readOnly: false)),
        MCPTool(
            name: "vm_logs", title: "Read a virtual machine's logs",
            description: """
                Returns the end of a machine's log: console (what the guest wrote to its serial console), worker \
                (what OSMates logged while running it), events, or egress (what its filter decided while its network \
                access was limited, also by the identifier of a machine since deleted, as vm_run's), at most 32 KiB.
                """,
            inputSchema: object(
                [
                    "vm": vm, "source": string("Default console.", MachineLogSource.allCases.map(\.rawValue)),
                    "max_bytes": integer("Default 16384.", 1...maximumLog),
                ], required: ["vm"]),
            annotations: annotations(readOnly: true)),
        MCPTool(
            name: "vm_events", title: "List virtual machine events",
            description: """
                Lists what happened to machines, oldest first, each with a number: creations starting, interrupted \
                or ending in a machine, deletions, state changes, suspended among them, resumes from saved memory, \
                discarded suspensions, the guest agent connecting, updating to the app's build, failing to update or \
                no longer answering, an unresponsive guest, the login screen, sign-ins, locking, system prompts such \
                as User Account Control, shares the guest does not see, the display showing a new size, after which \
                coordinates are of that size, disk compaction and growth, the system volume growing or not, the disk \
                image's piece count, destinations the network access refused, changes of that access, and USB \
                attaches, detaches and refusals. At most 100 events a call: pass after to get only newer events, and \
                wait_seconds to wait for one.
                """,
            inputSchema: object(
                [
                    "vm": string(
                        "Only this machine's events, by its name or identifier, also once vm_list no longer shows it."),
                    "after": integer("Only events numbered higher.", 0...Int(Int32.max)),
                    "wait_seconds": integer("How long to wait for a new event; default 0.", 0...30),
                ]),
            annotations: annotations(readOnly: true)),
    ]

    private static let snapshotTools: [MCPTool] = [
        MCPTool(
            name: "vm_snapshot", title: "Snapshot a virtual machine",
            description: """
                Snapshots a machine's disk, and its memory with include_memory, so that vm_revert can return to it. \
                Your session's first change of the machine already took one, which undoes your session; take one only \
                of a state you mean to return to. The machine's policy keeps the newest of agents' snapshots, 5 \
                unless the person chose another number, and deletes older ones. A running machine keeps running, on \
                either engine; a suspended one's memory is its suspension's. The memory of a Linux machine whose guest \
                has no driver for its USB controller is refused before anything is saved; the refusal says why.
                """,
            inputSchema: object(
                [
                    "vm": vm, "name": string("Defaults to the time."),
                    "include_memory": boolean("Save memory too, so that reverting resumes the machine; default false."),
                    "force": boolean("Go ahead even if it may stall Windows; default false."),
                    "wait_seconds": waitSeconds,
                ], required: ["vm"]),
            annotations: annotations(readOnly: false), supportsTasks: true),
        MCPTool(
            name: "vm_snapshots", title: "List a virtual machine's snapshots",
            description: """
                Lists a machine's snapshots, oldest first: identifier, name, contents, date, why it was taken and \
                whether it is kept. OSMates takes some itself: before your first change of a machine in this \
                session, before a revert, before its first start on another version of OSMates, and before it \
                installs new Windows drivers. Name a snapshot by its identifier when names repeat.
                """,
            inputSchema: object(["vm": vm], required: ["vm"]), annotations: annotations(readOnly: true)),
        MCPTool(
            name: "vm_revert", title: "Revert a virtual machine to a snapshot",
            description: """
                Returns a machine to a snapshot, as a job. Everything the machine wrote since the snapshot is lost. \
                A running machine is turned off without shutting down, so writes to shared folders it hadn't \
                finished are lost too. A snapshot with memory resumes the machine where it was, with the processors, memory and display it \
                had then. OSMates first snapshots the machine as it is, unless its policy says not to; the result \
                names that snapshot.
                """,
            inputSchema: object(
                ["vm": vm, "snapshot": string("The snapshot's name or identifier."), "wait_seconds": waitSeconds],
                required: ["vm", "snapshot"]),
            annotations: annotations(readOnly: false, destructive: true), supportsTasks: true),
    ]

    private static let commandProperties: [String: JSONValue] = [
        "argv": strings("The program and its arguments. No shell interprets them: pass [\"sh\", \"-c\", \"...\"]."),
        "user": string("The guest account to run as; default root; in Windows only with desktop."),
        "cwd": string("Working directory; default the account's home, C:\\, or the user's profile with desktop."),
        "env": environment,
        "timeout_seconds": integer("Killed after this long; default 600, none in the background.", 1...3600),
        "desktop": boolean(
            "Run as the user signed in at the screen, on their desktop; user then names the account expected there. "
                + "Default false."),
        "architecture": string("Which code of a program built for several architectures runs.", ["arm64", "x64"]),
    ]

    private static let guestTools: [MCPTool] = [
        MCPTool(
            name: "vm_exec", title: "Run a program in a virtual machine",
            description: """
                Runs a program in a running machine as a job and returns its exit status and output, up to 16 KiB of \
                each stream; job_output reads the rest. It runs as root unless user names another account, with \
                desktop as the user at the screen, and otherwise in Windows as LocalSystem. With desktop and \
                background it opens an app on the user's desktop that job_cancel ends with what it started. A \
                credential the person granted is in its variable as a placeholder, which OSMates replaces with the \
                value on requests to the credential's hosts; vm_info lists them.
                """,
            inputSchema: object(
                commandProperties.merging([
                    "vm": vm, "stdin": string("Text for standard input."),
                    "background": boolean("Return the job at once, for a server or a build; default false."),
                    "wait_seconds": waitSeconds,
                ]) { _, new in new }, required: ["vm", "argv"]),
            annotations: annotations(readOnly: false, destructive: true, openWorld: true), supportsTasks: true),
        MCPTool(
            name: "vm_read_file", title: "Read a file in a virtual machine",
            description: """
                Reads a file in a running machine from offset, up to max_bytes, in whole characters. Text comes back \
                as text; other bytes as base64. nextOffset is where the next read starts; vm_pull copies larger \
                files and folders to the Mac.
                """,
            inputSchema: object(
                [
                    "vm": vm, "path": string("Absolute path in the guest, such as /etc/hosts or C:\\Windows\\win.ini."),
                    "offset": integer("Where to start, in bytes; default 0.", 0...(1 << 53) - 1),
                    "max_bytes": integer("Default 32768; vm_pull copies more.", 1...maximumFileLimit),
                ], required: ["vm", "path"]),
            annotations: annotations(readOnly: true)),
        MCPTool(
            name: "vm_write_file", title: "Write a file in a virtual machine",
            description: """
                Creates or replaces a file in a running machine with content, at most 1 MiB, and verifies it by its \
                SHA-256. In Linux and macOS the file belongs to root unless owner names another account. vm_push \
                copies larger files and folders from the Mac.
                """,
            inputSchema: object(
                [
                    "vm": vm, "path": string("Absolute path in the guest."), "content": string("The file's content."),
                    "encoding": string("How content is written; default utf-8.", ["utf-8", "base64"]),
                    "mode": string("Octal permissions such as 0644 (the default)."),
                    "owner": string("The guest account that owns the file."),
                ], required: ["vm", "path", "content"]),
            annotations: annotations(readOnly: false, destructive: true)),
        MCPTool(
            name: "vm_read_clipboard", title: "Read a virtual machine's clipboard",
            description: """
                Reads the clipboard of the user signed in at a running Windows, macOS or Linux machine's screen: \
                text, the first 32 KiB of it with its full length; an image, scaled as screen_capture scales one; or \
                the paths of files. A Linux machine's holds text only. It never reads the Mac's pasteboard, and \
                withholds what was pasted from the Mac and what a program marked as concealed.
                """,
            inputSchema: object(
                [
                    "vm": vm,
                    "part": string("Which part to read; default all it holds.", ClipboardPart.allCases.map(\.rawValue)),
                    "max_long_edge": maxLongEdge, "format": string("Default png.", ["png", "jpeg"]),
                ], required: ["vm"]),
            annotations: annotations(readOnly: true)),
        MCPTool(
            name: "vm_write_clipboard", title: "Write a virtual machine's clipboard",
            description: """
                Puts text, a PNG image or both on the clipboard of the user signed in at a running Windows, macOS or \
                Linux machine's screen, for a program there to paste; a Linux machine's takes text only. It never \
                touches the Mac's pasteboard; whether the guest's clipboard is shared with the Mac is the person's \
                setting.
                """,
            inputSchema: object(
                [
                    "vm": vm, "text": string("Text to put on the clipboard."),
                    "image": string("A PNG image, in base64."),
                ], required: ["vm"]),
            annotations: annotations(readOnly: false, destructive: true)),
        MCPTool(
            name: "vm_push", title: "Copy from the Mac into a virtual machine",
            description: """
                Copies a file or a folder from this Mac into a running machine, as a job with progress, and verifies \
                a file by its SHA-256. A guest_path that ends with a separator, or is a folder, receives the item \
                under its own name.
                """,
            inputSchema: object(
                [
                    "vm": vm, "host_path": string("An absolute path on this Mac."),
                    "guest_path": string("An absolute path in the guest."),
                    "owner": string("The guest account that owns what is copied; default root."),
                    "wait_seconds": waitSeconds,
                ], required: ["vm", "host_path", "guest_path"]),
            annotations: annotations(readOnly: false, destructive: true), supportsTasks: true),
        MCPTool(
            name: "vm_pull", title: "Copy from a virtual machine to the Mac",
            description: """
                Copies a file or a folder from a running machine to this Mac, as a job with progress, and verifies a \
                file by its SHA-256. A host_path that is a folder receives the item under its own name. What arrives \
                is quarantined, as a download is.
                """,
            inputSchema: object(
                [
                    "vm": vm, "guest_path": string("An absolute path in the guest."),
                    "host_path": string("An absolute path on this Mac."), "wait_seconds": waitSeconds,
                ], required: ["vm", "guest_path", "host_path"]),
            annotations: annotations(readOnly: false, destructive: true), supportsTasks: true),
        MCPTool(
            name: "vm_run", title: "Run a program in a throwaway clone",
            description: """
                Clones a machine (or one of its snapshots), starts the clone, copies files in, runs the program, \
                copies files out whether it succeeded or not, and deletes the clone whatever happens; a clone the \
                person took control of stays until they give it back, close its window or stop it. Returns the \
                exit status and output like vm_exec. With desktop, a clone at its login screen is signed in first with the \
                source's password. The source machine is not changed. A macOS clone waits while two macOS machines \
                run.
                """,
            inputSchema: object(
                commandProperties.merging([
                    "source": string("The machine to clone; default the template for agents."),
                    "snapshot": string("A snapshot of it to clone instead."),
                    "copy_in": copies, "copy_out": copiesOut, "queue": queue, "wait_seconds": waitSeconds,
                    "workspace": object(
                        [
                            "host_path": string("A folder on this Mac, a git work tree's top or any other."),
                            "guest_path": string(
                                "Where it goes in the guest; default the account's home and the folder's name."),
                            "diff_path": string(
                                "Where the patch goes on this Mac; default "
                                    + "~/Library/Application Support/OSMates/Workspaces."),
                        ], required: ["host_path"],
                        description: "Copied in before copy_in; its diff comes out after copy_out."),
                ]) { _, new in new }, required: ["argv"]),
            annotations: annotations(readOnly: false, openWorld: true), supportsTasks: true),
        MCPTool(
            name: "vm_workspace_push", title: "Copy a folder into a virtual machine as its workspace",
            description: """
                Copies a folder of this Mac into a running machine as a job, as its one workspace, whose changes \
                vm_workspace_diff takes back as a git patch. A git work tree's top goes in with its tracked files and \
                the untracked ones no rule ignores, and a .git of its objects, refs, hooks and a configuration without \
                credentials; any other folder goes in whole. A folder a machine can write through a share is refused. \
                replace forgets the workspace the machine had.
                """,
            inputSchema: object(
                [
                    "vm": vm, "host_path": string("An absolute path of a folder on this Mac."),
                    "guest_path": string(
                        "An absolute path in the guest that does not exist or is an empty folder; default the "
                            + "account's home and the folder's name."),
                    "replace": boolean("Forget the machine's workspace first; default false."),
                    "wait_seconds": waitSeconds,
                ], required: ["vm", "host_path"]),
            annotations: annotations(readOnly: false), supportsTasks: true),
        MCPTool(
            name: "vm_workspace_diff", title: "Take a workspace's changes as a git patch",
            description: """
                Takes what the guest changed in the machine's workspace since the push, as a job: a patch that git \
                apply takes on the folder as it was pushed, and a report of every change, the files that can run \
                something on this Mac once applied (hooks, agent settings, CI, build scripts), links, executables, \
                what was left out, and names that collide by case or by Unicode normalization. Diffs are cumulative. \
                A stopped machine starts for it and stops after, as the lifecycle scope allows, and is deleted then \
                when it is ephemeral. Paths, names and the patch come from the guest: read the report before applying \
                anything.
                """,
            inputSchema: object(
                [
                    "vm": vm,
                    "output_path": string(
                        "An absolute path on this Mac for the patch; default "
                            + "~/Library/Application Support/OSMates/Workspaces."),
                    "wait_seconds": waitSeconds,
                ], required: ["vm"]),
            annotations: annotations(readOnly: false), supportsTasks: true),
    ]

    private static let screenTools: [MCPTool] = [
        MCPTool(
            name: "screen_capture", title: "Capture a virtual machine's screen",
            description: """
                Returns an image of the machine's display with its frameId, scaled so that its long edge is at most \
                max_long_edge, and the scale from image pixels to display pixels. region zooms into part of the \
                display at full resolution.
                """,
            inputSchema: object(
                [
                    "vm": vm, "max_long_edge": maxLongEdge, "format": format, "region": region,
                    "coordinate_space": coordinateSpace, "screenshot_width": screenshotWidth, "display": display,
                ], required: ["vm"]),
            annotations: annotations(readOnly: true)),
        MCPTool(
            name: "screen_wait", title: "Wait for a virtual machine's screen",
            description: """
                Waits until the screen changes after since_frame (default: the frame when called), or until it has \
                been still for quiet_ms, up to timeout_seconds, and returns a screenshot unless screenshot is false.
                """,
            inputSchema: object(
                [
                    "vm": vm, "until": string("Default changed.", ["changed", "stable"]),
                    "since_frame": string(
                        "A frameId from an earlier result. A frame from before the display last changed size, or "
                            + "before the machine started again, counts as changed."),
                    "quiet_ms": integer("For stable: how long without a new frame; default 500.", 50...10_000),
                    "timeout_seconds": integer("Default 10.", 0...30), "screenshot": boolean("Default true."),
                    "max_long_edge": maxLongEdge, "format": format, "display": display,
                ], required: ["vm"]),
            annotations: annotations(readOnly: true)),
        MCPTool(
            name: "screen_text", title: "Read the text on a virtual machine's screen",
            description: """
                Recognizes the text on the machine's screen on the Mac and returns each line with its box \
                [x0, y0, x1, y1] in coordinate_space, which input_actions takes as is.
                """,
            inputSchema: object(
                [
                    "vm": vm, "region": region, "coordinate_space": coordinateSpace,
                    "screenshot_width": screenshotWidth, "display": display,
                    "min_confidence": ["type": "number", "description": "From 0 to 1; default 0.3."],
                ], required: ["vm"]),
            annotations: annotations(readOnly: true)),
        MCPTool(
            name: "input_actions", title: "Use a virtual machine's keyboard and pointer",
            description: """
                Performs keyboard and pointer actions in order, stops at the first that fails, and says whether the \
                screen changed. Pass the frameId of the coordinates' screenshot as frame_id; without it the call \
                holds to the display it finds first. Actions take the names and arguments of Anthropic's, OpenAI's \
                and Gemini's computer tools; action lists the names. Key names follow xdotool, browsers and those \
                tools: Return, ENTER, ctrl, CMD, super, Page_Up, ARROWLEFT, and the W3C codes of keys a US keyboard \
                lacks: IntlBackslash, IntlYen, IntlRo, Lang1, Lang2. Keys go as named, whatever the window's \
                shortcuts; a letter or digit with ctrl, alt or win on Windows, or cmd or ctrl on macOS, follows the \
                guest's layout. Text types on the guest's layout; type_text pastes what it cannot. Keys and buttons \
                a session holds go up when it ends. A click, scroll or key of the person in the machine's window \
                pauses this session.
                """,
            inputSchema: object(
                [
                    "vm": vm,
                    "actions": [
                        "type": "array", "minItems": 1, "items": actionSchema,
                        "description": .string(
                            "A call types at most 30 seconds of keys, counted at the keyboard's pace, and 27 when it "
                                + "also moves the pointer."),
                    ],
                    "frame_id": string(
                        "The frameId of the screenshot the coordinates come from, such as 5e0c9b21-1287. A pointer "
                            + "action is refused once the display has shown another size, or the machine started "
                            + "again, since that frame."),
                    "coordinate_space": coordinateSpace, "screenshot_width": screenshotWidth,
                    "screenshot_after": boolean("Return a screenshot taken after the actions."),
                    "max_long_edge": maxLongEdge, "format": format, "display": inputDisplay,
                ], required: ["vm", "actions"]),
            annotations: annotations(readOnly: false, destructive: true, openWorld: true)),
        MCPTool(
            name: "type_text", title: "Type text in a virtual machine",
            description: """
                Types text into the focused field as keys, about 40 characters a second and at most 30 seconds of \
                them a call, or by pasting it; method says which.
                """,
            inputSchema: object(
                [
                    "vm": vm, "text": string("The text."),
                    "method": string(
                        "keys: keystrokes on the guest's layout, refusing with nothing typed what it cannot type or "
                            + "anything under a macOS input method. paste: the guest's clipboard and paste shortcut, "
                            + "for any layout and characters; needs a signed-in user and, in macOS or Windows, the "
                            + "guest agent. auto (default): keys for what fits in 30 seconds, paste for what is longer "
                            + "or the layout cannot type.", ["auto", "keys", "paste"]),
                    "submit": boolean("Press Return after the text; default false."),
                ], required: ["vm", "text"]),
            annotations: annotations(readOnly: false, destructive: true, openWorld: true)),
    ]

    private static let elementTimeout = integer("Seconds the guest may take; default 5.", 1...20)

    private static let elementTools: [MCPTool] = [
        MCPTool(
            name: "screen_elements", title: "List the controls on a virtual machine's screen",
            description: """
                Lists the controls of a guest's windows, through UI Automation in Windows, AX in macOS and AT-SPI on a \
                Linux desktop, one line per element indented by depth: its role, name, value, ref, box [x0, y0, x1, \
                y1] in coordinate_space, states and actions. Each read gives new refs, which act with element_action \
                until their element changes or goes or they expire; boxes go to input_actions as they are. A User \
                Account Control prompt or a locked screen fails the call. macOS asks a person once to allow OSMates \
                Agent, and clones of the machine keep it; until then the call fails saying so while macOS shows its \
                request on the machine's screen, which you leave to the person: do not click or type into it. GTK 4 \
                and some Wayland desktops lack boxes.
                """,
            inputSchema: object(
                [
                    "vm": vm,
                    "scope": string(
                        "focused (default): the window with the focus and its menus and popups. screen: every window "
                            + "front to back. element: the subtree of ref.",
                        ["focused", "screen", "element"]),
                    "ref": string("With scope element: the ref whose subtree to read."),
                    "max_depth": integer("Default 30. With mode skeleton default 3, at most 99.", 1...100),
                    "max_elements": integer("Every element read counts, also unlisted ones; default 500.", 1...2000),
                    "include_offscreen": boolean("List elements scrolled or collapsed out of view; default false."),
                    "mode": string(
                        "full (default): every element listed. interactive: windows, the focused element and the "
                            + "elements that take an action other than focus and scroll_into_view, nested as they "
                            + "sit. skeleton: max_depth levels, 3 by default, each element with its count of "
                            + "children; read further with scope element and its ref.",
                        AccessibilityReadMode.allCases.map(\.rawValue)),
                    "since": string(
                        "A readId this session got: list only the elements added, removed or changed since then, "
                            + "read again with that read's scope, mode and limits, so leave those out. Unchanged "
                            + "elements keep their earlier refs. A machine keeps its last 8 reads, until 10 minutes "
                            + "pass without an element request."),
                    "coordinate_space": coordinateSpace, "screenshot_width": screenshotWidth,
                    "timeout_seconds": elementTimeout,
                ], required: ["vm"]),
            annotations: annotations(readOnly: true)),
        MCPTool(
            name: "element_action", title: "Act on a control of a virtual machine",
            description: """
                Acts on an element by a ref from screen_elements, through UI Automation in Windows, AX in macOS and \
                AT-SPI on a Linux desktop, without keys or clicks: invoke presses a button or a menu item, or else \
                toggles, selects or expands it; toggle, expand, collapse and select use their own pattern; set_value \
                puts value in a field, or a number in a slider; focus gives it the keyboard focus; scroll_into_view \
                scrolls it into view. It says whether the effect was verified, and shows the element after. A ref \
                whose element changed or went fails as stale: read the elements again.
                """,
            inputSchema: object(
                [
                    "vm": vm, "ref": string("A ref from screen_elements, such as kqzxw41."),
                    "action": string(
                        "What to do.", ElementActionKind.allCases.map(\.toolName)),
                    "value": string("For set_value: the text, or the number."),
                    "coordinate_space": coordinateSpace, "screenshot_width": screenshotWidth,
                    "timeout_seconds": elementTimeout,
                ], required: ["vm", "ref", "action"]),
            annotations: annotations(readOnly: false, destructive: true, openWorld: true)),
    ]

    private static let jobTools: [MCPTool] = [
        MCPTool(
            name: "job_status", title: "Follow a job",
            description: """
                Reports a job's state and progress, waiting up to wait_seconds for it to end, and returns its result \
                once it has. Jobs are kept for an hour after they end.
                """,
            inputSchema: object(
                [
                    "job": string("The job's id, such as job-1a2b3c4d5e6f."),
                    "wait_seconds": integer("Default 0.", 0...30),
                ],
                required: ["job"]),
            annotations: annotations(readOnly: true)),
        MCPTool(
            name: "job_output", title: "Read a job's output",
            description: """
                Reads a program's standard output or error from a job, from offset, while it runs or after it ended, \
                in whole characters; nextOffset is where the next read starts, and any offset can be read again. \
                wait_seconds waits for output that has not come yet.
                """,
            inputSchema: object(
                [
                    "job": string("The job's id."), "stream": string("Default stdout.", ["stdout", "stderr"]),
                    "offset": integer("Default 0.", 0...Int(Int32.max)),
                    "max_bytes": integer("Default 32768.", 1...outputLimit),
                    "wait_seconds": integer("Default 0.", 0...30),
                ], required: ["job"]),
            annotations: annotations(readOnly: true)),
        MCPTool(
            name: "job_cancel", title: "Cancel a job",
            description: "Stops a job; a program it runs is killed.",
            inputSchema: object(["job": string("The job's id.")], required: ["job"]),
            annotations: annotations(readOnly: false, destructive: true)),
    ]

    private static let point: JSONValue = [
        "type": "array", "items": ["type": "number"], "minItems": 2, "maxItems": 2, "description": "[x, y]",
    ]

    private static let actionSchema: JSONValue = object(
        [
            "action": string(
                "What to do, by the name Anthropic's computer toolset, OpenAI's computer tool or Gemini's computer use "
                    + "gives it, with that tool's arguments: key with repeat, clicks with modifier text, click with "
                    + "button, drag with path, scroll with scroll_x and scroll_y or with direction and "
                    + "magnitude_in_pixels, keypress with keys, type with press_enter.",
                InputVocabulary.actions),
            "text": string("Text to type, keys to press (ctrl+c), or modifiers held during a click or scroll."),
            "coordinate": point, "start_coordinate": point,
            "x": ["type": "number"], "y": ["type": "number"],
            "start_x": ["type": "number"], "start_y": ["type": "number"],
            "end_x": ["type": "number"], "end_y": ["type": "number"],
            "destination_x": ["type": "number"], "destination_y": ["type": "number"],
            "path": [
                "type": "array",
                "items": object(["x": ["type": "number"], "y": ["type": "number"]], required: ["x", "y"]),
            ],
            "button": string(
                "Default left. back and forward work on Windows machines only.",
                ["left", "right", "wheel", "middle", "back", "forward"]),
            "keys": strings("Keys pressed together, or modifiers held during a pointer action."),
            "key": string("One key."),
            "repeat": integer("Times to press the keys; default 1.", 1...100),
            "scroll_direction": string("Scroll direction.", ["up", "down", "left", "right"]),
            "direction": string("Scroll direction.", ["up", "down", "left", "right"]),
            "scroll_amount": integer("Wheel notches.", 1...1000),
            "scroll_x": [
                "type": "number",
                "description":
                    "Pixels to scroll right, 100 a wheel notch; a guest that scrolls by parts of a notch gets the part.",
            ],
            "scroll_y": [
                "type": "number",
                "description":
                    "Pixels to scroll down, 100 a wheel notch; a guest that scrolls by parts of a notch gets the part.",
            ],
            "magnitude_in_pixels": ["type": "number"], "magnitude": ["type": "number"],
            "duration": ["type": "number", "description": "Seconds, at most 300."],
            "seconds": ["type": "number"],
            "press_enter": boolean("Press Return after typing."),
            "clear_before_typing": boolean("Select and delete first."),
            "region": region,
            "display": integer("This action's display; default the call's.", 0...(DisplaySpec.counts.upperBound - 1)),
            "to_display": integer(
                "A drag's end display, which its points after the first are on; default its display.",
                0...(DisplaySpec.counts.upperBound - 1)),
        ], required: ["action"])
}
