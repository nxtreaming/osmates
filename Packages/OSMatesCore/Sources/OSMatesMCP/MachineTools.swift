import Foundation
import OSMatesApplication
import OSMatesDomain

extension VirtualMachineToolbox {
    func listMachines(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let includeStopped = arguments["include_stopped"]?.boolValue ?? false
        let listing = try await service.library()
        // A suspended machine is not running, and resumes where it was (ADR-0064).
        let listed = listing.machines.filter {
            includeStopped || !$0.status.state.isFinal || $0.status.state == .suspended
        }
        let machines = listed.map(\.status)
        let access = await accessLines(for: machines)
        var lines = listed.map { listed in
            let machine = listed.status
            let display =
                machine.display.map { ", display \($0.width) x \($0.height) at scale \($0.scale)" } ?? ", no display"
            let reason =
                switch machine.state {
                case .paused: machine.detail.map { " (\($0))" } ?? ""
                case .starting: machine.startWait.map { " (\($0.summary))" } ?? ""
                case .suspended: machine.suspension.map { " (memory \($0.summary))" } ?? ""
                case .offline: machine.detail.map { " (\($0))" } ?? ""
                default: ""
                }
            let compaction = listed.compaction.map { ", compacting its disk (job \($0))" } ?? ""
            let template = listed.configuration?.isTemplate == true ? ", a template" : ""
            let allowed = access[machine.id].map { "; \($0)" } ?? ""
            let hostName = machine.hostName.flatMap { $0 == machine.name ? nil : "host name \($0), " } ?? ""
            return
                "\(machine.name) (\(hostName)\(machine.id)): \(machine.state.rawValue)\(reason)\(display)\(template)"
                + "\(compaction)\(allowed)"
        }
        lines += listing.creations.map { GuestData.text(Self.describe($0)) }
        // Every template, stopped as each is, so that the agent knows what vm_clone makes machines from (ADR-0161).
        let templates = listing.templates
        lines += templates.map { Self.describe($0, cloneWith: "vm_clone") }
        // A failure's guest words are marks in both forms (ADR-0102).
        return MCPToolResult(
            content: [.text(lines.isEmpty ? "No virtual machines." : lines.joined(separator: "\n"))],
            structuredContent: [
                "machines": try GuestData.json(machines, marking: []),
                "creations": try GuestData.json(listing.creations, marking: []),
                "templates": try GuestData.json(templates, marking: []),
            ])
    }

    // One line a template: its system, disk and the machines made from it, those of an earlier state of it apart.
    public static func describe(_ template: TemplateMachine, cloneWith clone: String) -> String {
        let current = template.machines.filter(\.current).map(\.name)
        let earlier = template.machines.filter { !$0.current }.map(\.name)
        return "Template \(template.name) (\(template.id)): \(template.operatingSystem.spoken), "
            + "\(template.diskSize >> 30) GiB disk, since "
            + "\(template.since.formatted(.iso8601)); \(clone) makes a machine from it."
            + (current.isEmpty ? "" : " Made from it: \(current.joined(separator: ", ")).")
            + (earlier.isEmpty ? "" : " Made from it before it last changed: \(earlier.joined(separator: ", ")).")
    }

    public static func describe(_ creation: CreationStatus) -> HostText {
        switch creation.state {
        case .inProgress(let step, let job):
            HostText(
                host: "\(creation.name) (\(creation.id)): creating, \(step.description.lowercased())"
                    + (creation.pauseReason.map { ", paused: \($0)" } ?? "") + (job.map { ", job \($0)" } ?? ""))
        case .interrupted(let interruption):
            "\(host: creation.name) (\(host: creation.id.description)): interrupted: \(interruption) Resume it with "
                + "vm_create and resume, or delete it with vm_delete."
        }
    }

    // vm_info says what the bundle and snapshots take; the info resource does not count them (ADR-0124).
    func machineInfo(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let info = try await agentInfo(of: try Self.string(arguments, "vm"), includingSpace: true)
        return try Self.infoResult(
            info, acceleratedGraphicsRefusal: try await Self.acceleratedGraphicsRefusal(of: info, service: service))
    }

    // Why this Mac starts a machine with 3D on on the 2D GPU, which `vm info` and `vm_info` say: its macOS lacks
    // Apple Virtualization's (ADR-0221), or a Windows machine's GPU skews its surfaces (ADR-0193, amendment of
    // 2026-11-15); nil for any other machine.
    public static func acceleratedGraphicsRefusal(of info: MachineInfo, service: any VirtualMachineService)
        async throws -> AcceleratedGraphicsError?
    {
        guard let machine = info.configuration, machine.hasAcceleratedGraphics else { return nil }
        if machine.operatingSystem == .windows {
            return try await service.resourceLimits(of: info.status.name).windowsAcceleratedGraphicsRefusal
        }
        guard
            let feature = MachineCapability.acceleratedGraphics.macOSFeature(
                engine: machine.engine, system: machine.operatingSystem)
        else { return nil }
        return try await service.resourceLimits(of: info.status.name).macOS.has(feature) ? nil : .needsMacOS
    }

    // An agent learns no name of the Mac's sound devices or cameras, from vm_info or the info resource (ADR-0099 point
    // 13, ADR-0198).
    func agentInfo(of name: String, includingSpace: Bool = false) async throws -> MachineInfo {
        var info = try await service.info(of: name, includingSpace: includingSpace)
        info.sound = info.sound?.withoutMacDevices
        info.camera = info.camera?.withoutMacDevices
        info.configuration?.camera?.device = nil
        return info
    }

    // A failed or suspended machine names the calls that recover it, as an error result does, and its status holds
    // the error object (ADR-0104, ADR-0169). The guest's values are inline marks in the text and wrapped in the JSON,
    // each form within the budget (ADR-0102).
    public static func infoResult(_ info: MachineInfo, acceleratedGraphicsRefusal: AcceleratedGraphicsError? = nil)
        throws -> MCPToolResult
    {
        var text = describe(info, namesMacDevices: false, acceleratedGraphicsRefusal: acceleratedGraphicsRefusal)
        let content = try GuestData.json(info)
        if let failure = info.status.lastFailure {
            let steps = failure.actions.compactMap(MCPRecovery.sentence(for:))
            if !steps.isEmpty {
                text += "\n\(host: steps.joined(separator: " "))"
            }
        }
        // A machine over its memory budget names the stop that gives the memory back (ADR-0149).
        if let steps = info.memory?.actions(for: info.status.name).compactMap(MCPRecovery.sentence(for:)),
            !steps.isEmpty
        {
            text += "\n\(host: steps.joined(separator: " "))"
        }
        var quotes = GuestMarkup.Budget()
        var json = GuestMarkup.Budget()
        return MCPToolResult(
            content: [.text(GuestData.text(text, budget: &quotes))],
            structuredContent: GuestData.bounded(content, budget: &json))
    }

    public static func describe(_ processor: ProcessorModel) -> String {
        "Processor: \(processor.name) by \(processor.manufacturer), \(processor.clockSpeed) MHz, ID "
            + String(format: "%08X", processor.midr) + "."
    }

    // What Windows was installed with, as OSMates chose it at creation; the agent's line says what Windows reports now
    // (ADR-0115).
    static func describe(_ setup: WindowsSetup) -> String {
        let edition =
            setup.isUpgrade
            ? "\(setup.editionName), chosen at creation, from \(WindowsEdition.name(of: setup.imageEditionID)) upgraded at "
                + "its first sign-in"
            : "\(setup.editionName), chosen at creation"
        let keyboards = setup.keyboards.map { pair in
            let identifier = WindowsKeyboards.keyboardIdentifier(of: pair)
            return WindowsKeyboards.keyboard(identifier).map { "\($0.name) (\(identifier))" } ?? identifier
        }
        return "Windows: \(edition)" + (setup.build.map { ", build \($0)" } ?? "") + "; language \(setup.language), "
            + "region \(setup.region), keyboards \(keyboards.joined(separator: ", ")), time zone \(setup.timeZone)."
    }

    // The build in firmware.fd, and the one a new machine gets when the cache has another (ADR-0172).
    static func describeFirmware(of machine: MachineDetails, in info: MachineInfo) -> String? {
        if let job = info.firmwareUpdate {
            return "Its firmware is being updated (job \(job)); wait for it or cancel it."
        }
        let offered = info.firmwareOffered.map { "; a new machine gets EDK2 \($0)" } ?? ""
        if let firmware = machine.firmware {
            return "Firmware: EDK2 \(firmware.version)\(offered)."
        }
        return offered.isEmpty ? nil : "Firmware: an unrecorded build\(offered)."
    }

