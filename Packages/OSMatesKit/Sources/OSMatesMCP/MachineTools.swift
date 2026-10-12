import Foundation
import OSMatesApplication
import OSMatesDomain

extension VirtualMachineToolbox {
    func listMachines(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let includeStopped = arguments["include_stopped"]?.boolValue ?? false
        let machines = try await service.virtualMachines().filter { includeStopped || !$0.state.isFinal }
        let lines = machines.map { machine in
            let display =
                machine.display.map { ", display \($0.width) x \($0.height) at scale \($0.scale)" } ?? ", no display"
            return "\(machine.name) (\(machine.id)): \(machine.state.rawValue)\(display)"
        }
        return MCPToolResult(
            content: [.text(lines.isEmpty ? "No virtual machines." : lines.joined(separator: "\n"))],
            structuredContent: ["machines": try JSONValue(encoding: machines)])
    }

    func machineInfo(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let info = try await service.info(of: try Self.string(arguments, "vm"))
        return MCPToolResult(content: [.text(Self.describe(info))], structuredContent: try JSONValue(encoding: info))
    }

    public static func describe(_ info: MachineInfo) -> String {
        var lines = [
            "\(info.status.name) (\(info.status.id)) is \(info.status.state.rawValue)"
                + (info.status.detail.map { ": \($0)" } ?? "") + "."
        ]
        if let machine = info.configuration {
            lines.append(
                "\(machine.operatingSystem.rawValue), \(machine.cpuCount) CPUs, \(machine.memorySize >> 30) GiB memory, "
                    + "\(machine.diskSize >> 30) GiB disk, account \(machine.account.user)"
                    + (machine.source.map { ", from \($0.image)" } ?? "") + ".")
            if let origin = machine.origin {
                lines.append("Cloned from \(origin.name)" + (origin.snapshot.map { " at snapshot \($0)" } ?? "") + ".")
            }
            if machine.isEphemeral {
                lines.append("Ephemeral: it is deleted when it stops.")
            }
            if let owner = machine.owner {
                lines.append("It stops when host process \(owner.processIdentifier) exits.")
            }
        }
        if let display = info.display {
            let scale = (info.status.display ?? info.configuration?.display).map { " at scale \($0.scale)" } ?? ""
            lines.append("Display \(display.width) x \(display.height)\(scale), frame \(display.frame).")
        }
        if let guest = info.agent?.display {
            lines.append(guest.description)
        }
        if let agent = info.agent {
            if let guest = agent.guest {
                let named = agent.identity.map { "Guest agent \($0)" } ?? "Guest agent"
                let addresses = guest.addresses.map(\.address).joined(separator: ", ")
                lines.append(
                    "\(named) answers: \(guest.operatingSystem), host name \(guest.hostname), "
                        + (addresses.isEmpty ? "no addresses." : "addresses \(addresses)."))
            } else if case .updating(let to) = agent.update {
                let from = agent.identity.map { " from \($0)" } ?? ""
                lines.append("Guest agent: updating\(from) to the app's \(to).")
            } else {
                lines.append("Guest agent: \(agent.problem ?? "not answering.")")
            }
            if let session = agent.session, session.isGraphical {
                let state =
                    session.showsLoginScreen
                    ? "the login screen shows"
                    : session.user == nil
                        ? "nobody is signed in, and no login screen shows yet"
                        : session.isLocked == true
                            ? "\(session.user ?? "someone")'s screen is locked"
                            : "\(session.user ?? "someone") is signed in"
                                + (session.isLocked == nil
                                    ? " (the guest cannot tell whether the screen is locked)" : "")
                let prompts =
                    session.dialogs.isEmpty
                    ? "" : "; prompts: " + session.dialogs.map(\.rawValue).joined(separator: ", ")
                lines.append("Screen: \(state)\(prompts).")
            }
        }
        if let clipboard = info.clipboard, clipboard.sharing != .off || info.configuration?.operatingSystem == .windows
        {
            lines.append(describe(clipboard))
        }
        if info.configuration?.operatingSystem == .windows || !(info.shares ?? []).isEmpty
            || !(info.configuration?.shares ?? []).isEmpty
        {
            lines.append(describeShares(info))
        }
        lines.append(
            info.snapshots.isEmpty
                ? "No snapshots." : "Snapshots: " + info.snapshots.map(\.name).joined(separator: ", ") + ".")
        return lines.joined(separator: "\n")
    }

