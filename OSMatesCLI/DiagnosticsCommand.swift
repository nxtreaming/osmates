import ArgumentParser
import Darwin
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesPlatform
import OSMatesXPC

// Help > Collect Diagnostics…'s archive from the command line, for the person or an agent with a shell (ADR-0100).
struct DiagnosticsCommand: AsyncParsableCommand, JSONCommand {
    static let alternativeFlag: String? = "list"

    static let configuration = CommandConfiguration(
        commandName: "diagnostics",
        abstract: "Save a zip of OSMates' logs, reports and versions to attach to an issue.",
        discussion: """
            Gathers the same archive as Help > Collect Diagnostics… in the app: OSMates' logs, crash, resource, panic \
            and memory reports of OSMates' processes, versions, the machines and, for the machine you name while it \
            runs, its guest agent's log. Names of your account, Mac, machines, folders and public addresses are \
            replaced unless you pass --keep-personal-details; secrets always are. It never holds an image, a disk, \
            memory, clipboard, typed text or the license file, and stays under 20 MiB. Agent activity from the audit \
            trail goes in only with --audit.
            """)

    enum Part: String, ExpressibleByArgument, CaseIterable {
        case logs, reports, panics, machines, guest

        var part: DiagnosticsPart {
            switch self {
            case .logs: .logs
            case .reports: .reports
            case .panics: .panics
            case .machines: .machines
            case .guest: .guest
            }
        }
    }

    struct Window: ExpressibleByArgument {
        var duration: Duration

        // 6h or 2d, from 1h to 7d.
        init?(argument: String) {
            guard let unit = argument.last, let count = Int(argument.dropLast()), count > 0 else { return nil }
            let hours: Int
            switch unit {
            case "h" where count <= 7 * 24: hours = count
            case "d" where count <= 7: hours = count * 24
            default: return nil
            }
            duration = .seconds(hours * 3600)
            guard (DiagnosticsRequest.shortestWindow...DiagnosticsRequest.longestWindow).contains(duration) else {
                return nil
            }
        }

        init(duration: Duration) {
            self.duration = duration
        }

        var defaultValueDescription: String { "24h" }
    }

    @Argument(help: "A machine whose console and guest agent's log go in more fully.")
    var machine: String?

    @Option(
        name: [.customLong("output"), .customShort("o")],
        help: "A file or folder to write into; the current folder by default.")
    var destination: String?

    @Option(help: "How far back logs go, from 1h to 7d, such as 6h or 2d.")
    var last = Window(duration: DiagnosticsRequest.standardWindow)

    @Option(name: .customLong("leave-out"), help: "Leave out a part: logs, reports, panics, machines or guest.")
    var leaveOut: [Part] = []

    @Flag(help: "Add agent activity from the audit trail.")
    var audit = false

    @Flag(help: "Keep the names of your account, Mac, machines and folders, and public addresses.")
    var keepPersonalDetails = false

    @Flag(help: "Show what each part would hold, and write nothing.")
    var list = false

    @OptionGroup var output: JSONOutput<DiagnosticsResult, [DiagnosticsPlan.Row]>

    func run() async throws {
        let request = try DiagnosticsRequest(
            machine: machine, window: last.duration,
            parts: DiagnosticsPart.standard.subtracting(leaveOut.map(\.part)).union(audit ? [.audit] : []),
            hidesPersonalDetails: !keepPersonalDetails, date: .now, timeZone: .current)
        let collector = Self.collector()
        if list {
            try printPlan(await collector.plan(request), parts: request.parts)
            return
        }
        let file = try Self.destination(destination, fileName: request.fileName)
        let task = Task { try await collector.collect(request) { printError($0.description) } }
        let interrupt = onInterrupt { task.cancel() }
        defer { interrupt.cancel() }
        let outcome: DiagnosticsOutcome
        do {
            outcome = try await task.value
            guard !task.isCancelled else { throw CancellationError() }
        } catch is CancellationError {
            throw CommandLineFailure.interrupted(
                Explanation(problem: "The diagnostics were cancelled; nothing was written."))
        }
        try DiagnosticsFiles.createNew(at: file, contents: outcome.archive)
        var result = outcome.result
        result.fileName = file.path(percentEncoded: false)
        if output.json {
            try output.printJSON(result)
        } else {
            for leftOut in result.leftOut {
                printError("Left out \(leftOut)")
            }
            printNow(result.fileName)
        }
    }

    // The same adapters as the app's (OSMatesApp.swift), the command line being the person.
    static func collector() -> DiagnosticsCollector {
        let service = makeService()
        let app = AppFacts.installed(at: CommandBuild.launchPath, build: CommandBuild.own.build)
        return DiagnosticsCollector(
            service: service, jobs: service, audit: service, daemonLog: service, log: SystemLog(app: app.path),
            reports: FileDiagnosticReports.forThisBuild, host: SystemHostFacts(), app: app)
    }

    // An existing file or a missing folder is refused before anything is read.
    static func destination(_ output: String?, fileName: String) throws -> URL {
        let current = URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
        var isFolder: ObjCBool = false
        let given = output.map { URL(filePath: $0, relativeTo: current).standardizedFileURL }
        let url: URL
        if let given, FileManager.default.fileExists(atPath: given.path(percentEncoded: false), isDirectory: &isFolder),
            isFolder.boolValue
        {
            url = given.appending(path: fileName)
        } else {
            url = given ?? current.appending(path: fileName)
        }
        var status = stat()
        guard lstat(url.path(percentEncoded: false), &status) != 0 else {
            throw ValidationError("\(url.path(percentEncoded: false)) exists; choose another --output.")
        }
        let folder = url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false), isDirectory: &isFolder),
            isFolder.boolValue
        else {
            throw ValidationError("\(folder.path(percentEncoded: false)) is not a folder; choose another --output.")
        }
        return url
    }

    private func printPlan(_ plan: DiagnosticsPlan, parts: Set<DiagnosticsPart>) throws {
        if output.json {
            try output.printJSON(alternative: plan.rows)
            return
        }
        printNow("osmatesd \(plan.osmatesd)")
        for row in plan.rows {
            let state = !row.isAvailable ? "cannot" : (parts.contains(row.part) ? "on" : "off")
            printNow(
                "\(row.part.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)) \(state.padding(toLength: 7, withPad: " ", startingAt: 0)) \(row.detail)"
                    + (row.reason.map { " (\($0))" } ?? ""))
        }
        if !plan.namesKnown {
            printNow("Without osmatesd the names of machines and guests are not known, so they stay in the logs.")
        }
        printNow("Never: \(DiagnosticsManifest.never.joined(separator: "; ")).")
    }
}
