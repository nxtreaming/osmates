import ArgumentParser
import Darwin
import Dispatch
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesMCP
import OSMatesPlatform
import OSMatesVision
import OSMatesXPC
import Synchronization

// What an agent runs: the session `osmates mcp` opens, held to the same permissions, profile and lease, audited and
// recorded alike, and the tools' results printed. Every other command stays the person's (ADR-0143).
struct AgentCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        abstract: "Drive machines as an AI agent, in an agent's session, with what OSMates' MCP tools return.",
        discussion: """
            For AI agents that run shell commands; the person's commands are the rest of osmates. Each command opens \
            or joins the session of the program that runs it, found above it as for `osmates mcp`: OSMates asks the \
            person on the Mac before it acts on a machine, and the session's lease, snapshot and recording last \
            until that program exits. A command runs one MCP tool: `call` runs any of them with its JSON arguments, \
            `tools` lists them and `guide` prints how to use them. --json prints the tool's structured content on one \
            line. Images go to ~/Library/Caches/com.osmates.OSMates/agent, each named on standard error as \
            `image: <path>`. A failure ends standard error with MCP's error object and exits 1, 65 when what was \
            given is wrong, or 75 when the same command can work later; a name of a tool in it runs as \
            `osmates agent call <tool> '<arguments>'`.
            """,
        subcommands: [
            AgentScreenshot.self, AgentWait.self, AgentReadText.self, AgentElements.self, AgentAct.self,
            AgentClick.self, AgentMove.self, AgentDrag.self, AgentScroll.self, AgentKey.self, AgentActions.self,
            AgentType.self, AgentClipboard.self, AgentResize.self, AgentSignIn.self, AgentCall.self, AgentTools.self,
            AgentGuide.self,
        ])
}

// A command that runs one MCP tool, `tool`, or for `call` the one it names, and prints the tool's result (ADR-0143).
protocol AgentToolCommand: AsyncParsableCommand {
    // Nil for `call`.
    static var tool: String? { get }
    var output: AgentOutput { get }
    func toolCall() throws -> (tool: String, arguments: [String: JSONValue])
}

extension AgentToolCommand {
    var printsJSON: Bool { output.json }

    // What only the command line holds wrong exits 64 before anything runs.
    func validate() throws {
        do {
            _ = try toolCall()
        } catch let problem as AgentCommandLine.Problem {
            throw ValidationError(problem.description)
        }
    }

    func run() async throws {
        let call = try toolCall()
        throw ExitCode(await AgentRun.run(call.tool, arguments: call.arguments, json: output.json))
    }
}

struct AgentOutput: ParsableArguments {
    @Flag(help: "Print the tool's structured content as one line of JSON.")
    var json = false
}

enum AgentRun {
    static func run(_ tool: String, arguments: [String: JSONValue], json: Bool) async -> Int32 {
        let process = getpid()
        let connection = DaemonConnection.agentSession(build: CommandBuild.signature) {
            AgentSessionHello(processIdentifier: process, kind: .command)
        }
        let service = XPCVirtualMachineService(connection: connection)
        // osmatesd of another build: MCP's failure, with the status ADR-0127 gives, and no handover.
        let otherBuild = Mutex<Int32?>(nil)
        let toolbox = VirtualMachineToolbox(
            service: service, jobs: service, access: service, recognizer: VisionTextRecognizer(), profile: .full,
            openFile: { path in try HandedFiles.open(URL(filePath: (path as NSString).expandingTildeInPath)) },
            openSource: { path in try HandedFiles.openSource(URL(filePath: (path as NSString).expandingTildeInPath)) },
            otherBuild: { daemon in
                let (explanation, steps) = await CommandBuild.explain(daemon, use: CommandBuild.use)
                otherBuild.withLock {
                    $0 = CommandLineCopy.exitStatus(
                        meeting: daemon, launchPath: CommandBuild.launchPath, runsAProgram: false)
                }
                let trail = steps.map { "To \($0.purpose): \($0.command)" }.joined(separator: " ")
                return .result(MCPRecovery.result(explanation, trail: steps.isEmpty ? nil : HostText(host: trail)))
            })
        let folder = home().map { AgentImageFolder(home: $0) }
        let started = SystemProcessMonitor().owner(process) ?? MachineOwner(processIdentifier: process, startedAt: .now)
        let run = AgentToolRun(
            toolbox: toolbox, call: AuditActor.session(started),
            saveImage: { data, suffix in
                guard let folder else { throw HomeUnknown() }
                return try folder.write(data, extension: suffix)
            })
        let task = Task { await run.run(tool, arguments: arguments, json: json) }
        let signal = Mutex<Int32?>(nil)
        // A held key's release still goes out; SIGKILL leaves held keys to the session's end (ADR-0143 point 2).
        let sources = onFirstSignal(of: [SIGINT, SIGTERM, SIGHUP]) { number in
            signal.withLock { $0 = number }
            task.cancel()
        }
        let output = await task.value
        for source in sources {
            source.cancel()
        }
        if let line = output.standardOutput, !line.isEmpty {
            printNow(line)
        }
        output.standardError.forEach(printError)
        if output.outcome == .interrupted, let number = signal.withLock({ $0 }) {
            OSMatesCommand.end(by: number)
        }
        return otherBuild.withLock { $0 } ?? status(of: output.outcome)
    }