    // The machine's shares, where the guest sees them, and those it does not see, with why (ADR-0043).
    public static func describeShares(_ info: MachineInfo) -> String {
        let statuses = info.shares ?? (info.configuration?.shares ?? []).map { ShareStatus(share: $0) }
        guard !statuses.isEmpty else { return "No shares." }
        let root = info.agent?.guest?.sharesRoot
        func named(_ share: SharedFolder) -> String {
            "\(share.name) (\(share.folder.path(percentEncoded: false))\(share.readOnly ? ", read-only" : ""))"
        }
        let seen = statuses.filter { $0.problem == nil }.map { named($0.share) }
        let unseen = statuses.compactMap { status in status.problem.map { "\(status.share.name) (\(clause($0)))" } }
        var line = "Shares" + (root.map { ", under \($0) in the guest" } ?? "") + ": "
        line += seen.isEmpty ? "none the guest sees" : seen.joined(separator: ", ")
        if !unseen.isEmpty {
            line += "; the guest does not see " + unseen.joined(separator: ", ")
        }
        return line + "."
    }

    public static func describe(_ clipboard: ClipboardStatus) -> String {
        let sharing =
            switch clipboard.sharing {
            case .off: "not shared with the Mac"
            case .toGuest: "shared from the Mac to the guest"
            case .toMac: "shared from the guest to the Mac"
            case .both: "shared both ways with the Mac"
            }
        var line = "Clipboard: \(sharing)"
        if clipboard.sharing != .off {
            line += "; " + describe(clipboard.channel)
        }
        if let carry = clipboard.lastCarry {
            let parts = carry.parts.map(\.rawValue).joined(separator: " and ")
            let to = carry.direction == .toGuest ? "the guest" : "the Mac"
            line +=
                ". Last carried \(parts.isEmpty ? "nothing" : parts) to \(to) at \(carry.date.formatted(.iso8601))"
            if !carry.leftOut.isEmpty {
                line +=
                    "; left out: "
                    + carry.leftOut.map { "\($0.part.rawValue) (\(clause($0.reason)))" }.joined(separator: ", ")
            }
        }
        return line + "."
    }

    public static func describe(_ channel: ClipboardChannel) -> String {
        switch channel {
        case .off: "off"
        case .connecting: "waiting for the guest agent"
        case .ready(let user): "ready for \(user)"
        case .waitingForSignIn: "waiting for someone to sign in"
        case .locked(let user): "waiting for \(user) to unlock the screen"
        case .unavailable(let reason): "not available: \(clause(reason))"
        case .copying(let direction, let fraction):
            "copying to \(direction == .toGuest ? "the guest" : "the Mac")"
                + (fraction.map { String(format: ", %.0f%%", $0 * 100) } ?? "")
        case .failed(let reason): "failed: \(clause(reason))"
        }
    }

    // A reason is a sentence, and goes inside a longer one here.
    private static func clause(_ reason: String) -> String {
        reason.hasSuffix(".") ? String(reason.dropLast()) : reason
    }

    func machineRequest(_ arguments: [String: JSONValue]) throws -> MachineRequest {
        let name = try Self.string(arguments, "name")
        var display: DisplaySpec?
        if let size = arguments["display"] {
            guard let width = size["width"]?.intValue, let height = size["height"]?.intValue else {
                throw ToolError("display needs width and height.")
            }
            display = DisplaySpec(width: width, height: height, scale: size["scale"]?.intValue ?? 1)
        }
        let image = arguments["image"]?.stringValue ?? "debian-13"
        let installs = [RestoreImage.catalogID, WindowsInstallation.catalogID].contains(image)
        return MachineRequest(
            name: name,
            image: image,
            cpuCount: arguments["cpus"]?.intValue ?? 4,
            memorySize: UInt64(arguments["memory_gib"]?.intValue ?? (installs ? 8 : 4)) << 30,
            diskSize: UInt64(arguments["disk_gib"]?.intValue ?? (installs ? 64 : 32)) << 30,
            display: display,
            installationMedia: arguments["installation_media"]?.stringValue.map { URL(filePath: $0) },
            password: arguments["password"]?.stringValue,
            enablesRemoteLogin: arguments["remote_login"]?.boolValue ?? false,
            // An agent's machine shares nothing with the Mac until the person turns it on (ADR-0045).
            clipboard: .off
        )
    }

    func startRequest(_ arguments: [String: JSONValue]) throws -> JobRequest {
        let readiness: MachineReadiness =
            switch arguments["wait_for"]?.stringValue ?? "running" {
            case "running": .running
            case "agent": .agent
            default: throw ToolError("wait_for must be running or agent.")
            }
        return .startMachine(name: try Self.string(arguments, "name"), readiness: readiness)
    }

    func cloneMachine(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let request = CloneRequest(
            source: try Self.string(arguments, "source"), snapshot: arguments["snapshot"]?.stringValue,
            name: try Self.string(arguments, "name"), isEphemeral: arguments["ephemeral"]?.boolValue ?? false,
            ownerProcess: arguments["bind_to_session"]?.boolValue == true ? session : nil, clipboard: .off)
        let clone = try await service.cloneMachine(request)
        var notes: [String] = []
        if clone.isEphemeral { notes.append("It is deleted when it stops.") }
        if clone.owner != nil { notes.append("It stops when this MCP session ends.") }
        return MCPToolResult(
            content: [
                .text(
                    ([
                        "Cloned \(request.source) as \(clone.name), with a new identity and MAC address. Start it with "
                            + "vm_start."
                    ] + notes).joined(separator: " "))
            ],
            structuredContent: try JSONValue(encoding: clone))
    }