    // `vm info` names the Mac's sound devices; `vm_info` says the Mac's default output and input.
    // What the guest says is a guest piece; the CLI shows it escaped, `osmates mcp` marked (ADR-0102).
    public static func describe(
        _ info: MachineInfo, namesMacDevices: Bool = false, acceleratedGraphicsRefusal: AcceleratedGraphicsError? = nil
    ) -> HostText {
        var lines: [HostText] = [
            "\(host: info.status.name) (\(info.status.id)) is \(host: state(of: info.status))."
        ]
        if let suspension = info.status.suspension, info.status.state == .suspended {
            lines.append(HostText(host: describe(suspension, of: info.status.name)))
        }
        if let wait = info.status.startWait {
            lines.append("\(wait).")
        }
        if let failure = info.status.lastFailure {
            lines.append("Its last start failed: " + failure.text)
        }
        if let hostName = info.configuration?.hostName {
            lines.append("Its host name is \(host: hostName).")
        }
        if let machine = info.configuration {
            lines.append(
                HostText(
                    host: "\(machine.operatingSystem.rawValue), \(machine.cpuCount) CPUs, "
                        + "\(machine.memorySize >> 30) GiB memory, \(machine.diskSize >> 30) GiB disk, account "
                        + (machine.account.user.isEmpty ? "not known yet" : machine.account.user)
                        + (machine.source.map { ", from \($0.location ?? $0.image)" } ?? "") + "."))
            if let imported = machine.imported {
                lines +=
                    ([imported.line] + (imported.identityWarning.map { [$0] } ?? [])
                    + LeftBehind.listed(imported.leftBehindLines)).map { HostText(host: $0) }
            }
            if let windows = machine.source?.windows {
                lines.append(HostText(host: describe(windows)))
            }
            if let locale = machine.source?.macOSLocale {
                lines.append(HostText(host: locale.summary))
            }
            if let locale = machine.source?.linuxLocale {
                lines.append(HostText(host: locale.summary))
            }
            if let disk = info.disk {
                lines.append("Its disk takes \(host: gibibytes(disk.allocated)) of \(disk.size >> 30) GiB on the Mac.")
            }
            for disk in info.dataDisks ?? [] {
                lines.append(
                    HostText(
                        host: "Disk \(disk.number) takes \(DiskGrowth.spoken(disk.allocated)) of "
                            + "\(DiskGrowth.spoken(disk.size)) on the Mac, from \(ImportProblem.shown(disk.from))."))
            }
            if let space = info.space {
                let snapshots =
                    space.snapshots.isEmpty ? "" : ", snapshots \(gibibytes(space.snapshotsTotal.allocated)) GiB of it"
                lines.append(
                    HostText(host: "Its bundle takes \(gibibytes(space.bundle.allocated)) GiB on the Mac\(snapshots)."))
            }
            if let job = info.diskGrowth {
                lines.append("Its disk is growing (job \(job)); wait for it or cancel it.")
            }
            if let volume = info.volume {
                lines.append(
                    info.bundle.map { "Its bundle is \(host: $0), on \(host: volume)." }
                        ?? "Its bundle is on \(host: volume).")
            }
            if let job = info.move {
                lines.append("It is moving to another volume (job \(job)); wait for it or cancel it.")
            }
            if let growth = machine.partitionGrowth {
                lines.append(describe(growth, of: machine))
            }
            if let job = info.compaction {
                lines.append("Its disk image is being compacted (job \(job)); wait for it or cancel it.")
            } else if let disk = info.disk, disk.isFragmented, let extents = disk.layout?.extents {
                let stalls = machine.operatingSystem == .windows && disk.mayStallWindows
                lines.append(
                    "Its disk image is in \(host: extents.formatted(.number.locale(Locale(identifier: "en_US")))) "
                        + "pieces on the Mac, so snapshots and clones pause it longer"
                        + (stalls
                            ? ". While Windows runs, a snapshot, a clone or a snapshot's deletion can stall it, so each "
                                + "is refused unless forced" : "")
                        + ". Run `osmates vm compact \(host: machine.name)` while it is stopped to rewrite it.")
            }
            if let processor = machine.processor {
                lines.append(HostText(host: describe(processor)))
            }
            if let address = info.fixedAddress, let network = machine.daemonNetwork {
                lines.append("Its address on \(host: network.name) is fixed: \(host: address.description).")
            }
            if let interface = info.networkInterface, let network = machine.daemonNetwork {
                lines.append(
                    "\(host: network.name) sends through \(host: interface), whatever route the Mac takes to the "
                        + "internet.")
            }
            if let since = machine.templateSince {
                lines.append(
                    HostText(
                        host: "A template since \(since.formatted(.iso8601)): it never starts or changes, and new "
                            + "machines are clones of it."))
            }
            if let xcode = machine.source?.xcode {
                lines.append(
                    HostText(
                        host: "It has \(xcode.spoken), copied from the Mac's \(xcode.path), and the iOS Simulator, "
                            + "and signs in by itself: xcodebuild test runs on its desktop in a throwaway run."))
            }
            if let origin = machine.origin {
                let made = origin.templateSince == nil ? "Cloned from" : "Made from template"
                lines.append(
                    HostText(
                        host: "\(made) \(origin.name)" + (origin.snapshot.map { " at snapshot \($0)" } ?? "") + ".")
                )
                if let copy = MacICloud.copyNote(machine, forAgent: !namesMacDevices) {
                    lines.append(HostText(host: copy))
                }
            }
            if machine.operatingSystem == .windows {
                lines.append(HostText(host: describeDrivers(of: machine)))
                if let firmware = describeFirmware(of: machine, in: info) {
                    lines.append(HostText(host: firmware))
                }
            }
            if let macOS = machine.macOS {
                lines.append(HostText(host: describe(macOS, snapshots: info.snapshots)))
            }
            if machine.operatingSystem == .macOS,
                let shortfall = MacOSMemoryShortfall(
                    usable: info.agent?.session?.usableMemory, configured: machine.memorySize)
            {
                let wayBack = MacOSMemoryShortfall.wayBack(machine.macOS, in: info.snapshots)
                lines.append(HostText(host: shortfall.text(machine: machine.name, wayBack: wayBack)))
            }
            if let preset = machine.preset {
                lines.append(HostText(host: describe(preset, of: machine)))
            }
            if machine.isEphemeral {
                lines.append("Ephemeral: it is deleted when it stops.")
            }
            if let workspace = machine.workspace {
                lines.append(describe(workspace, of: machine.name))
            }
            if machine.ownedByRun == true {
                lines.append("It goes when its run ends.")
            } else if let owner = machine.owner {
                lines.append("It stops when host process \(owner.processIdentifier) exits.")
            }
            if let shortcuts = ShortcutProfile.effective(machine.shortcuts, for: machine.operatingSystem) {
                lines.append("Shortcuts: \(host: describe(shortcuts)), for the person's keys in the window.")
            }
            lines.append(HostText(host: describe(machine.recording ?? .off)))
            lines.append(HostText(host: describe(keepsMacAwake: machine.keepsMacAwake == true)))
            if machine.takesAppLaunchers {
                lines.append(HostText(host: describe(appLaunchers: machine.appLaunchers != false)))
            }
            if machine.startsAtLogin == true {
                lines.append(HostText(host: describe(startsAtLogin: true)))
            }
            if machine.watchdog == true {
                lines.append(HostText(host: describe(watchdog: true)))
            }
            if machine.hasAcceleratedGraphics {
                lines.append(
                    HostText(
                        host: describe(
                            acceleratedGraphics: true, of: machine, refusal: acceleratedGraphicsRefusal,
                            fourKiBPagesThisRun: info.fourKiBPagesThisRun)))
                if let pages = describePages(of: machine, thisRun: info.fourKiBPagesThisRun) {
                    lines.append(HostText(host: pages))
                }
            }
            if machine.nestedVirtualization == true {
                lines.append(HostText(host: describe(nestedVirtualization: true)))
            }
            // A count Apple Virtualization doesn't show here stays for when it does; Windows on the engine shows it
            // with what it costs (ADR-0188, ADR-0226).
            if let count = machine.displayCount, count > 1, info.oneDisplay == nil || machine.engine == .hypervisor {
                lines.append(
                    HostText(host: describe(displayCount: count, guestDrawsOne: info.guestDrawsOneDisplay == true)))
            } else if let reason = info.oneDisplay {
                lines.append(HostText(host: "Displays: 1. \(reason)"))
            }
            if let displays = info.displays {
                lines += describe(displays).map { HostText(host: $0) }
            }
            if machine.highDynamicRange == true, machine.takesHighDynamicRange {
                lines.append(
                    HostText(
                        host: describe(
                            highDynamicRange: true, guestDrawsNone: info.guestDrawsNoHighDynamicRange == true)))
            }
            if machine.takesSecureBoot {
                lines.append(HostText(host: describe(secureBoot: machine.secureBoot)))
            }
            if machine.securityKey == true {
                lines.append(HostText(host: describe(securityKey: true)))
            }
        }
        if let engine = info.engine {
            lines.append(HostText(host: engine.summary))
        }
        if let rosetta = info.rosetta.flatMap(describe) {
            lines.append(rosetta)
        }
        if let egress = info.egress {
            lines += describe(egress, machine: info.status.name, restart: namesMacDevices ? .commandLine : .agent)
        }
        for credential in info.credentials ?? [] {
            if let grant = credential.grants.first {
                lines.append(HostText(host: describe(credential, grant)))
            }
        }
        if let seamless = info.seamless {
            lines.append(HostText(host: describe(seamless)))
        }
        if let reach = info.reach {
            lines += describe(reach, of: info.status.name).map { HostText(host: $0) }
        }
        if let trust = info.agent?.trust {
            lines.append(describe(trust))
        }
        if info.basicDisplay == .startedWithoutGPU {
            lines.append("Basic display: this run has no virtio GPU.")
        }
        // An agent that answers is of the macOS the guest restarted into.
        if info.startedInRecovery == true {
            lines.append(
                info.agent?.identity == nil
                    ? "This run started in macOS Recovery, where the guest agent doesn't run."
                    : "This run started in macOS Recovery.")
        }
        if let allowed = info.guestRequests {
            lines.append(HostText(host: describe(guestRequests: allowed)))
        }
        if let display = info.display {
            let scale = (info.status.display ?? info.configuration?.display).map { " at scale \($0.scale)" } ?? ""
            // The firmware framebuffer is Windows' basic display only after the GPU drew, or without one (ADR-0114).
            let firmware =
                display.source == .firmware && info.basicDisplay != nil
                ? ", on the firmware framebuffer: Windows shows its basic display;" : ","
            lines.append(
                "Display \(display.width) x \(display.height)\(host: scale)\(host: firmware) "
                    + "frame_id \(host: display.frame.description)."
            )
        }
        if let guest = info.agent?.display {
            lines.append(HostText(host: guest.description))
        }
        if info.agentNeverAnswered {
            let hint =
                if let configuration = info.configuration, configuration.takesAgentFromDisc {
                    AgentDisc.neverAnsweredHint(for: configuration.operatingSystem)
                } else {
                    CloudInitSeed.neverAnsweredHint
                }
            lines.append(HostText(host: hint))
        }
        if let agent = info.agent {
            let hint = info.configuration?.imported?.networkHint(for: agent.readiness?.network)
            lines += describe(agent, system: info.configuration?.operatingSystem, networkHint: hint)
        }
        if let activity = info.activity {
            lines.append(HostText(host: describe(activity)))
        }
        if let memory = info.memory {
            lines.append(HostText(host: memory.text))
        }
        if let clipboard = info.clipboard,
            clipboard.sharing != .off
                || info.configuration.map({ ClipboardSharing.sharesWithTheMac($0.operatingSystem) }) == true
        {
            lines.append(describe(clipboard))
        }
        if info.configuration?.operatingSystem == .windows || !(info.shares ?? []).isEmpty
            || !(info.configuration?.shares ?? []).isEmpty
        {
            lines.append(describeShares(info))
        }
        if let forwards = info.forwards, !forwards.isEmpty {
            lines.append(describeForwards(forwards))
        }
        // The disc's Mac path, as a share's folder is named (ADR-0152).
        for (index, drive) in (info.discDrives ?? []).enumerated() {
            lines.append(HostText(host: describe(drive, number: index + 1)))
        }
        if let sound = info.sound {
            lines.append(HostText(host: describe(sound, namesMacDevices: namesMacDevices)))
        }
        if let camera = info.camera {
            lines.append(HostText(host: describe(camera, namesMacDevices: namesMacDevices)))
        }
        lines.append(
            info.snapshots.isEmpty
                ? "No snapshots."
                : "Snapshots: \(host: info.snapshots.map { describe($0, files: info.space?.snapshot($0.id)) }.joined(separator: ", "))."
        )
        if let access = info.access {
            lines.append("You may: \(host: access.summary).")
        }
        if let lease = info.control {
            lines.append("Lease: \(host: lease.summary).")
        }
        if info.configuration == nil {
            lines.append("Started from a spec file: it has no snapshots, so an agent's session on it cannot be undone.")
        } else if let session = info.sessionSnapshot {
            lines.append("Undo Agent Session returns its disks to \(host: session.name).")
        }
        return lines.joined(separator: "\n")
    }

    // The agents line only for the person (ADR-0243).
    public static func describe(_ reach: MachineReach, of machine: String) -> [String] {
        func listed(_ items: [String]) -> String {
            items.isEmpty ? "none" : items.joined(separator: ", ")
        }
        var lines: [String] = []
        if reach.reachesNothing {
            lines.append(
                "\(machine) reaches nothing past its disks: no shared folder, clipboard, drag and drop, credential, "
                    + "USB device, port forward or network.")
        } else {
            lines.append("What \(machine) reaches past its disks:")
            lines.append(
                "- Shared folders: "
                    + listed(reach.shares.map { "\($0.name) (\($0.readOnly ? "reads only" : "reads and writes"))" }))
            if let clipboard = reach.clipboard {
                lines.append("- Clipboard: \(describe(reaching: clipboard))")
            }
            if let dragAndDrop = reach.dragAndDrop {
                lines.append("- Drag and drop: \(dragAndDrop ? "on" : "off")")
            }
            lines.append("- Network: \(describe(reaching: reach.network))")
            lines.append("- Credentials: " + listed(reach.credentials))
            lines.append("- USB devices: " + listed(reach.usbDevices.map(\.displayName)))
            lines.append("- Port forwards: " + listed(reach.forwards.map(\.summary)))
        }
        if let agents = reach.agents {
            lines.append(
                (reach.reachesNothing ? "Agents that may act on it: " : "- Agents that may act on it: ")
                    + listed(agents.map { "\($0.client) (\($0.scopes.map(\.rawValue).joined(separator: ", ")))" }))
        }
        return lines
    }