    static func status(of outcome: AgentToolRun.Outcome) -> Int32 {
        switch outcome {
        case .succeeded: ExitStatus.success.status
        case .failed(let kind): CommandLineRecovery.exitStatus(for: kind)
        case .checkFailed: ExitStatus.checkFailed.status
        case .interrupted: ExitStatus.interrupted.status
        }
    }

    // The user database's home, never HOME: the folder is the person's own, whatever the environment says.
    static func home() -> URL? {
        var record = passwd()
        var found: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: max(Int(sysconf(Int32(_SC_GETPW_R_SIZE_MAX))), 4096))
        guard getpwuid_r(getuid(), &record, &buffer, buffer.count, &found) == 0, let entry = found?.pointee,
            let directory = entry.pw_dir
        else { return nil }
        return URL(filePath: String(cString: directory), directoryHint: .isDirectory)
    }

    struct HomeUnknown: Error, CustomStringConvertible {
        var description: String { "the user database names no home folder for this user." }
    }
}

struct AgentCall: AgentToolCommand, CommandExitStatuses {
    static let configuration = CommandConfiguration(
        commandName: "call",
        abstract: "Run any OSMates tool with its MCP arguments, as one JSON object.",
        discussion: """
            `osmates agent tools` lists the tools and `osmates agent tools <tool>` gives one's arguments. - reads the \
            arguments from standard input; none is {}. --json prints the tool's structured content.
            """)
    static let tool: String? = nil
    static let exitStatuses: [ExitStatus] = [.checkFailed]

    @Argument(help: "The tool, such as vm_list.")
    var name: String

    @Argument(help: "Its arguments as one JSON object, or - to read them from standard input.", transform: readObject)
    var arguments: [String: JSONValue]?

    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        (name, arguments ?? [:])
    }

    @Sendable static func readObject(_ text: String) throws -> [String: JSONValue] {
        try AgentCommandLine.object(text == "-" ? standardInput() : text)
    }
}

func standardInput() -> String {
    String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
}

struct AgentTools: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tools",
        abstract: "List the OSMates tools, or print one's description and arguments.",
        discussion: """
            Each line gives a tool, its title, the profiles that list it and the command that runs it here. A tool \
            without a command of its own runs with `osmates agent call <tool> '<arguments>'`.
            """)

    @Argument(help: "A tool, such as screen_capture.")
    var tool: String?

    func validate() throws {
        if let tool, !VirtualMachineToolbox.allTools.contains(where: { $0.name == tool }) {
            throw ValidationError("\(tool) is not an OSMates tool; `osmates agent tools` lists them.")
        }
    }

    func run() throws {
        guard let name = tool, let found = VirtualMachineToolbox.allTools.first(where: { $0.name == name }) else {
            let width = VirtualMachineToolbox.allTools.map(\.name.count).max() ?? 0
            for tool in VirtualMachineToolbox.allTools {
                let profiles = AgentProfile.allCases.filter { VirtualMachineToolbox.allows($0, tool.name) }
                let runs = AgentScreenCommands.command(of: tool.name) ?? "call \(tool.name)"
                printNow(
                    tool.name.padding(toLength: width + 2, withPad: " ", startingAt: 0)
                        + "\(tool.title) (\(profiles.map(\.rawValue).joined(separator: ", "))): osmates agent \(runs)")
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let schema = String(decoding: try encoder.encode(found.inputSchema), as: UTF8.self)
        let runs = AgentScreenCommands.command(of: found.name).map { "osmates agent \($0), or " } ?? ""
        printNow(
            "\(found.name): \(found.title)\n\n\(found.description)\n\nRun it with \(runs)osmates agent call "
                + "\(found.name) '<arguments>', its arguments:\n\(schema)")
    }
}

struct AgentGuide: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "guide", abstract: "Print how to use the OSMates tools, as MCP clients read it.")

    func run() throws {
        printNow(
            "Each tool named here runs as `osmates agent call <tool> '<arguments>'`, and the screen's and input's "
                + "tools also as the commands `osmates agent tools` names.\n")
        printNow(VirtualMachineToolbox.instructions + "\n")
        printNow(VirtualMachineToolbox.guide)
    }
}