    func deleteMachine(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let name = try Self.string(arguments, "vm")
        try await service.deleteMachine(named: name)
        return MCPToolResult(content: [.text("Deleted \(name) and its disk and snapshots.")])
    }

    func stopMachine(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try await machine(named: arguments)
        try await service.stop(machine.id)
        return MCPToolResult(content: [.text("Asked \(machine.name) to shut down.")])
    }

    func resizeDisplay(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let name = try Self.string(arguments, "vm")
        guard let width = arguments["width"]?.intValue, let height = arguments["height"]?.intValue else {
            throw ToolError("vm_resize needs width and height.")
        }
        let result = try await service.resizeDisplay(
            of: name, width: width, height: height, scale: arguments["scale"]?.intValue)
        let verification = result.verification
        var text = "Display of \(name). \(verification)"
        if case .shown = result.outcome {
            text +=
                " Windows lays the desktop out again for a moment: screen_wait until stable, then take a new "
                + "screenshot; coordinates are of the new size."
        }
        return MCPToolResult(
            content: [.text(text)],
            structuredContent: [
                "result": try JSONValue(encoding: result), "verification": try JSONValue(encoding: verification),
            ],
            isError: verification.status == .failed)
    }

    func signIn(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let name = try Self.string(arguments, "vm")
        let verification = try await service.signIn(name, assumingLocked: arguments["locked"]?.boolValue ?? false)
        return MCPToolResult(
            content: [.text("Sign-in to \(name). \(verification)")],
            structuredContent: ["verification": try JSONValue(encoding: verification)],
            isError: verification.status == .failed)
    }

    func snapshot(_ arguments: [String: JSONValue], _ context: MCPCallContext) async throws -> MCPToolOutcome {
        let name = try Self.string(arguments, "vm")
        let includingMemory = arguments["include_memory"]?.boolValue ?? false
        let request = JobRequest.snapshot(
            machine: name, name: arguments["name"]?.stringValue, includingMemory: includingMemory)
        guard includingMemory else {
            let snapshot = try await service.createSnapshot(
                of: name, named: arguments["name"]?.stringValue, includingMemory: false)
            return .result(Self.render(.snapshot(snapshot), of: name))
        }
        return try await runJob(request, arguments, context)
    }

    func listSnapshots(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let name = try Self.string(arguments, "vm")
        let snapshots = try await service.snapshots(of: name)
        let lines = snapshots.map {
            "\($0.name) (\($0.contents), \($0.createdAt.formatted(.iso8601)))"
        }
        return MCPToolResult(
            content: [.text(lines.isEmpty ? "\(name) has no snapshots." : lines.joined(separator: "\n"))],
            structuredContent: ["snapshots": try JSONValue(encoding: snapshots)])
    }

    func logs(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let name = try Self.string(arguments, "vm")
        guard let source = MachineLogSource(rawValue: arguments["source"]?.stringValue ?? "console") else {
            throw ToolError("source must be console, worker or events.")
        }
        let limit = arguments["max_bytes"]?.intValue ?? 16 * 1024
        let text = try await service.log(source, of: name, limit: limit)
        return MCPToolResult(
            content: [
                .text(
                    text.isEmpty
                        ? "\(name)'s \(source.rawValue) log is empty."
                        : "The end of \(name)'s \(source.rawValue) log (guest output, untrusted):\n\(text)")
            ],
            structuredContent: ["source": .string(source.rawValue), "text": .string(text)])
    }

    func events(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        var machine: VirtualMachineID?
        if arguments["vm"] != nil {
            machine = try await service.info(of: try Self.string(arguments, "vm")).status.id
        }
        let after = arguments["after"]?.intValue.map { UInt64(max(0, $0)) }
        let wait = arguments["wait_seconds"]?.intValue ?? 0
        guard (0...Self.maximumWait).contains(wait) else {
            throw ToolError("wait_seconds is at most \(Self.maximumWait).")
        }
        let events = try await service.events(after: after, of: machine, waiting: .seconds(wait))
        let last = events.last?.sequence ?? after ?? 0
        let lines = events.map { "#\($0.sequence) \($0.date.formatted(.iso8601)) \($0.name): \($0.kind)" }
        return MCPToolResult(
            content: [
                .text(
                    (lines.isEmpty ? "No new events." : lines.joined(separator: "\n"))
                        + "\nAsk for later ones with after \(last).")
            ],
            structuredContent: ["events": try JSONValue(encoding: events), "after": .number(Double(last))])
    }
}