    private static func describe(reaching clipboard: ClipboardSharing) -> String {
        switch clipboard {
        case .off: "off"
        case .toGuest: "from this Mac to the machine"
        case .toMac: "from the machine to this Mac"
        case .both: "both ways"
        }
    }

    private static func describe(reaching network: MachineReach.Network) -> String {
        switch network.mode {
        case .open: "open"
        case .allowlist: "allowed destinations only, \(network.rules) rule\(network.rules == 1 ? "" : "s")"
        case .blocked: "blocked"
        }
    }

    // A grant as the configuration has it, joined with its credential's name, hosts and variable; never a value
    // (ADR-0160 point 11).
    public static func describe(_ credential: CredentialSummary, _ grant: CredentialGrantSummary) -> String {
        let state =
            grant.active
            ? grant.expiry.description
            : "ended" + (grant.ended.map { " \($0.at.formatted(.iso8601))" } ?? "")
        return "Credential \(credential.name): placeholder \(grant.placeholder)"
            + (credential.variable.map { " in $\($0)" } ?? "") + ", \(state)"
            + (grant.includesClones ? ", kept by clones" : "") + "; "
            + credential.uses.map(\.description).joined(separator: ", ") + "."
    }

    // Only the guest's claim (ADR-0160 point 7).
    static func describe(_ trust: GuestTrustState) -> HostText {
        switch trust {
        case .trusted: "The guest says it trusts OSMates' credential authority."
        case .awaitingApproval:
            "The guest holds OSMates' credential authority, which waits for an administrator's approval that the "
                + "person starts."
        case .removed: "The guest says it no longer trusts OSMates' credential authority."
        case .unavailable(let reason): "The guest can't trust OSMates' credential authority: \(guest: reason)"
        }
    }

    // "Disc drive 1: osmdisc1.iso (/Users/me/osmdisc1.iso)" or "Disc drive 1: empty"; OSMates' own as such.
    public static func describe(_ drive: DiscDrive, number: Int) -> String {
        guard let disc = drive.disc else { return "Disc drive \(number): empty" }
        let owner = drive.required ? ", OSMates' own" : ""
        return "Disc drive \(number): \(DiscFile.name(of: disc)) (\(disc.path(percentEncoded: false))\(owner))"
    }

    // Whether programs in the machine may ask for its snapshots, reverts and restarts (ADR-0131).
    public static func describe(guestRequests allowed: Bool) -> String {
        allowed
            ? "Programs in it may ask for its snapshots, reverts and restarts with osmates-agent host."
            : "Programs in it may not ask for its snapshots, reverts or restarts."
    }

    // `vm info` and `vm_info` say what still sleeps the Mac (ADR-0109).
    public static func describe(keepsMacAwake: Bool) -> String {
        keepsMacAwake
            ? "Keeps the Mac awake while it runs; closing a laptop's lid, the Apple menu's Sleep and a low battery "
                + "still sleep the Mac."
            : "Lets the Mac sleep; the machine pauses while it sleeps."
    }

    // A Windows machine's apps alone, as `vm apps-only`, `vm info` and their tools say it (ADR-0249 point 2).
    public static func describe(_ state: SeamlessState) -> String {
        if state.on {
            let windows = state.windows == 1 ? "1 window" : "\(state.windows) windows"
            let apps = state.apps == 1 ? "1 app" : "\(state.apps) apps"
            return "\(state.machine) shows its apps alone, in Mac windows of their own: \(windows) of \(apps)."
        }
        if let reason = state.reason {
            return "\(state.machine) keeps its desktop in its window: \(reason)"
        }
        return "\(state.machine) shows its desktop in its window."
    }

    // `vm info`, `vm_info` and `vm set` say it for a Windows machine on the engine (ADR-0249 point 15).
    public static func describe(appLaunchers: Bool) -> String {
        appLaunchers
            ? "Adds its apps to the Applications folder, where each opens in Mac windows of its own."
            : "Doesn't add its apps to the Applications folder."
    }

    // `vm info` and `vm_info` say it only when it is on; `vm set` says either (ADR-0123).
    public static func describe(startsAtLogin: Bool) -> String {
        startsAtLogin
            ? "Starts without a window when the person logs in to the Mac, and resumes if it was suspended."
            : "Doesn't start at login."
    }

    // `vm info` and `vm_info` say it only when it is on; `vm set` says either (ADR-0158).
    // Versions are checked numbers and the names OSMates' own, never the guest's words (ADR-0133).
    public static func describe(_ macOS: MacOSRecord, snapshots: [SnapshotRecord]) -> String {
        var line = "macOS \(macOS.version)"
        if let offer = macOS.offer {
            let offered = [
                offer.update.map { "macOS \($0)" } ?? (offer.upgrade == nil ? "an update that restarts it" : nil),
                offer.upgrade.map { "macOS \($0) as an upgrade" },
            ].compactMap(\.self)
            line += "; Software Update offers " + offered.joined(separator: " and ")
        } else if macOS.listedAt != nil {
            line += "; Software Update offers no update that restarts it"
        }
        if let listed = macOS.listedAt {
            line += " (checked \(listed.formatted(.iso8601)))"
        }
        line += "."
        let saved = snapshots.filter { $0.origin.macOSUpdate?.from == macOS.version }.max {
            $0.createdAt < $1.createdAt
        }
        if let saved {
            line += " Saved as \"\(saved.name)\" (\(saved.id.uuidString)) at \(saved.createdAt.formatted(.iso8601))."
        }
        if let wayBack = macOS.wayBack, let back = snapshots.first(where: { $0.id == wayBack.id }),
            let before = back.origin.macOSUpdate?.from
        {
            line += " To go back to macOS \(before), revert to \"\(back.name)\" (\(back.id.uuidString))."
        }
        return line
    }

    public static func describe(watchdog: Bool) -> String {
        watchdog
            ? "Restarts when its guest agent doesn't answer for 3 minutes while it runs and the Mac is awake, at most "
                + "3 times an hour; the fourth time it stays stopped and the person is notified."
            : "Doesn't restart when its guest agent stops answering."
    }

    // `vm info` and `vm_info` say it only when it is on; `vm set` says either. Only the person turns it on or answers
    // it (ADR-0199).
    public static func describe(securityKey: Bool) -> String {
        securityKey
            ? "Security key: on, a FIDO2 key in the guest; the person confirms each use on the Mac, which an agent "
                + "can't do."
            : "Security key: off; its passkeys are erased."
    }

    // A Linux machine on Virtualization.framework has the line either way; absent reads as off (ADR-0167).
    public static func describe(secureBoot: Bool?) -> String {
        secureBoot == true
            ? "Secure Boot: on, with Apple's default keys; the firmware starts only a boot loader signed with a key it "
                + "trusts, and most distributions then load only signed kernel modules."
            : "Secure Boot: off."
    }

    // `vm info` and `vm_info` say it only for more than one; `vm set` says any, which applies from the next start, or
    // at once to a running machine with display ports (ADR-0188, ADR-0226).
    public static func describe(displayCount: Int, guestDrawsOne: Bool, fromNextStart: Bool = false) -> String {
        let start = fromNextStart ? " from the machine's next start" : ""
        if displayCount == 1 {
            return "Displays: 1\(start)."
        }
        if guestDrawsOne {
            return "Displays: \(displayCount)\(start). Windows' display driver draws only the first display, and with "
                + "more than one, that display loses its EDID modes, 120 Hz among them."
        }
        return "Displays: \(displayCount)\(start), each in a window of its own; screenshots name them 0 to "
            + "\(displayCount - 1)."
    }

    // A running machine's connected displays, one line each, and where the layout the pointer maps by comes from;
    // nothing while display 0 is the only one, as before ports, and `--json` lists every port (ADR-0226).
    public static func describe(_ displays: MachineDisplays) -> [String] {
        let units = displays.units == .logical ? "logical pixels" : "pixels"
        let connected = displays.displays.filter(\.connected)
        guard connected.count > 1 else { return [] }
        var lines = connected.map { entry -> String in
            var parts: [String] = []
            if let width = entry.width, let height = entry.height {
                parts.append("\(width) x \(height) at scale \(entry.scale)")
            } else {
                parts.append("connected, not set up by the guest yet")
            }
            if let place = entry.place {
                parts.append(
                    "at (\(place.x), \(place.y)), \(place.width) x \(place.height) \(units) on the guest's desktop"
                        + (place.primary ? ", primary" : ""))
            }
            if let cursor = entry.guestCursor {
                parts.append("the guest's cursor at (\(cursor.x), \(cursor.y))")
            }
            if !entry.takesPointer {
                parts.append("no pointer")
            }
            return "Display \(entry.display): " + parts.joined(separator: "; ") + "."
        }
        lines.append("Display layout: from \(displays.source).")
        return lines
    }

    // `vm info` and `vm_info` say it only when it is on; `vm set` says either (ADR-0206).
    public static func describe(highDynamicRange: Bool, guestDrawsNone: Bool, fromNextStart: Bool = false) -> String {
        let start = fromNextStart ? " from the machine's next start" : ""
        guard highDynamicRange else { return "HDR: off\(start)." }
        let shown = "HDR: on\(start); the EDID says HDR10, and a 3D scanout of 16-bit floating point shows in EDR."
        return guestDrawsNone ? shown + " The guest's display driver draws no HDR yet, so it stays SDR." : shown
    }

    // `vm info` and `vm_info` say it only when it is on; `vm set` says either. Linux has OpenGL ES 3.0 through virgl
    // and Vulkan through Venus (ADR-0157, ADR-0166).
    public static func describe(acceleratedGraphics: Bool) -> String {
        acceleratedGraphics ? linuxAcceleratedGraphics : "3D acceleration: off."
    }

    // A Windows machine's line names Direct3D and Vulkan (ADR-0193), and `refusal` says why this Mac starts it on the
    // 2D GPU (amendment of 2026-11-15), or a Linux machine on Apple Virtualization on the 2D display (ADR-0221). Venus
    // on Apple Virtualization needs Linux 7.2 and Mesa 26.2.4 (ADR-0223). A Linux run on the engine whose 3D driver
    // needs 4 KiB pages it didn't start with has no Vulkan until OSMates starts it again (ADR-0193 point 7), which
    // `fourKiBPagesThisRun` tells, as for the pages' line.
    public static func describe(
        acceleratedGraphics: Bool, of machine: MachineDetails?, refusal: AcceleratedGraphicsError? = nil,
        fourKiBPagesThisRun: Bool? = nil
    ) -> String {
        guard acceleratedGraphics, let machine else { return describe(acceleratedGraphics: acceleratedGraphics) }
        if let refusal, refusal == .needsMacOS {
            let desktops = machine.isLinuxDesktop ? " \(AcceleratedGraphics.desktopsOnTheEngine)" : ""
            return "3D acceleration: on, but the machine starts on the 2D display here. \(refusal)\(desktops)"
        }
        guard machine.operatingSystem == .windows else {
            guard machine.engine == .hypervisor else { return linuxAcceleratedGraphicsOnVirtualization }
            let vulkanOff = fourKiBPagesThisRun == false && machine.fourKiBPages == true
            return vulkanOff ? linuxAcceleratedGraphicsWithoutVulkan : linuxAcceleratedGraphics
        }
        guard let refusal else { return windowsAcceleratedGraphics }
        return "3D acceleration: on, but the machine starts on the 2D GPU here. \(refusal)"
    }

