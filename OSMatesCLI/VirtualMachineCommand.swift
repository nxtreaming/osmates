import ArgumentParser
import Foundation
import OSMatesAPI
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesMCP
import OSMatesXPC

struct VirtualMachineCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vm",
        abstract: """
            Create, clone, start, list, change, suspend, stop and delete virtual machines, see and control them, and \
            run programs, copy files and use the clipboard in their guests.
            """,
        subcommands: [
            Create.self, Import.self, Export.self, Clone.self, Rename.self, MoveTo.self, Volumes.self, Start.self,
            List.self,
            Info.self, Settings.self,
            Disc.self, USB.self, RemountShares.self,
            Suspend.self,
            Stop.self, Restart.self, Pause.self, Resume.self, Control.self, UndoSession.self, Delete.self,
            Compact.self, UpdateMacOS.self, UpdateFirmware.self, Egress.self,
            Images.self, SignIn.self, Password.self, Resize.self, Logs.self, Events.self,
            Screenshot.self, Text.self, Elements.self, Act.self, Wait.self, TypeText.self, Key.self, Move.self,
            Click.self, Drag.self,
            Scroll.self, Exec.self, Copy.self, Clipboard.self,
        ]
    )

    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Start a machine by name, or from a spec file; a suspended machine resumes where it was.",
            discussion: """
                A macOS machine is refused while two macOS machines run, and any machine while OSMates Free runs two. \
                The command then exits 75, unless --queue makes it wait.

                A machine whose network doesn't start stops and says why. --no-network starts it once without its \
                network device.

                A cold start of Windows installs the app's Windows drivers once per set, after a snapshot, before its \
                agent serves.

                --recovery starts a shut-down macOS machine once in macOS Recovery. Its guest agent doesn't run \
                there, and its next start boots macOS.

                Start, stop and suspend: https://osmates.com/docs/power

                Examples:
                $ osmates vm start dev --wait agent
                $ osmates vm start win --no-window
                $ osmates vm start mac --recovery
                """)

        enum Readiness: String, ExpressibleByArgument, CaseIterable {
            case none, running, agent
        }

        @Argument(
            help: "A machine's name, host name or identifier, or the path of a VirtualMachineSpec JSON file.",
            completion: .file(extensions: ["json"]))
        var machine: String

        @Option(
            help: ArgumentHelp(
                "What to wait for.",
                discussion: """
                    agent also waits for the guest agent, then prints the guest's addresses, whether it reaches the \
                    internet and resolves names, and whether its clock was set. It waits up to 10 minutes for a guest \
                    that writes to its disks while it boots.
                    """))
        var wait = Readiness.running

        @Flag(
            name: .customLong("no-window"),
            help: ArgumentHelp(
                "Start the machine with its window closed.",
                discussion: "The Dock icon opens the window. The screen and input still work."))
        var noWindow = false

        @Flag(help: "Start once without the machine's network device.")
        var noNetwork = false

        @Flag(
            help: ArgumentHelp(
                "Wait for a place instead of being refused.",
                discussion: "Two macOS machines run at once, and on OSMates Free two machines in all."))
        var queue = false

        @Flag(help: "Start a Windows machine once without its virtio GPU, on the basic display at 1024x768.")
        var basicDisplay = false

        @Flag(help: "Install this app's Windows drivers at this start, after a snapshot, whatever it got before.")
        var installDrivers = false

        @Flag(help: "Start a shut-down macOS machine once in macOS Recovery.")
        var recovery = false

        func validate() throws {
            if basicDisplay, installDrivers {
                throw ValidationError("A start on the basic display installs no drivers.")
            }
            if recovery, wait == .agent {
                throw ValidationError(
                    "--recovery waits until the machine runs: its guest agent doesn't run in macOS Recovery.")
            }
            guard machine.hasSuffix(".json") else { return }
            if basicDisplay {
                throw ValidationError(
                    "--basic-display starts a library machine; set the spec file's basicDisplay instead.")
            }
            if installDrivers {
                throw ValidationError(
                    "--install-drivers starts a library machine; a spec file's machine installs none.")
            }
            if recovery {
                throw ValidationError(
                    "--recovery starts a library machine; set the spec file's macOS boot startsInRecovery instead.")
            }
            if noWindow {
                throw ValidationError("--no-window starts a machine by its name.")
            }
            if noNetwork {
                throw ValidationError("--no-network starts a library machine; edit the spec file's network instead.")
            }
            if queue {
                throw ValidationError("--queue starts a library machine; a spec file's machine does not wait.")
            }
        }

        private var inRecovery: String {
            recovery ? " in macOS Recovery" : ""
        }

        func run() async throws {
            let service = makeService()
            let options = StartOptions(
                opensWindow: !noWindow, withoutNetwork: noNetwork, queue: queue, basicDisplay: basicDisplay,
                installsDrivers: installDrivers, inRecovery: recovery)
            if machine.hasSuffix(".json") {
                let spec = try JSONDecoder().decode(
                    VirtualMachineSpec.self, from: Data(contentsOf: URL(filePath: machine)))
                let started = try await service.start(spec)
                printNow("Starting \(started.name) (\(started.id)).")
                return
            }
            // osmatesd refuses a suspended machine's start in macOS Recovery.
            let suspended = try await service.virtualMachines().first {
                $0.state == .suspended && !recovery && MachineReference(machine).names($0)
            }
            let starting = suspended.map { status in
                "Resuming \(status.name) from memory " + (status.suspension.map { "\($0.summary)" } ?? "saved") + "."
            }
            guard wait != .none else {
                let started = try await service.startMachine(named: machine, options: options)
                if let wait = started.startWait {
                    printNow("\(started.name) is \(wait.summary).")
                } else {
                    printNow(starting ?? "Starting \(started.name)\(inRecovery) (\(started.id)).")
                }
                return
            }
            if let starting {
                printNow(starting)
            }
            let job = try await service.startJob(
                .startMachine(name: machine, readiness: wait == .agent ? .agent : .running, options: options))
            let finished = try await follow(job, in: service)
            guard case .started(let status, let guest, let readiness) = try result(of: finished) else {
                return
            }
            printNow("\(status.name) is \(VirtualMachineToolbox.state(of: status))\(inRecovery).")
            if let guest {
                printNow("Its agent answers: \(guest.operatingSystem), \(addresses(of: guest)).")
            }
            if let readiness {
                printNow("Network: \(readiness.network).")
                printNow("Clock: \(readiness.clock).")
            }
        }
    }

    struct List: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "List virtual machines, and the machines being created with their progress or why they stopped.",
            discussion: """
                A library machine's line gives its disk's size, what its bundle takes on the Mac as du counts it, and \
                its snapshots' part of that, and the volume it is on when that isn't the startup volume. A machine \
                whose volume isn't attached is offline until the volume is back. The last line names the library's \
                shared and host-only networks, the machines on each and whether it runs.
                """)

        @OptionGroup var output: OutputOptions<LibraryListing>

        func run() async throws {
            let listing = try await makeService().library(includingSpace: true)
            if output.json {
                try output.printJSON(listing)
                return
            }
            for machine in listing.machines {
                let status = machine.status
                let state = status.state.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0)
                let reason =
                    switch status.state {
                    case _ where status.workerBuild != nil:
                        "  (in a worker of OSMates \(status.workerBuild ?? ""), process "
                            + "\(status.workerProcessIdentifier.map(String.init) ?? "unknown"))"
                    case .paused: status.detail.map { "  (\($0))" } ?? ""
                    case .starting: status.startWait.map { "  (\($0.summary))" } ?? ""
                    case .suspended: status.suspension.map { "  (\($0.summary))" } ?? ""
                    case .offline: status.detail.map { "  (\($0))" } ?? ""
                    default: ""
                    }
                let compaction = machine.compaction.map { "  (compacting its disk, job \($0))" } ?? ""
                let control = status.control.map { "  (\($0.summary))" } ?? ""
                let space = Self.space(of: machine).map { "  \($0)" } ?? ""
                let volume = machine.volume.map { "  (on \($0))" } ?? ""
                let template = machine.configuration?.isTemplate == true ? "  (template)" : ""
                let named = machine.configuration.map(MachineNameArguments.named) ?? status.name
                print(
                    "\(status.id)  \(state)  \(named)\(space)\(template)\(volume)\(reason)\(compaction)\(control)")
            }
            for creation in listing.creations {
                switch creation.state {
                case .inProgress(let step, _):
                    let pause = creation.pauseReason.map { "  (paused: \($0))" } ?? ""
                    print("\(creation.id)  creating     \(creation.name): \(step)\(pause)")
                case .interrupted(let interruption):
                    print("\(creation.id)  interrupted  \(creation.name): \(interruption)")
                }
            }
            if !listing.networks.isEmpty {
                print("Networks: " + listing.networks.map(\.description).joined(separator: ", "))
            }
        }

        // "64 GiB disk, 12.4 GiB on the Mac, snapshots 3.1 GiB" (ADR-0124).
        static func space(of machine: ListedMachine) -> String? {
            guard let configuration = machine.configuration, let space = machine.space else { return nil }
            let snapshots =
                space.snapshots.isEmpty
                ? "" : ", snapshots \(VirtualMachineToolbox.gibibytes(space.snapshotsTotal.allocated)) GiB"
            return "\(configuration.diskSize >> 30) GiB disk, "
                + "\(VirtualMachineToolbox.gibibytes(space.bundle.allocated)) GiB on the Mac\(snapshots)"
        }
    }

    struct Info: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract:
                "Describe a machine: its state, system, guest agent, addresses, whether macOS lets the agent use "
                + "accessibility features, screen, snapshots, the space its disk, its bundle and each snapshot take, "
                + "how busy a machine on the OSMates engine is and how much memory OSMates takes for it.")

        @Argument(help: MachineArgument.help)
        var machine: String

        @OptionGroup var output: OutputOptions<MachineInfo>

        func run() async throws {
            let service = makeService()
            let info = try await service.info(of: machine, includingSpace: true)
            if output.json {
                try output.printJSON(info)
                return
            }
            let refusal = try await VirtualMachineToolbox.acceleratedGraphicsRefusal(of: info, service: service)
            print(VirtualMachineToolbox.describe(info, namesMacDevices: true, acceleratedGraphicsRefusal: refusal))
            // The failure's own steps (ADR-0104), then the stop that gives the memory back (ADR-0149).
            for line in info.status.lastFailure.map(CommandLineRecovery.actionLines(for:)) ?? [] {
                print(line)
            }
            for line in CommandLineRecovery.actionLines(for: info.memory?.actions(for: info.status.name) ?? []) {
                print(line)
            }
        }
    }

    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Shut a virtual machine down.",
            discussion: """
                Returns at once. The guest agent shuts Windows and macOS down. Linux, and a guest whose agent doesn't \
                answer, get a press of the power button.

                A guest still running 30 seconds later is turned off, and `osmates vm events` says so. During a \
                snapshot, the 30 seconds start when it ends. Windows that installs updates gets up to 2 hours while \
                it makes progress, and `osmates vm info` shows how far it is.

                A machine you paused resumes first, and one paused while the Mac sleeps shuts down when the Mac \
                wakes. An ephemeral machine with a workspace takes its diff while it stops.

                Start, stop and suspend: https://osmates.com/docs/power

                Examples:
                $ osmates vm stop dev
                $ osmates vm stop dev --force
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @Flag(
            name: .long,
            help: ArgumentHelp(
                "Turn the machine off at once, as a power cut.",
                discussion: """
                    While Windows installs updates, this can leave it unable to start. An ephemeral machine forced \
                    off keeps its workspace until `osmates workspace diff` takes the diff.
                    """))
        var force = false

        @Flag(
            help: ArgumentHelp(
                "Stop a suspended machine by discarding its saved memory.",
                discussion: """
                    What it hadn't written to disk is lost. A machine that isn't suspended stops as without it.
                    """))
        var discard = false

        func run() async throws {
            let service = makeService()
            let match = try await runningMachine(machine, in: service, includingSuspended: true)
            let diff = try await service.stop(match.id, force: force, workspace: .take, discardingMemory: discard)
            if match.state == .suspended {
                print("Discarded \(match.name)'s saved memory; it is stopped.")
                return
            }
            if force {
                print("Powered \(match.name) off.")
                return
            }
            print("Asked \(match.name) to shut down.")
            if let diff {
                print(
                    "It takes its workspace's diff first, to \(diff), with the report beside it; `osmates vm events "
                        + "\(match.name)` names them once taken.")
            }
            let status = try? await service.virtualMachines().first { $0.id == match.id }
            if status?.shutdownWait != nil, let detail = status?.detail {
                print(detail)
            }
        }
    }

    struct Suspend: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Save a running machine's memory and devices to its bundle and turn it off.",
            discussion: """
                `vm start` resumes it where it was, also after the Mac restarts, and `vm stop --discard` throws the \
                memory away. The guest agent writes the guest's cached data to its disks first when it answers. It \
                needs the machine's memory and 1 GiB more free on the Mac. Quitting the machine's window from the \
                Dock, or logging out of the Mac, suspends it too. A temporary machine, one still starting, one \
                paused because its volume is full, and a Linux machine whose guest has no driver for its USB \
                controller cannot be suspended.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @OptionGroup var output: OutputOptions<VirtualMachineStatus>

        func run() async throws {
            let service = makeService()
            let job = try await service.startJob(.suspend(machine: machine))
            guard case .suspended(let status) = try result(of: try await follow(job, in: service, quiet: output.json))
            else { return }
            if output.json {
                try output.printJSON(status)
                return
            }
            guard let suspension = status.suspension else {
                print("Suspended \(status.name).")
                return
            }
            print(
                "Suspended \(status.name): \(suspension.bytes.formatted(.byteCount(style: .file))) saved, its disks "
                    + (suspension.flushed ? "flushed first." : "not flushed, as no guest agent answered."))
        }
    }

    struct RemountShares: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "remount-shares",
            abstract: "Have a running Linux or macOS guest mount its shares again.",
            discussion: """
                For content a guest still shows stale after the Mac changed it. It fails while something in the \
                guest uses the mount point. Windows keeps its drive.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        func run() async throws {
            let mount = try await makeService().remountShares(of: machine)
            guard let root = mount.root, mount.mounted else {
                print("\(machine)'s guest has not mounted its shares.")
                return
            }
            print("\(machine)'s guest mounted its shares \(mount.remounted ? "again " : "")at \(root).")
        }
    }

    struct Pause: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Hold a running machine's guest, its clock standing still, until it is resumed.",
            discussion: """
                Meanwhile the guest takes no input, commands or files, and a snapshot without memory is \
                crash-consistent. The machine's window pauses and resumes it too.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        func run() async throws {
            let service = makeService()
            let match = try await runningMachine(machine, in: service)
            try await service.pause(match.id)
            print("Paused \(match.name).")
        }
    }

    struct Resume: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Let a machine paused with its window or vm pause run again, with its clock set.",
            discussion: """
                It also ends a pause while the Mac sleeps, which otherwise ends by itself when the Mac wakes. A \
                machine its host holds, as for a full volume, resumes by itself once the host can go on.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        func run() async throws {
            let service = makeService()
            let match = try await runningMachine(machine, in: service)
            try await service.resume(match.id)
            print("Resumed \(match.name).")
        }
    }

    struct Control: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show, pause, resume or end the agent's lease of a machine.",
            discussion: """
                While paused, the agent's changes are refused until you use Resume Agent. Pausing also stops the \
                agent's input in flight and lets its held keys and buttons go. End Agent Session ends the agent's \
                session on the machine, and every agent asks you again before it uses it.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        enum Change: String, EnumerableFlag {
            case pause, resume, end

            var control: PersonControl {
                switch self {
                case .pause: .pause
                case .resume: .resume
                case .end: .end
                }
            }

            static func help(for value: Change) -> ArgumentHelp? {
                switch value {
                case .pause: "Take control: stop the agent's input in flight, let its keys go and refuse its changes."
                case .resume: "Resume Agent: let the agent drive again."
                case .end: "End Agent Session: end the agent's session on the machine."
                }
            }
        }

        @Flag(help: "What to do; without one, show who drives the machine.")
        var change: Change?

        func run() async throws {
            let service = makeService()
            guard let change else {
                print(try await service.info(of: machine).control?.summary ?? "No agent drives \(machine).")
                return
            }
            let lease = try await service.control(change.control, of: machine)
            print(lease?.summary ?? "The agent's session on \(machine) ended.")
        }
    }

    struct UndoSession: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "undo-session",
            abstract: "End the agent's session on a machine and return its disks to the snapshot it began with.",
            discussion: """
                A running machine is turned off without its guest shutting down, and starts again. Changes since the \
                snapshot are lost, yours included, and so are writes to shared folders the guest had not finished; \
                copies on this Mac and what the guest sent over its network stay as they are. When another session's \
                snapshot became the way back after the command read it, nothing changes: run it again to be asked \
                about that one.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @Flag(help: "Do not ask first.")
        var yes = false

        func run() async throws {
            let service = makeService()
            let info = try await service.info(of: machine)
            guard let snapshot = info.sessionSnapshot else {
                throw ValidationError("\(machine) has no snapshot of an agent's session.")
            }
            if !yes {
                guard isatty(STDIN_FILENO) != 0 else {
                    throw ValidationError("Pass --yes to undo without a terminal to ask on.")
                }
                // As the app's alerts say it, by osmatesd's rule (ADR-0079).
                let savedFirst = info.configuration.map {
                    " "
                        + $0.savedBeforeRevert(state: info.status.state, pauseReason: info.status.pauseReason)
                        .description
                }
                print(
                    "\(info.status.name)'s disks return to \(snapshot.name). Changes since then are lost, yours "
                        + "included. If it's running, it's turned off without shutting down, and writes to shared "
                        + "folders it hadn't finished are lost too. Copies on this Mac stay as they are."
                        + "\(savedFirst ?? "") Undo the session? [y/N] ",
                    terminator: "")
                guard readLine()?.lowercased().hasPrefix("y") == true else {
                    print("Nothing changed.")
                    return
                }
            }
            let result = try await service.undoAgentSession(of: machine, expecting: snapshot.id)
            print(
                "\(result.status.name) is back at \(snapshot.name) and \(VirtualMachineToolbox.state(of: result.status))."
            )
            if let saved = result.savedBefore {
                print("The machine as it was is snapshot \"\(saved.name)\" (\(saved.id)).")
                if let reason = result.notSavedBecause {
                    print(reason)
                }
            } else if let reason = result.notSavedBecause {
                print("Nothing was saved first: \(reason)")
            }
        }
    }

    struct SignIn: AsyncParsableCommand, CommandExitStatuses {
        static let exitStatuses = [ExitStatus.checkFailed]

        static let configuration = CommandConfiguration(
            commandName: "sign-in",
            abstract: "Type the account's password at a macOS or Windows machine's login or lock screen.",
            discussion: """
                The password comes from the Keychain, where `vm create` or `vm password` put it. Nothing is typed \
                when the account is already signed in. On Windows it types once the login screen's password box has \
                the keyboard, which can take up to a minute after a slow start. macOS does not tell whether its \
                screen is locked: pass --locked when it shows the lock screen.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @Flag(help: "The screen shows the lock screen, for a guest that cannot tell.")
        var locked = false

        func run() async throws {
            let verification = try await makeService().signIn(machine, assumingLocked: locked)
            print(verification)
            if verification.status == .failed {
                throw CommandLineFailure.checkFailed(Explanation(problem: verification.evidence))
            }
        }
    }

    struct Password: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Keep a new password for a macOS or Windows machine's account, read from standard input.",
            discussion: "Change the password in the guest as well; this only tells OSMates, for `vm sign-in`.")

        @Argument(help: MachineArgument.help)
        var machine: String

        func run() async throws {
            let typed = try SecretInput.read(prompt: "Password of \(machine)'s account: ")
            guard let password = String(data: typed, encoding: .utf8), !password.isEmpty else {
                throw ValidationError("Type the password, or write it to standard input in UTF-8.")
            }
            try await makeService().setPassword(password, of: machine)
            print("Kept the new password for \(machine) in the Keychain.")
        }
    }

    struct Logs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the end of a machine's console, worker, event or egress log.",
            discussion: """
                The egress log has what the machine's filter decided while its network access was limited; it is \
                read by the machine's identifier after the machine is deleted, as a throwaway run's, for 14 days.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @Option(help: "console, worker, events or egress.")
        var source = LogSourceArgument(.console)

        @Option(help: "How much of the end to print, in bytes.")
        var bytes = 64 * 1024

        @Flag(help: "egress: keep printing new records until interrupted.")
        var follow = false

        func validate() throws {
            if follow, source.source != .egress {
                throw ValidationError("--follow reads the egress log only.")
            }
        }

        func run() async throws {
            let service = makeService()
            let printed = try await service.log(source.source, of: machine, limit: bytes)
            print(printed)
            guard follow else { return }
            var follower = LogTailFollower(printed: printed)
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(1))
                guard let tail = try? await service.log(.egress, of: machine, limit: bytes) else { continue }
                let (lines, missedSome) = follower.next(tail)
                if missedSome {
                    FileHandle.standardError.write(
                        Data("More records came in a second than --bytes holds; some are not printed.\n".utf8))
                }
                for line in lines {
                    print(line)
                }
            }
        }
    }

    struct Events: AsyncParsableCommand, JSONCommand {
        static let form = JSONForm.lines

        static let configuration = CommandConfiguration(
            abstract:
                "Print machines' events: state changes, resumes from saved memory, the guest agent, the login screen, "
                + "prompts, compactions.")

        @Argument(help: "Only this machine's events, by its name or identifier; also a machine no longer listed.")
        var machine: String?

        @Flag(help: "Keep printing new events until interrupted.")
        var follow = false

        @OptionGroup var output: OutputOptions<VirtualMachineEvent>

        func run() async throws {
            let service = makeService()
            var after: UInt64?
            var followed = machine
            repeat {
                let events = try await service.events(
                    after: after, of: followed, waiting: follow ? .seconds(30) : .zero)
                // A name stays with the machine it named, not one that takes it later.
                if followed != nil, let first = events.first {
                    followed = first.machine.description
                }
                for event in events {
                    if output.json {
                        try output.printLine(event)
                    } else {
                        printNow("#\(event.sequence)  \(event.date.formatted(.iso8601))  \(event.name)  \(event.kind)")
                    }
                }
                after = events.last?.sequence ?? after
            } while follow
        }
    }
}

func addresses(of info: GuestInfo) -> String {
    info.addresses.isEmpty ? "no addresses" : info.addresses.map(\.address).joined(separator: ", ")
}

// A suspended machine is refused, naming how it resumes or its memory is discarded, unless `includingSuspended`
// (ADR-0064); a stopped one with the action that starts it (ADR-0130).
func runningMachine(_ text: String, in service: any VirtualMachineService, includingSuspended: Bool = false)
    async throws -> VirtualMachineStatus
{
    let named = try await service.virtualMachines().filter { MachineReference(text).names($0) }
    if let match = named.first(where: { !$0.state.isFinal || (includingSuspended && $0.state == .suspended) }) {
        return match
    }
    if let refusal = named.lazy.compactMap(\.suspendedRefusal).first {
        throw ServiceFailure(explanation: refusal)
    }
    guard let stopped = named.first else { throw ServiceError.noSuchMachine(text) }
    throw ServiceError.machineNotRunning(stopped.name)
}

struct LogSourceArgument: ExpressibleByArgument {
    var source: MachineLogSource

    init(_ source: MachineLogSource) {
        self.source = source
    }

    init?(argument: String) {
        guard let source = MachineLogSource(rawValue: argument) else { return nil }
        self.source = source
    }

    static var allValueStrings: [String] { MachineLogSource.allCases.map(\.rawValue) }

    var defaultValueDescription: String { source.rawValue }
}
