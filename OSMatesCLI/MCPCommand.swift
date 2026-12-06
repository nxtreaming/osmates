import ArgumentParser
import Darwin
import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesMCP
import OSMatesPlatform
import OSMatesVision
import OSMatesXPC
import Synchronization

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve the OSMates tools to AI agents over MCP, and register them with the agents.",
        subcommands: [Serve.self, Install.self, Uninstall.self, Clients.self],
        defaultSubcommand: Serve.self
    )

    struct Serve: AsyncParsableCommand {
        // Named, so that --experimental-dump-help gives it as the default subcommand.
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Serve the OSMates tools to an AI agent over MCP on standard input and output."
        )

        @Option(help: "The tools the agent may list and call: read-only, operator or full.")
        var profile = ProfileArgument(.full)

        @Option(
            help: """
                A Mac paired with this one, by name or id: the agent drives its machines as an agent session there, \
                asked about and held to what you allow on that Mac.
                """)
        var mac: String?

        // Every session to osmatesd opens as this process's agent session, which osmatesd holds to the profile, to the
        // client's, and to what the person allowed the program that started it (ADR-0077 point 1, ADR-0143). A session
        // that meets the build installed after this one goes on in that build's server, in this process (ADR-0093
        // point 15). With --mac, the session is on the other Mac and this process copies its lines (ADR-0151).
        func run() async throws {
            if let mac {
                try await RemoteMCP.run(mac: mac, profile: profile.profile)
                return
            }
            let process = getpid()
            let reported = ReportedName()
            let profile = profile.profile
            let resuming = Handoff.take()
            let connection = DaemonConnection.agentSession(build: CommandBuild.signature) {
                AgentSessionHello(processIdentifier: process, kind: .mcp(profile: profile, reportedName: reported.name))
            }
            let service = XPCVirtualMachineService(connection: connection)
            let toolbox = VirtualMachineToolbox(
                service: service, jobs: service, access: service, recognizer: VisionTextRecognizer(), profile: profile,
                questionLinks: ApprovalLinkForm(
                    associatedDomains: AppSignature.associatedDomains(ofApp: CommandBuild.launchPath)),
                openFile: { path in try HandedFiles.open(URL(filePath: (path as NSString).expandingTildeInPath)) },
                openSource: { path in
                    try HandedFiles.openSource(URL(filePath: (path as NSString).expandingTildeInPath))
                },
                otherBuild: { daemon in await Handoff.outcome(meeting: daemon, resumed: resuming != nil) })
            try await StdioTransport.serve(resuming: resuming, handOver: Handoff.exec) { send in
                MCPServer(
                    toolbox: toolbox, name: "osmates", version: Bundle.main.releaseVersion,
                    instructions: VirtualMachineToolbox.instructions, policy: service,
                    update: { try await service.status().update?.available }, clientName: { reported.name = $0 },
                    send: send)
            }
        }
    }
}

// The name the client gave in MCP, shown to the person only as what it reports.
private final class ReportedName: Sendable {
    private let value = Mutex<String?>(nil)

    var name: String? {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}

struct ProfileArgument: ExpressibleByArgument {
    var profile: AgentProfile

    init(_ profile: AgentProfile) {
        self.profile = profile
    }

    init?(argument: String) {
        guard let profile = AgentProfile(rawValue: argument) else { return nil }
        self.profile = profile
    }

    static var allValueStrings: [String] { AgentProfile.allCases.map(\.rawValue) }

    var defaultValueDescription: String { profile.rawValue }
}

// The session handed to the build now at this path, through a file only its user reads (ADR-0093 point 15).
enum Handoff {
    static let variable = MCPHandoff.variable

    // A process takes a handoff once, and deletes its file.
    static func take() -> MCPHandoff? {
        guard let path = ProcessInfo.processInfo.environment[variable] else { return nil }
        unsetenv(variable)
        defer { unlink(path) }
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? MCPHandoff.decode(data)
    }

    // The next build at this path hands the session on; any other answers with what to do.
    static func outcome(meeting daemon: ServiceIdentity, resumed: Bool) async -> MCPToolOutcome {
        if !resumed, let installed = AppSignature.build(ofApp: CommandBuild.launchPath), installed == daemon.build {
            return .handOver
        }
        let (explanation, steps) = await CommandBuild.explain(daemon, use: .agent)
        let trail = steps.map { "To \($0.purpose): \($0.command)" }.joined(separator: " ")
        return .result(MCPRecovery.result(explanation, trail: steps.isEmpty ? nil : HostText(host: trail)))
    }

    // Returns only when the exec failed, with why.
    @Sendable static func exec(_ handoff: MCPHandoff) async -> String {
        // The app whose build outcome checked, never a link to it (ADR-0127 point 6).
        let executable = CommandLineLink.command(ofApp: CommandBuild.launchPath).path(percentEncoded: false)
        let file = FileManager.default.temporaryDirectory.appending(path: "osmates-mcp-\(getpid())-\(UUID()).json")
        do {
            let data = try handoff.encoded()
            let descriptor = open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            close(descriptor)
            guard written == data.count else { throw POSIXError(.EIO) }
        } catch {
            unlink(file.path)
            return "The session could not go to the updated OSMates: \(error)."
        }
        setenv(variable, file.path, 1)
        let arguments = CommandLine.arguments.map { strdup($0) } + [nil]
        // A pool thread blocks SIGTERM, SIGINT and SIGHUP, and the next process would start with that mask.
        var none = sigset_t()
        var mask = sigset_t()
        sigemptyset(&none)
        pthread_sigmask(SIG_SETMASK, &none, &mask)
        execv(executable, arguments)
        let reason = String(cString: strerror(errno))
        pthread_sigmask(SIG_SETMASK, &mask, nil)
        unsetenv(variable)
        unlink(file.path)
        for argument in arguments {
            free(argument)
        }
        return "The session could not go to the updated OSMates at \(executable): \(reason)."
    }
}