    public static let linuxAcceleratedGraphics =
        "3D acceleration: on, OpenGL ES 3.0 and Vulkan on the Mac's GPU; the machine can't be suspended or keep its "
        + "memory in a snapshot."

    public static let linuxAcceleratedGraphicsWithoutVulkan =
        "3D acceleration: on, OpenGL ES 3.0 on the Mac's GPU, and Vulkan once OSMates starts the machine again; it "
        + "can't be suspended or keep its memory in a snapshot."

    public static let linuxAcceleratedGraphicsOnVirtualization =
        "3D acceleration: on, OpenGL ES 3.0 on the Mac's GPU, and Vulkan with Linux 7.2 and Mesa 26.2.4 or later; the "
        + "machine can't be suspended or keep its memory in a snapshot."

    // Its memory saves with the GPU stopped (ADR-0248).
    public static let windowsAcceleratedGraphics =
        "3D acceleration: on, Direct3D 11 and Vulkan on the Mac's GPU; a suspend or a snapshot with memory restarts "
        + "the GPU, and most open apps quit, as Windows' own apps draw with it too."

    // The pages the engine maps the guest's addresses in, for a machine whose 3D runs there: 4 KiB where its 3D driver
    // takes no blob alignment, as Windows' and Linux's before 7.2, the Mac's 16 KiB otherwise (ADR-0193 point 7). A run
    // keeps the pages it started with, so `thisRun` comes first while it differs from what the next start takes.
    public static func describePages(of machine: MachineDetails, thisRun: Bool? = nil) -> String? {
        guard machine.engine == .hypervisor, machine.hasAcceleratedGraphics else { return nil }
        if machine.operatingSystem == .windows {
            return "Memory pages: 4 KiB, which Windows' 3D driver needs for the Mac's GPU."
        }
        let next = machine.fourKiBPages == true
        if let thisRun, thisRun != next {
            return next
                ? "Memory pages: 16 KiB, the Mac's, in this run, so Vulkan is off on the Mac's GPU. Its 3D driver "
                    + "takes no blob alignment and needs 4 KiB pages, which the machine gets once OSMates starts it "
                    + "again, as `osmates vm restart` does; a restart from inside the guest keeps these."
                : "Memory pages: 4 KiB in this run. Its 3D driver takes blob alignment, so the machine gets the Mac's "
                    + "16 KiB from its next start."
        }
        guard next else {
            return "Memory pages: 16 KiB, the Mac's. Once a 3D driver without blob alignment starts in it, as Linux's "
                + "before 7.2, the machine gets 4 KiB pages from its next start."
        }
        return "Memory pages: 4 KiB. Its 3D driver takes no blob alignment and needs them for Vulkan on the Mac's GPU; "
            + "work in the guest takes a few percent longer than with the Mac's 16 KiB."
    }

    // `vm info` and `vm_info` say it only when it is on; `vm set` says either (ADR-0205).
    public static func describe(nestedVirtualization: Bool) -> String {
        nestedVirtualization
            ? "Nested virtualization: on; the guest can run its own hypervisor, such as KVM or Hyper-V."
            : "Nested virtualization: off."
    }

    // Only while the setting is on, or while a resumed or suspended run has otherwise; the guest's reason is a guest
    // piece (ADR-0134).
    public static func describe(_ rosetta: RosettaStatus) -> HostText? {
        let missing = rosetta.availability.reason
        guard let inThisRun = rosetta.inThisRun else {
            if rosetta.saved == true, let missing {
                return HostText(
                    host: "Rosetta: \(rosetta.on ? "on" : "off"); the saved memory has it, but \(missing), so the "
                        + "machine starts only from its disk.")
            }
            switch (rosetta.on, rosetta.saved) {
            case (false, true?):
                return "Rosetta: off from the machine's next start from its disk; it resumes with Rosetta."
            case (true, false?) where missing == nil:
                return "Rosetta: on from the machine's next start from its disk; it resumes without Rosetta."
            default:
                break
            }
            guard rosetta.on else { return nil }
            guard let missing else { return "Rosetta: on, for x86_64 Linux programs from the machine's next start." }
            return HostText(host: "Rosetta: on, but \(missing), so the machine starts without it.")
        }
        switch (rosetta.on, inThisRun) {
        case (false, false):
            return nil
        case (false, true):
            return "Rosetta: off from the next start; this run resumed with it."
        case (true, false):
            guard let missing else { return "Rosetta: on from the next start; this run resumed without it." }
            return HostText(host: "Rosetta: on, but this run has none: \(missing).")
        case (true, true):
            switch rosetta.guest {
            case nil: return "Rosetta: on; the guest agent has not set it up yet."
            case .registered(byGuest: false): return "Rosetta: on; the guest runs x86_64 Linux programs through it."
            case .registered(byGuest: true):
                return "Rosetta: on; the guest runs x86_64 Linux programs through its own entry for it."
            case .failed(let reason): return "Rosetta: on, but the guest did not set it up: \(guest: reason)."
            }
        }
    }

    // The machine's camera: its state, what the guest streams and, for the person, the Mac's camera (ADR-0198).
    public static func describe(_ camera: CameraStatus, namesMacDevices: Bool) -> String {
        guard camera.settings.on else { return "Camera: off." }
        var parts = ["on, \(camera.state.spoken)"]
        if namesMacDevices {
            parts.append("from " + (camera.settings.device.map { "“\($0)”" } ?? "the camera macOS prefers"))
            if let device = camera.device {
                parts.append("streaming \(device)")
            }
        }
        if let stream = camera.stream {
            parts.append("the guest streams \(stream)")
        }
        if camera.frames > 0 {
            parts.append("\(camera.frames) frames sent")
        }
        if let access = camera.access {
            let answer =
                switch access {
                case .granted: "macOS allows OSMates the camera"
                case .denied: "macOS denied OSMates the camera"
                case .undetermined: "macOS has not asked for the camera"
                }
            parts.append(answer)
        }
        return "Camera: " + parts.joined(separator: "; ") + "."
    }

    // The settings, then what the Mac does with each stream, while the machine runs (ADR-0099); on
    // Virtualization.framework what this run keeps where the settings changed since it started (ADR-0144).
    public static func describe(_ sound: SoundStatus, namesMacDevices: Bool) -> String {
        func named(_ device: String, _ fallback: String) -> String { namesMacDevices ? device : fallback }
        var output: String
        if let thisRun = sound.thisRun {
            output =
                switch (sound.settings.muted, thisRun.plays) {
                case (false, true): "plays on the Mac's default output"
                case (true, true): "muted from the next start from its disk; this run plays until it stops"
                case (false, false): "on from the next start from its disk; this run plays nothing"
                case (true, false): "muted"
                }
        } else if sound.settings.muted {
            output = "muted"
        } else if let device = sound.output?.device {
            output = "plays on \(named(device, "the Mac's default output"))"
        } else {
            output = "on"
        }
        if let played = sound.output, played.frames > 0 {
            output += ", the guest played \(seconds(played.frames)) s"
            if let peak = played.peak {
                output += ", peak " + String(format: "%.1f", peak) + " dBFS"
            }
            if played.device != nil {
                output += ", \(played.underruns) underruns"
            }
            if let latency = played.latency {
                output += ", " + describe(latency)
            }
        }
        var microphone = "microphone \(sound.microphone.spoken)"
        if let recorded = sound.input {
            if let device = recorded.device, sound.microphone == .live {
                microphone += " from \(named(device, "the Mac's default input"))"
            }
            if recorded.frames > 0 {
                microphone += ", \(seconds(recorded.frames)) s recorded"
            }
            if let latency = recorded.latency, sound.microphone == .live {
                microphone += ", " + describe(latency)
            }
        }
        var parts = [output, microphone]
        if let access = sound.access {
            let answer =
                switch access {
                case .granted: "macOS allows OSMates the microphone"
                case .denied: "macOS denied OSMates the microphone"
                case .undetermined: "macOS has not asked for the microphone"
                }
            parts.append(answer)
        }
        if sound.missedServices > 0 {
            parts.append("\(sound.missedServices) transfers missed their time")
        }
        return "Sound: " + parts.joined(separator: "; ") + "."
    }

    private static func describe(_ latency: SoundLatency) -> String {
        "latency \(latency.osmates) of OSMates' and \(latency.device) of the device's"
    }

    private static func seconds(_ frames: UInt64) -> String {
        String(format: "%.1f", Double(frames) / 48_000)
    }

    // The agent's identity, its answer, its problem and the screen, whose words are the guest's.
    private static func describe(_ agent: GuestAgentStatus, system: GuestOperatingSystem?, networkHint: String?)
        -> [HostText]
    {
        var lines: [HostText] = []
        if let guest = agent.guest {
            let named: HostText = agent.identity.map { "Guest agent \($0)" } ?? "Guest agent"
            let addresses = guest.addresses.map(\.address).joined(separator: ", ")
            lines.append(
                "\(named) answers: \(guest: guest.operatingSystem), host name \(guest: guest.hostname), "
                    + (addresses.isEmpty ? "no addresses." : "addresses \(host: addresses)."))
        } else if case .updating(let to) = agent.update {
            let from: HostText = agent.identity.map { " from \($0)" } ?? ""
            lines.append("Guest agent: updating\(from) to the app's \(host: to).")
        } else {
            lines.append("Guest agent: " + (agent.problem ?? "not answering."))
        }
        if let readiness = agent.readiness {
            lines.append("Network: \(host: readiness.network.description).")
            if let networkHint {
                lines.append(HostText(host: networkHint))
            }
            lines.append("Clock: \(readiness.clock).")
        }
        if let session = agent.session, session.isGraphical {
            let state: HostText =
                if session.showsLoginScreen {
                    "the login screen shows"
                } else if let user = session.user {
                    session.isLocked == true
                        ? "\(guest: user)'s screen is locked"
                        : "\(guest: user) is signed in"
                            + (session.isLocked == nil ? " (the guest cannot tell whether the screen is locked)" : "")
                } else {
                    "nobody is signed in, and no login screen shows yet"
                }
            let prompts =
                session.dialogs.isEmpty ? "" : "; prompts: " + session.dialogs.map(\.rawValue).joined(separator: ", ")
            lines.append("Screen: \(state)\(host: prompts).")
            if let allowed = session.isAccessibilityAllowed {
                let pane = agent.guest.flatMap(MacAccessibilityPane.init(guest:))
                lines.append(
                    allowed
                        ? "Accessibility: allowed."
                        : "Accessibility: not allowed yet; a person allows OSMates Agent in the machine's "
                            + "\(host: MacAccessibilityPane.path(of: pane)).")
            }
        }
        if let locale = agent.locale {
            lines += system == .linux ? describeLinux(locale) : describe(locale, onThisMac: agent.layoutOnThisMac)
        }
        return lines
    }

    // A Linux guest's zone, LANG and layouts as systemd's timedated and localed give them; every value is the guest's
    // (ADR-0165).
    static func describeLinux(_ locale: GuestLocaleState) -> [HostText] {
        var lines: [HostText] = ["Time zone: \(guest: locale.timeZone)."]
        if let language = locale.locale {
            lines.append("Locale: \(guest: language).")
        }
        if let layout = locale.layout {
            lines.append(
                layout == LinuxKeyboards.us
                    ? "Keyboard: \(guest: layout)."
                    : "Keyboard: \(guest: layout); OSMates types only on us, so it pastes text there.")
        }
        return lines
    }

    // A macOS guest's zone, the account's languages and region as the documented readers give them, and the layout its
    // keys go through; every value is the guest's (ADR-0125).
    static func describe(_ locale: GuestLocaleState, onThisMac: Bool?) -> [HostText] {
        var lines: [HostText] = ["Time zone: \(guest: locale.timeZone)."]
        if let user = locale.user {
            let languages = (locale.languages ?? []).joined(separator: ", ")
            lines.append(
                "Language and region of \(guest: user): languages \(guest: languages); region "
                    + "\(guest: locale.locale ?? "")."
            )
        }
        if let layout = locale.layout {
            if let kind = locale.inputSourceKind, kind != .layout {
                lines.append(
                    "Keyboard: \(guest: locale.inputSource ?? "an input method") over \(guest: layout); OSMates pastes "
                        + "text there.")
            } else if onThisMac == false {
                lines.append("Keyboard: \(guest: layout); this Mac lacks it, so OSMates pastes text there.")
            } else {
                lines.append("Keyboard: \(guest: layout).")
            }
        }
        return lines
    }

    // A growth the guest has yet to make, and why; macOS grows its container only through the agent (ADR-0088).
    public static func describe(_ growth: PartitionGrowth, of machine: some ConfiguredMachine) -> HostText {
        guard growth.retries else {
            let size =
                growth.diskSize % (1 << 30) == 0 ? "\(growth.diskSize >> 30)G" : "\(growth.diskSize >> 20)M"
            return "Its guest's system volume did not grow" + (growth.problem.map { ": \(guest: $0)" } ?? "")
                + ". `osmates vm set \(host: machine.hostName) --disk \(host: size)` or vm_grow_disk asks again."
        }
        var line: HostText =
            growth.problem.map {
                "Its guest's system volume did not grow yet: \(guest: $0); it tries again at the next start."
            } ?? "Its guest grows its system volume to fill the disk at its next start."
        if machine.operatingSystem == .macOS {
            line +=
                " macOS grows its system container through the OSMates agent, which \(host: MacGuestTools.package) installs; "
                + "without it, run `sudo diskutil apfs resizeContainer <APFS Container in diskutil info /> 0` in the guest."
        }
        return line
    }

    // The job's result as the CLI and vm_grow_disk give it; `info` shows a growth still to come, `events` its end.
    public static func describe(_ growth: DiskGrowthResult, of machine: String, info: String, events: String)
        -> String
    {
        let follow = "\(info) shows it until then and why, and \(events) says when the volume grew."
        guard !growth.askedGuestAgain else {
            return "\(machine)'s guest grows its system volume at its next start if it does not fill the disk; "
                + follow
        }
        let moved = growth.movedRecovery.map {
            " after moving its recovery container to the disk's end (\(DiskGrowth.spoken($0)) written)"
        }
        return "Grew the disk of \(machine) to \(DiskGrowth.spoken(growth.after)) in \(growth.elapsed.wholeSeconds) s"
            + (moved ?? "") + ". Its guest grows its system volume to fill it at its next start; " + follow
    }

    static let growthSizes =
        Int(MachineConfiguration.minimumDiskSize >> 30)...Int(MachineConfiguration.maximumDiskSize >> 30)

    func growDisk(_ arguments: [String: JSONValue]) throws -> JobRequest {
        let sizes = Self.growthSizes
        guard let gibibytes = arguments["size_gib"]?.intValue, sizes.contains(gibibytes) else {
            throw ToolError("size_gib is the disk's new size, from \(sizes.lowerBound) to \(sizes.upperBound).")
        }
        return .growDisk(machine: try Self.string(arguments, "vm"), size: UInt64(gibibytes) << 30)
    }

    // What a suspended machine saved, and the ways on from it, for the CLI and MCP alike (ADR-0064).
    public static func describe(_ suspension: Suspension, of name: String) -> String {
        "Suspended: memory \(suspension.summary)"
            + (suspension.withoutNetwork ? ", without its network" : "")
            + ". `osmates vm start \(ShellWords.machine(name))` (vm_start) resumes it; "
            + "`osmates vm stop \(ShellWords.machine(name)) --discard` (vm_stop with "
            + "discard_memory) discards its memory."
    }

    // ADR-0076: whole percents, where a CPU of the Mac is 100, and watts to a tenth; the guest's share only where this
    // Mac's macOS counts it (ADR-0221).
    public static func describe(_ activity: MachineActivity) -> String {
        func percent(_ share: Double) -> String { "\(Int((share * 100).rounded()))%" }
        let power = activity.watts.map { String(format: " and %.1f W", $0) } ?? ""
        let seconds = activity.elapsed.wholeSeconds
        guard let guestBusy = activity.guestBusy else {
            return "In the last \(seconds) s the machine took \(percent(activity.macCPU)) CPU\(power) on the Mac. "
                + "The guest's own CPU time needs \(HostMacOS.needs(.guestWaitTime))."
        }
        let cpus = activity.guestCPUs == 1 ? "CPU was" : "\(activity.guestCPUs) CPUs were"
        return "In the last \(seconds) s the guest's \(cpus) \(percent(guestBusy)) "
            + "busy, and the machine took \(percent(activity.macCPU)) CPU\(power) on the Mac."
    }

    public static func describe(_ preset: MachinePreset, of machine: some ConfiguredMachine) -> String {
        switch preset {
        case .agentSandbox:
            machine.operatingSystem == .linux
                ? "Agent sandbox: ephemeral, no shares, the clipboard off, agents' sessions recorded, network access "
                    + "never open; the library's Linux desktops never lock or blank their screen."
                : "Agent sandbox: ephemeral, no shares, the clipboard and drag and drop off, agents' sessions recorded, "
                    + "network access never open; its guest keeps its screen on and unlocked while idle."
        }
    }

    // The source's rules an agent sandbox did not take, while it has the network the preset gave it (ADR-0082
    // point 12).
    public static func sandboxLeftOut(_ clone: MachineDetails, source: EgressPolicy) -> [EgressRule] {
        guard let preset = clone.preset else { return [] }
        let made = preset.egress(from: source)
        return made.policy == clone.egressPolicy ? made.leftOut : []
    }

    public static func describe(leftOut: [EgressRule], of source: String) -> String {
        "Left out of \(source)'s rules, as they reach this Mac or a local network: "
            + leftOut.map(\.description).joined(separator: ", ") + "."
    }

    // Whether agents' sessions here are recorded, which only the person sets (ADR-0101).
    public static func describe(_ recording: RecordingSetting) -> String {
        switch recording {
        case .off:
            "Recording: off."
        case .on:
            "Recording: screens and output, kept 14 days; agents can't read recordings through OSMates."
        case .video:
            "Recording: screens, output and video, kept 14 days; agents can't read recordings through OSMates."
        case .trajectory:
            "Recording: screens, output, video, every input and a tree after each step, kept 14 days; agents can't "
                + "read recordings through OSMates."
        }
    }

    // Where the workspace came from and went, and its last diff, or why the machine was kept for it (ADR-0082).
    // Why a machine was kept for its diff may be the guest's words, as a failed diff's error.
    public static func describe(_ workspace: WorkspaceRecord, of machine: String) -> HostText {
        var line = HostText(
            host: "Workspace: \(workspace.folder) at \(workspace.guestPath), pushed "
                + "\(workspace.pushedAt.formatted(.iso8601)), \(workspace.files) files")
        if let commit = workspace.commit {
            line += " at commit \(host: String(commit.prefix(12)))"
        }
        if let reason = workspace.historyLeftOut {
            line += "; without history: \(host: clause(reason))"
        }
        if let diff = workspace.lastDiff {
            line += HostText(
                host: ". Last diff \(diff.patchPath) at \(diff.takenAt.formatted(.iso8601)): \(diff.changes) changes, "
                    + "\(diff.returnPaths) return paths")
        }
        if let outstanding = workspace.outstanding {
            line +=
                ". Kept with its diff not taken, \(guest: clause(outstanding)); take it with `osmates "
                + "workspace diff \(host: machine)` or delete the machine"
        }
        return line + "."
    }

    public static func describe(_ shortcuts: ShortcutProfile) -> String {
        switch shortcuts {
        case .mac: "Mac Style"
        case .pc: "PC Style"
        }
    }

    // The machine's shares, where the guest sees them, and those it does not see, with why (ADR-0043). The root and
    // the reasons may be the guest's words.
    public static func describeShares(_ info: MachineInfo) -> HostText {
        let statuses = info.shares ?? (info.configuration?.shares ?? []).map { ShareStatus(share: $0) }
        guard !statuses.isEmpty else { return "No shares." }
        let root = info.agent?.guest?.sharesRoot
        func named(_ share: SharedFolder) -> String {
            "\(share.name) (\(share.folder.path(percentEncoded: false))\(share.readOnly ? ", read-only" : "")"
                + "\(share.events || share.readOnly ? "" : ", without the Mac's changes as events"))"
        }
        let served = statuses.filter { $0.problem == nil }
        let unseen = statuses.compactMap { status -> HostText? in
            status.problem.map { "\(host: status.share.name) (\(guest: clause($0)))" }
        }
        var line: HostText = "Shares" + (root.map { ", under \(guest: $0) in the guest" } ?? "") + ": "
        line +=
            served.isEmpty
            ? "none the guest sees" : HostText(host: served.map { named($0.share) }.joined(separator: ", "))
        if !unseen.isEmpty {
            line += "; the guest does not see " + unseen.joined(separator: ", ")
        }
        let unmounted = served.filter { $0.unmounted != nil }
        if let reason = unmounted.first?.unmounted {
            line +=
                "; the guest has not mounted \(host: unmounted.map(\.share.name).joined(separator: ", ")) ("
                + HostText(guest: clause(reason)) + ")"
        }
        if let reason = served.lazy.compactMap(\.eventsOff).first {
            line += "; the Mac's changes no longer reach the guest's watchers (\(guest: clause(reason)))"
        }
        return line + "."
    }

    // One line a forward, as `vm info` and vm_forward give them (ADR-0084).
    public static func describeForwards(_ statuses: [ForwardStatus]) -> HostText {
        guard !statuses.isEmpty else { return "No forwards of the Mac's ports." }
        let lines = statuses.map { status -> HostText in
            var state: HostText =
                switch status.state {
                case .listening:
                    HostText(
                        host: "listening"
                            + (status.connections == 0
                                ? "" : ", \(status.connections) connection\(status.connections == 1 ? "" : "s")"))
                case .unavailable(let reason): "not listening: \(host: reason); trying again"
                case .stopped: "once running"
                }
            if status.dropped > 0 {
                state += ", \(status.dropped) dropped"
            }
            return "  \(host: status.forward.summary): \(state)"
        }
        return (["Forwards on the Mac's 127.0.0.1 and ::1:"] + lines).joined(separator: "\n")
    }

    // A change asks the person for each addition, and with nothing to change it lists (ADR-0084).
    func forward(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try Self.string(arguments, "vm")
        func texts(_ key: String) throws -> [String] {
            try (arguments[key]?.arrayValue ?? []).map { value in
                guard let text = value.stringValue else { throw ToolError("\(key) takes strings.") }
                return text
            }
        }
        let adding = try texts("add").map { text in
            do {
                return try PortForward(parsing: text)
            } catch {
                throw ToolError(String(describing: error))
            }
        }
        let removing = try texts("remove").map { text in
            do {
                return try PortForward.Key(parsing: text)
            } catch {
                throw ToolError(String(describing: error))
            }
        }
        // Over forwards that hold every removal, so that only the request's own rules apply; osmatesd checks it against
        // the machine's.
        let held = removing.map { PortForward(transport: $0.transport, hostPort: $0.hostPort, guestPort: $0.hostPort) }
        do {
            _ = try PortForward.changing(held, adding: adding, removing: removing, of: machine)
        } catch {
            throw ToolError(error.description)
        }
        let statuses = try await service.changeForwards(of: machine, adding: adding, removing: removing)
        return MCPToolResult(
            content: [.text(GuestData.text(Self.describeForwards(statuses)))],
            structuredContent: ["forwards": try JSONValue(encoding: statuses)])
    }

    // vm_egress narrows only: allowlist or blocked, and rules removed; the person widens (ADR-0086 decision 13). A
    // request asks the person for one rule, which only their answer adds (ADR-0242).
    func egress(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try Self.string(arguments, "vm")
        if let text = arguments["request"]?.stringValue {
            return try await requestEgress(text, reason: arguments["reason"]?.stringValue, of: machine, arguments)
        }
        if arguments["reason"] != nil {
            throw ToolError("reason goes with request.")
        }
        var edits: [EgressEdit] = []
        let removing = try (arguments["remove"]?.arrayValue ?? []).map { value -> EgressRule in
            guard let text = value.stringValue else { throw ToolError("remove takes strings.") }
            return try Self.rule(text)
        }
        if !removing.isEmpty { edits.append(.remove(removing)) }
        if let text = arguments["mode"]?.stringValue {
            guard let mode = EgressMode(rawValue: text), mode != .open else {
                throw ToolError("mode is allowlist or blocked: only the person opens a machine's network.")
            }
            edits.append(.mode(mode))
        }
        var info = try await service.info(of: machine)
        var applied: EgressApplied?
        for edit in edits {
            info = try await service.change(.egress(edit), of: machine)
            applied = info.egress?.applied ?? applied
        }
        guard var status = info.egress else { throw ToolError("\(machine) did not say its network access.") }
        status.applied = applied
        return MCPToolResult(
            content: [
                .text(
                    GuestData.text(
                        Self.describe(status, machine: info.status.name, restart: .agent).joined(separator: " ")))
            ],
            structuredContent: ["egress": try GuestData.json(status, marking: GuestFields.egress)])
    }

    // The same arguments again, once the person answered, find the answer and add the rule.
    private func requestEgress(_ text: String, reason: String?, of machine: String, _ arguments: [String: JSONValue])
        async throws -> MCPToolResult
    {
        guard arguments["mode"] == nil, arguments["remove"] == nil else {
            throw ToolError("request goes alone, without mode or remove.")
        }
        let request = EgressRequest(rule: try Self.rule(text), reason: reason ?? "")
        do {
            try request.validate()
        } catch {
            throw ToolError(error.description)
        }
        let info = try await service.change(.egress(.request(request)), of: machine)
        guard let status = info.egress else { throw ToolError("\(machine) did not say its network access.") }
        let lead: HostText =
            status.policy.mode == .open
            ? "\(host: info.status.name)'s network is open, so it reaches \(host: request.rule.description) already."
            : "\(host: info.status.name)'s network access lets out \(host: request.rule.description) now."
        return MCPToolResult(
            content: [
                .text(
                    GuestData.text(
                        ([lead] + Self.describe(status, machine: info.status.name, restart: .agent)).joined(
                            separator: " ")))
            ],
            structuredContent: ["egress": try GuestData.json(status, marking: GuestFields.egress)])
    }

    // How a waiting allowlist is applied: the person's command, or an agent's stop and start.
    public enum RestartWords: Sendable {
        case commandLine
        case agent
    }

    // `vm info`'s, vm_info's, `vm egress`'s and vm_egress's lines of a machine's network access.
    public static func describe(_ status: EgressStatus, machine: String, restart: RestartWords) -> [HostText] {
        let policy = status.policy
        var lines: [HostText] = ["Network access: \(host: policy.mode.title + Self.path(status))."]
        if policy.mode == .allowlist {
            lines.append(
                policy.rules.isEmpty
                    ? "No destination is allowed yet."
                    : "Allowed: \(host: policy.rules.map(\.description).joined(separator: ", "))."
            )
        }
        switch status.applied {
        case .atNextStart?: lines.append("Takes effect when \(host: machine) starts.")
        case .detached?:
            lines.append("\(host: machine)’s network is off; ssh and forwards still reach it through its agent.")
        default: break
        }
        if status.restartNeeded {
            lines.append(
                restart == .commandLine
                    ? "\(host: machine)’s network is off until OSMates restarts it: run osmates vm restart "
                        + "\(host: ShellWords.machine(machine))."
                    : "\(host: machine)’s network is off until OSMates restarts it: vm_stop, then vm_start restarts it."
            )
        } else if status.slowUntilRestart {
            lines.append("\(host: machine) gets its full speed back when it restarts.")
        }
        if status.run == .filtered {
            var counted: HostText = "Its filter allowed \(status.allowed) and refused \(status.refused)"
            if let last = status.lastRefusal { counted += "; last " + last.text }
            lines.append(counted + ".")
        } else if status.run == .direct {
            let neighbors: HostText =
                status.sharedNetwork.map { ", and it reaches the other machines on \(host: $0) directly" } ?? ""
            lines.append("Outside the filter OSMates sees none of its traffic\(neighbors).")
        }
        // What it reaches of the Mac now, then after a restart when that differs (ADR-0153 point 11).
        let reach = status.macReachLines
        if let now = reach.now {
            lines.append("\(host: now.sentence)")
            if let next = reach.atNextStart { lines.append("After a restart: \(host: next.sentence)") }
        } else if let next = reach.atNextStart {
            lines.append("When it starts: \(host: next.sentence)")
        }
        return lines
    }

    private static func path(_ status: EgressStatus) -> String {
        switch status.run {
        case .direct?:
            ", outside OSMates' filter, on "
                + (status.sharedNetwork.map { "the network \($0)" } ?? "its own NAT network")
        case .filtered?: ", through OSMates' filter"
        case .detached?: ", its network off"
        case nil: ""
        }
    }

    static func rule(_ text: String) throws -> EgressRule {
        do {
            return try EgressRule(text)
        } catch {
            throw ToolError("\(text) is not an egress rule: \(error.description).")
        }
    }

    // vm_create's `egress`: a mode, and the rules of an allowlist.
    static func policy(_ value: JSONValue) throws -> EgressPolicy {
        guard let text = value["mode"]?.stringValue, let mode = EgressMode(rawValue: text) else {
            throw ToolError("egress needs mode: open, allowlist or blocked.")
        }
        let rules = try (value["allow"]?.arrayValue ?? []).map { item -> EgressRule in
            guard let text = item.stringValue else { throw ToolError("egress.allow takes strings.") }
            return try rule(text)
        }
        let policy = EgressPolicy(mode: mode, rules: rules)
        do {
            try policy.validate()
        } catch {
            throw ToolError(error.description)
        }
        return policy
    }

    public static func describe(_ clipboard: ClipboardStatus) -> HostText {
        let sharing =
            switch clipboard.sharing {
            case .off: "not shared with the Mac"
            case .toGuest: "shared from the Mac to the guest"
            case .toMac: "shared from the guest to the Mac"
            case .both: "shared both ways with the Mac"
            }
        var line: HostText = "Clipboard: \(host: sharing)"
        if clipboard.sharing != .off {
            line += "; " + describe(clipboard.channel)
        }
        if let carry = clipboard.lastCarry {
            let parts = carry.parts.map(\.rawValue).joined(separator: " and ")
            let to = carry.direction == .toGuest ? "the guest" : "the Mac"
            line += HostText(
                host:
                    ". Last carried \(parts.isEmpty ? "nothing" : parts) to \(to) at \(carry.date.formatted(.iso8601))")
            if !carry.leftOut.isEmpty {
                line +=
                    "; left out: "
                    + carry.leftOut.map { "\(host: $0.part.rawValue) (\(guest: clause($0.reason)))" }
                    .joined(separator: ", ")
            }
        }
        return line + "."
    }

    // The user and the reasons are the guest's words, or may be.
    public static func describe(_ channel: ClipboardChannel) -> HostText {
        switch channel {
        case .off: "off"
        case .connecting: "waiting for the guest agent"
        case .ready(let user): "ready for \(guest: user)"
        case .waitingForSignIn: "waiting for someone to sign in"
        case .locked(let user): "waiting for \(guest: user) to unlock the screen"
        case .unavailable(let reason): "not available: \(guest: clause(reason))"
        case .copying(let direction, let fraction):
            HostText(
                host: "copying to \(direction == .toGuest ? "the guest" : "the Mac")"
                    + (fraction.map { String(format: ", %.0f%%", $0 * 100) } ?? ""))
        case .failed(let reason): "failed: \(guest: clause(reason))"
        }
    }

    // The state and its detail, which may be a sentence of its own, to end a sentence with.
    public static func state(of status: VirtualMachineStatus) -> String {
        status.state.rawValue + (status.detail.map { ": \(clause($0))" } ?? "")
    }

    // A reason is a sentence, and goes inside a longer one here.
    static func clause(_ reason: String) -> String {
        reason.hasSuffix(".") ? String(reason.dropLast()) : reason
    }

    // A new machine has its template's defaults where the arguments say nothing; `resume` runs a recorded creation
    // again instead (ADR-0047).
    // `image` is a catalog name, an https URL, or an absolute path that `osmates mcp` opens and hands over, which asks
    // the person each time (ADR-0090).
    func createMachine(_ arguments: [String: JSONValue], _ context: MCPCallContext) async throws -> MCPToolOutcome {
        let name = try Self.string(arguments, "name")
        let image = arguments["image"]?.stringValue ?? GuestImage.defaultID
        let reference: ImageReference
        do {
            reference = try ImageReference(image)
        } catch {
            throw ToolError(MachineRequestProblem(.image, error).description)
        }
        var imagePath: String?
        if case .path(let path) = reference {
            guard path.hasPrefix("/") || path.hasPrefix("~") else {
                throw ToolError("image is a catalog name, an https URL or an absolute path on this Mac, not \(path).")
            }
            imagePath = (path as NSString).expandingTildeInPath
        }
        if arguments["resume"]?.boolValue == true, arguments["start"] != nil {
            throw ToolError("A resumed creation starts its machine as its first request asked; leave start out.")
        }
        let media = try (arguments["installation_media"]?.stringValue ?? imagePath).map(openFile)
        if arguments["resume"]?.boolValue == true {
            return try await runJob(.resumeCreation(name), arguments, context, media: media.map(HandedSource.init))
        }
        let templateID =
            if case .catalog(let catalogName) = reference { catalogName } else { MachineTemplate.linuxImage.id }
        guard let template = try await service.templates().first(where: { $0.id == templateID }) else {
            throw ServiceError.unknownImage(image)
        }
        var request = MachineRequest(
            template: template, name: name, cpuCount: arguments["cpus"]?.intValue,
            memorySize: arguments["memory_gib"]?.intValue.map { UInt64(clamping: $0) << 30 },
            diskSize: arguments["disk_gib"]?.intValue.map { UInt64(clamping: $0) << 30 })
        if case .url(let url) = reference {
            request.imageURL = url
        }
        do {
            request.checksum = try arguments["checksum"]?.stringValue.map(ImageChecksum.init(parsing:))
        } catch {
            throw ToolError(MachineRequestProblem(.image, error).description)
        }
        do {
            request.userData = try arguments["user_data"]?.stringValue.map {
                text throws(MachineRequestProblem.Reason) in
                try GuestUserData(Data(text.utf8))
            }
        } catch {
            throw ToolError(MachineRequestProblem(.userData, error).description)
        }
        if let size = arguments["display"] {
            guard let width = size["width"]?.intValue, let height = size["height"]?.intValue else {
                throw ToolError("display needs width and height.")
            }
            request.display = DisplaySpec(width: width, height: height, scale: size["scale"]?.intValue ?? 1)
        }
        if let egress = arguments["egress"] {
            request.egress = try Self.policy(egress)
        }
        request.installationFileName = media?.name
        request.password = arguments["password"]?.stringValue
        request.enablesRemoteLogin = arguments["remote_login"]?.boolValue ?? false
        // What the ISO or the Mac holds decides; osmatesd refuses a choice it lacks before anything is copied (ADR-0115,
        // ADR-0125).
        request.windows = arguments["edition"]?.stringValue.map { WindowsChoices(edition: $0) }
        request.locale = LocaleChoices.parse(
            language: arguments["language"]?.stringValue, region: arguments["region"]?.stringValue,
            keyboard: arguments["keyboard"]?.stringValue, timeZone: arguments["time_zone"]?.stringValue)
        request.productKey = arguments["product_key"]?.stringValue
        if let engine = arguments["engine"]?.stringValue {
            guard let kind = VirtualMachineEngineKind(rawValue: engine) else {
                throw ToolError("engine is virtualization or hypervisor, not \(engine).")
            }
            request.engine = kind
        }
        // An agent's machine shares nothing with the Mac until the person turns it on (ADR-0045).
        request.clipboard = .off
        // Its window opens, as vm_start's does by default (ADR-0233).
        request.start = arguments["start"]?.boolValue == true ? CreationStart() : nil
        try await checkBeforeTheJob(request, template: template)
        return try await runJob(.createMachine(request), arguments, context, media: media.map(HandedSource.init))
    }

    // Another app's machine, read through the descriptors of what the path holds; osmatesd takes the template of the
    // system it finds (ADR-0117, ADR-0147). `check` reads it and creates nothing.
    func importMachine(_ arguments: [String: JSONValue], _ context: MCPCallContext) async throws -> MCPToolOutcome {
        let path = try Self.string(arguments, "path")
        guard path.hasPrefix("/") || path.hasPrefix("~") else {
            throw ToolError("path is an absolute path on this Mac, not \(path).")
        }
        let source = try openSource((path as NSString).expandingTildeInPath)
        if arguments["resume"]?.boolValue == true {
            return try await runJob(
                .resumeCreation(try Self.string(arguments, "name")), arguments, context, media: source)
        }
        if arguments["check"]?.boolValue == true {
            let survey = try await service.surveyImport(source)
            return .result(
                MCPToolResult(
                    content: [.text(Self.describe(survey))], structuredContent: try JSONValue(encoding: survey)))
        }
        var request = MachineRequest(
            name: arguments["name"]?.stringValue ?? "", image: MachineTemplate.importID, cpuCount: 0, memorySize: 0,
            diskSize: 0)
        request.cpuCount = arguments["cpus"]?.intValue ?? 0
        request.memorySize = arguments["memory_gib"]?.intValue.map { UInt64(clamping: $0) << 30 } ?? 0
        request.diskSize = 0
        if arguments["new_identity"]?.boolValue == true {
            guard arguments["system_uuid"] == nil else {
                throw ToolError("new_identity and system_uuid cannot both be given.")
            }
            request.importIdentity = .new
        } else if let text = arguments["system_uuid"]?.stringValue {
            guard let uuid = UUID(uuidString: text) else { throw ToolError("system_uuid is not a UUID.") }
            request.importIdentity = .systemUUID(uuid)
        } else {
            request.importIdentity = .keep
        }
        request.password = arguments["password"]?.stringValue
        request.user = arguments["user"]?.stringValue
        if arguments["other_disks"]?.boolValue == false {
            request.importOtherDisks = false
        }
        request.installationFileName = source.name
        // An agent's machine shares nothing with the Mac until the person turns it on (ADR-0045).
        request.clipboard = .off
        return try await runJob(.createMachine(request), arguments, context, media: source)
    }

    // What the check says: what was found, the identity, what stays behind and the preparation.
    public static func describe(_ survey: ImportSurvey) -> String {
        var lines = [survey.sourceLine + ".", survey.identityLine]
        if let cpus = survey.cpuCount, let memory = survey.memorySize {
            lines.append("Its settings give \(cpus) CPUs and \(memory >> 30) GiB of memory.")
        }
        if let raised = survey.raisedCPUCountLine {
            lines.append(raised)
        }
        // BitLocker's note is among what stays behind.
        lines += survey.preparationNotes.filter { $0 != .bitLocker }.map(\.text)
        lines += LeftBehind.listed(survey.leftBehindLines)
        let steps = survey.preparationSteps
        guard !steps.isEmpty else { return lines.joined(separator: "\n") }
        lines.append("Before the import, in the other app:")
        lines += steps.enumerated().map { "\($0.offset + 1). \($0.element)" }
        lines.append(
            "The preparation disc is saved from the app's import form, or with `osmates vm import "
                + "--preparation-disc <file>`."
                + (survey.system == .windows ? " " + ImportSurvey.helloOnlyText : ""))
        return lines.joined(separator: "\n")
    }

    // Taken names, an IPSW's minimums and a checksum file beside the image's URL are the job's to find.
    private func checkBeforeTheJob(_ request: MachineRequest, template: MachineTemplate) async throws {
        let problems = request.problems(template: template, host: try await service.status().host)
        let refusal = problems.first { problem in
            if case .checksumRequired = problem.reason { return false }
            return problem.severity == .error
        }
        if let refusal { throw ServiceError.machineRequestRefused(refusal) }
    }

    func startRequest(_ arguments: [String: JSONValue]) throws -> JobRequest {
        let readiness: MachineReadiness =
            switch arguments["wait_for"]?.stringValue ?? "running" {
            case "running": .running
            case "agent": .agent
            default: throw ToolError("wait_for must be running or agent.")
            }
        // An agent's macOS machine waits for one of the two that run to stop, unless it asks to be refused (ADR-0104).
        let options = StartOptions(
            opensWindow: arguments["open_window"]?.boolValue ?? true,
            withoutNetwork: arguments["network"]?.boolValue == false, queue: arguments["queue"]?.boolValue ?? true,
            inRecovery: arguments["recovery"]?.boolValue ?? false)
        return .startMachine(name: try Self.string(arguments, "name"), readiness: readiness, options: options)
    }

    func cloneMachine(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        var preset: MachinePreset?
        if let name = arguments["preset"]?.stringValue {
            guard let named = MachinePreset(rawValue: name) else { throw ToolError("\(name) is not a preset.") }
            preset = named
        }
        // Without a source, the template for agents; osmatesd refuses the clone when there is none (ADR-0162).
        var sourceName = arguments["source"]?.stringValue
        if sourceName == nil {
            guard arguments["snapshot"] == nil else { throw ToolError("snapshot goes with a source.") }
            let machines = try await service.library().machines.compactMap(\.configuration)
            sourceName = AgentTemplate.newest(in: machines)?.name
        }
        var request = CloneRequest(
            source: sourceName, snapshot: arguments["snapshot"]?.stringValue,
            name: try Self.string(arguments, "name"), isEphemeral: arguments["ephemeral"]?.boolValue ?? false,
            boundToSession: arguments["bind_to_session"]?.boolValue ?? false, clipboard: .off, preset: preset,
            keepsIdentifier: arguments["keep_identifier"]?.boolValue ?? false,
            force: arguments["force"]?.boolValue ?? false)
        request.name = MachineName.normalized(request.name)
        try MachineName.validate(request.name)
        var source: MachineInfo?
        if let sourceName {
            source = try? await service.info(of: sourceName)
            // By identifier, which a rename meanwhile leaves valid (ADR-0235).
            request.source = source?.status.id.description ?? sourceName
        }
        let forwards = source?.configuration?.forwards
        let sourceEgress = source?.egress?.policy ?? .open
        // The source's rules, or a sandbox's, under a narrower mode; osmatesd refuses a wider one (ADR-0086).
        if let text = arguments["egress_mode"]?.stringValue {
            guard let mode = EgressMode(rawValue: text), mode != .open else {
                throw ToolError("egress_mode is allowlist or blocked.")
            }
            let rules = preset.map { $0.egress(from: sourceEgress).policy.rules } ?? sourceEgress.rules
            request.egress = EgressPolicy(mode: mode, rules: rules)
        }
        let clone = try await service.cloneMachine(request)
        let from = clone.origin?.name ?? sourceName ?? AgentTemplate.spoken
        var notes: [String] = []
        if let preset = clone.preset {
            notes.append(Self.describe(preset, of: clone))
            notes.append("Its network access: \(clone.egressPolicy).")
            let leftOut = Self.sandboxLeftOut(clone, source: sourceEgress)
            if !leftOut.isEmpty {
                notes.append(Self.describe(leftOut: leftOut, of: from) + " Only the person adds one back.")
            }
        }
        if clone.isEphemeral { notes.append("It is deleted when it stops.") }
        if clone.owner != nil { notes.append("It stops when this session ends.") }
        if let note = MacICloud.cloneNote(clone, forAgent: true) { notes.append(note) }
        if let forwards, !forwards.isEmpty {
            notes.append(
                "Forwards are not cloned: a Mac port serves one machine at a time. Give the clone its own with "
                    + "vm_forward.")
        }
        if clone.operatingSystem == .windows {
            notes.append(Self.windowsCloneLicense)
        }
        let identity =
            clone.origin?.keptIdentifier == true
            ? "with a new MAC address and the machine identifier of \(from)" : "with a new identity and MAC address"
        return MCPToolResult(
            content: [
                .text(
                    (["Cloned \(from) as \(Self.named(clone)), \(identity). Start it with vm_start."] + notes)
                        .joined(separator: " "))
            ],
            structuredContent: try GuestData.json(clone, marking: GuestFields.configuration))
    }

    // A new name for the person and other sessions to read; the host name stays the person's (ADR-0235).
    func renameMachine(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try Self.string(arguments, "vm")
        let name = MachineName.normalized(try Self.string(arguments, "name"))
        try MachineName.validate(name)
        let before = try await service.info(of: machine)
        let info = try await service.change(.rename(name: name, hostName: nil), of: before.status.id.description)
        guard let configuration = info.configuration else { throw ToolError("\(machine) is not in the library.") }
        let text =
            before.status.name == info.status.name
            ? "\(info.status.name) keeps its name." : "Renamed \(before.status.name) to \(info.status.name)."
        return MCPToolResult(
            content: [.text(text + " Its host name stays \(configuration.hostName).")],
            structuredContent: try GuestData.json(configuration, marking: GuestFields.configuration))
    }

    // A suspended machine stops only with its memory discarded (ADR-0064).
    func stopMachine(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try await machine(named: arguments, includingSuspended: true)
        let force = arguments["force"]?.boolValue ?? false
        let discards = arguments["discard_memory"]?.boolValue ?? false
        let diff = try await service.stop(machine.id, force: force, workspace: .take, discardingMemory: discards)
        if machine.state == .suspended {
            return MCPToolResult(
                content: [.text("Discarded \(machine.name)'s saved memory; it is stopped.")],
                structuredContent: ["outcome": "memoryDiscarded"])
        }
        guard !force else {
            return MCPToolResult(
                content: [.text("Powered \(machine.name) off.")], structuredContent: ["outcome": "poweredOff"])
        }
        var text = "Asked \(machine.name) to shut down."
        var fields: [String: JSONValue] = ["outcome": "shutdown"]
        if let diff {
            text +=
                " It takes its workspace's diff first, to \(diff), with the report beside it; vm_events names them "
                + "once taken."
            fields["workspaceDiff"] = .string(diff)
        }
        let status = try? await service.virtualMachines().first { $0.id == machine.id }
        if status?.shutdownWait != nil, let detail = status?.detail {
            text += " " + detail
            fields["detail"] = .string(detail)
        }
        return MCPToolResult(content: [.text(text)], structuredContent: .object(fields))
    }

    func resizeDisplay(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let name = try Self.string(arguments, "vm")
        guard let width = arguments["width"]?.intValue, let height = arguments["height"]?.intValue else {
            throw ToolError("vm_resize needs width and height.")
        }
        let display = try Self.displayIndex(arguments)
        let result = try await service.resizeDisplay(
            of: name, display: display, width: width, height: height, scale: arguments["scale"]?.intValue)
        let verification = result.verification
        var text = "Display \(display == 0 ? "" : "\(display) ")of \(name). \(verification)"
        if case .shown = result.outcome {
            text +=
                " The guest lays its screen out again for a moment: screen_wait until stable, then take a new "
                + "screenshot; coordinates are of the new size."
        }
        return MCPRecovery.checked(
            MCPToolResult(
                content: [.text(text)],
                structuredContent: [
                    "result": try GuestData.json(result, marking: []),
                    "verification": try JSONValue(encoding: verification),
                ]),
            verification)
    }

    func setAppsOnly(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let name = try Self.string(arguments, "vm")
        guard let on = arguments["on"]?.boolValue else { throw ToolError("vm_apps_only needs on, true or false.") }
        let state = try await service.setSeamless(machine: name, on: on)
        return MCPToolResult(
            content: [.text(Self.describe(state))], structuredContent: ["appsOnly": try JSONValue(encoding: state)])
    }

    func signIn(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let name = try Self.string(arguments, "vm")
        let verification = try await service.signIn(name, assumingLocked: arguments["locked"]?.boolValue ?? false)
        return MCPRecovery.checked(
            MCPToolResult(
                content: [.text("Sign-in to \(name). \(verification)")],
                structuredContent: ["verification": try JSONValue(encoding: verification)]),
            verification)
    }

    func snapshot(_ arguments: [String: JSONValue], _ context: MCPCallContext) async throws -> MCPToolOutcome {
        let name = try Self.string(arguments, "vm")
        let includingMemory = arguments["include_memory"]?.boolValue ?? false
        let snapshotName = arguments["name"]?.stringValue
        if let snapshotName {
            try SnapshotRecord.validate(name: snapshotName)
        }
        let force = arguments["force"]?.boolValue ?? false
        let request = JobRequest.snapshot(
            machine: name, name: snapshotName, includingMemory: includingMemory, force: force)
        guard includingMemory else {
            _ = try Self.waitSeconds(arguments)
            let snapshot = try await service.createSnapshot(
                of: name, named: snapshotName, includingMemory: false, force: force)
            return .result(Self.render(.snapshot(snapshot), of: name))
        }
        return try await runJob(request, arguments, context)
    }

    func listSnapshots(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let name = try Self.string(arguments, "vm")
        // What deleting each frees takes a file system call per file, past the bound a listing has (ADR-0079).
        let snapshots = try await service.snapshots(of: name, includingReclaimableBytes: false)
        let lines = snapshots.isEmpty ? [] : [Self.sharedBlocks] + snapshots.map(Self.describe)
        var budget = GuestMarkup.Budget()
        // A program in the guest named its own snapshots, so their names are marked too (ADR-0131).
        let listed = JSONValue.array(
            try snapshots.map {
                try GuestData.json($0, marking: GuestFields.under("record", GuestFields.snapshotFields(of: $0.record)))
            })
        return MCPToolResult(
            content: [.text(lines.isEmpty ? "\(name) has no snapshots." : lines.joined(separator: "\n"))],
            structuredContent: GuestData.bounded(["snapshots": listed], budget: &budget))
    }

    func logs(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let name = try Self.string(arguments, "vm")
        guard let source = MachineLogSource(rawValue: arguments["source"]?.stringValue ?? "console") else {
            throw ToolError("source must be console, worker, events or egress.")
        }
        let limit = arguments["max_bytes"]?.intValue ?? Self.defaultLog
        guard (1...Self.maximumLog).contains(limit) else {
            throw ToolError("max_bytes must be between 1 and \(Self.maximumLog).")
        }
        let text = try await service.log(source, of: name, limit: limit)
        var budget = GuestMarkup.Budget()
        // The worker and events logs quote the guest too (ADR-0102).
        let marked: GuestMarkup.Source =
            switch source {
            case .console: .consoleLog
            case .worker: .workerLog
            case .events: .eventsLog
            case .egress: .egressLog
            }
        let page = GuestMarkup.payload(Data(text.utf8), source: marked, fromEnd: true, isEnd: true, budget: &budget)
        return MCPToolResult(
            content: [
                .text(
                    text.isEmpty
                        ? "\(name)'s \(source.rawValue) log is empty."
                        : "The end of \(name)'s \(source.rawValue) log:\n" + page.text)
            ],
            structuredContent: ["source": .string(source.rawValue), "text": GuestData.payload(page)])
    }

    static let defaultLog = 16 << 10
    static let maximumLog = 32 << 10
    static let maximumEvents = 100

    // What an agent reads beside a refusal of a machine's network access (ADR-0242).
    public static let refusalWords =
        "A refusal by a machine's network access is the person's choice, not a network fault: ask for the "
        + "destination with vm_egress request and a reason, and don't look for a way around it."

    func events(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = arguments["vm"] == nil ? nil : try Self.string(arguments, "vm")
        let after = arguments["after"]?.intValue.map { UInt64(max(0, $0)) }
        let wait = arguments["wait_seconds"]?.intValue ?? 0
        guard (0...Self.maximumWait).contains(wait) else {
            throw ToolError("wait_seconds is at most \(Self.maximumWait).")
        }
        let events = try await service.events(after: after, of: machine, waiting: .seconds(wait))
        // At most 100 a call, and fewer when the guest's words in them fill the budget (ADR-0102).
        var budget = GuestMarkup.Budget()
        var lines: [String] = []
        var listed: [JSONValue] = []
        for event in events.prefix(Self.maximumEvents) {
            let line = GuestData.text(
                "#\(event.sequence) \(host: event.date.formatted(.iso8601)) \(host: event.name): \(event.kind)")
            let json = try GuestData.json(event)
            let text = line.utf8.count + 1
            guard budget.charge(text: text, json: Self.jsonSize(json)) else { break }
            lines.append(line)
            listed.append(json)
        }
        let last = events.prefix(lines.count).last?.sequence ?? after ?? 0
        let more = lines.count < events.count ? " More events follow: ask again with after \(last)." : ""
        let refused = events.prefix(lines.count).contains { if case .egressBlocked = $0.kind { true } else { false } }
        return MCPToolResult(
            content: [
                .text(
                    (lines.isEmpty ? "No new events." : lines.joined(separator: "\n"))
                        + (refused ? "\n" + Self.refusalWords : "")
                        + "\nAsk for later ones with after \(last).\(more)")
            ],
            structuredContent: ["events": .array(listed), "after": .number(Double(last))])
    }
}

// Snapshots as tools word them (ADR-0079), with sizes in GiB (ADR-0124).
extension VirtualMachineToolbox {
    static let sharedBlocks =
        "A snapshot's files count blocks it shares with the machine's disk, so deleting one frees less."

    // String(format:), so that every Mac writes a point.
    public static func gibibytes(_ bytes: UInt64) -> String {
        String(format: "%.1f", Double(bytes) / Double(1 << 30))
    }

    // As `vm info` and `vm_info` name it: "before-update (64 GiB disk, files 3.1 GiB)".
    static func describe(_ snapshot: SnapshotRecord, files: SpaceUsage?) -> String {
        let sizes =
            ["\(snapshot.hardware.diskSize >> 30) GiB disk"]
            + (files.map { ["files \(gibibytes($0.allocated)) GiB"] } ?? [])
        let name =
            [.guest, .beforeGuestRevert].contains(snapshot.origin.kind)
            ? GuestMarkup.inline(snapshot.name) : snapshot.name
        return "\(name) (\(sizes.joined(separator: ", ")))"
    }

    // Its identifier first, as a name several automatic snapshots share does not tell them apart.
    public static func describe(_ details: SnapshotDetails) -> String {
        let snapshot = details.record
        var parts = [snapshot.contents, snapshot.createdAt.formatted(.iso8601), origin(of: snapshot)]
        parts.append("\(snapshot.hardware.diskSize >> 30) GiB disk")
        if let files = details.space {
            parts.append("files \(gibibytes(files.allocated)) GiB")
        }
        if let bytes = details.reclaimableBytes {
            parts.append("frees about \(gibibytes(bytes)) GiB")
        }
        if snapshot.isKept {
            parts.append("kept")
        }
        let name =
            [.guest, .beforeGuestRevert].contains(snapshot.origin.kind)
            ? GuestMarkup.inline(snapshot.name) : snapshot.name
        return "\(snapshot.id) \(name) (" + parts.joined(separator: ", ") + ")"
    }

    // The app's Windows driver set the guest got, and what a start installs next (ADR-0114).
    public static func describeDrivers(of machine: MachineDetails) -> String {
        let current = WindowsDriverSet.current
        let pending =
            machine.windowsDriversUndone == current.id
            ? "this app's \(current.name) was undone by a revert and installs with "
                + "`osmates vm start \(machine.hostName) --install-drivers`."
            : "this app's \(current.name) installs at the next cold start, after a snapshot."
        guard let record = machine.windowsDrivers else { return "Windows drivers: not recorded; " + pending }
        let day = record.date.formatted(
            Date.VerbatimFormatStyle(
                format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)", timeZone: .current,
                calendar: Calendar(identifier: .gregorian)))
        let line =
            record.isSetup
            ? "Windows drivers: \(record.name), since setup"
            : "Windows drivers: \(record.name), installed \(day)"
                + (record.snapshotName.map { " after snapshot \"\($0)\"" } ?? "") + ": \(record.results.spoken)"
        return record.set == current.id ? line + "." : line + "; " + pending
    }

    // OSMates never activates Windows; a clone is another PC to it (ADR-0114).
    public static let windowsCloneLicense = "Windows sees the clone as another PC, which needs a license of its own."

    public static func origin(of snapshot: SnapshotRecord) -> String {
        switch snapshot.origin {
        case .manual: "taken by hand"
        case .agentSession(let mark):
            "as \(mark.clientName)'s session began" + (mark.isLive ? ", live" : ", ended")
        case .agent(let client): "taken by agent \(client)"
        case .beforeRevert(let target, nil): "before a revert to \(target)"
        case .beforeRevert(_, let client?): "before undoing \(client)'s session"
        case .schedule(let schedule): "\(schedule.rawValue) schedule"
        case .beforeUpdate(let from, let to): "before its first start on OSMates \(to.version), after \(from.version)"
        case .beforeDrivers(let set, _): "before OSMates installed Windows drivers \(set)"
        case .guest: "asked for by a program in the machine"
        case .beforeGuestRevert: "before a program in the machine reverted it"
        case .codeSession(let agent, _): "as osmates code opened \(agent.title)"
        case .beforeMacOSUpdate(let mark): mark.reason
        case .beforeFirmwareUpdate(let from, let to):
            "before its firmware went from \(from.map { "EDK2 \($0)" } ?? "an unrecorded build") to EDK2 \(to)"
        }
    }
}

extension VirtualMachineToolbox {
    // "Build Server (build-server)", with the host name only when it differs from the name (ADR-0235).
    static func named(_ machine: some ConfiguredMachine) -> String {
        machine.hostName == machine.name ? machine.name : "\(machine.name) (\(machine.hostName))"
    }
}
