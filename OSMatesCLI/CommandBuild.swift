import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesPlatform
import OSMatesXPC

// The build of the OSMates.app this `osmates` runs from, read as it starts (ADR-0093 point 1). Every message to osmatesd
// carries it, and an osmatesd of another build answers with its own.
enum CommandBuild {
    static let launchPath = AppSignature.launchPath(executable: Bundle.main.executableURL ?? URL(filePath: "/"))
    static let own = AppSignature.ownBuild(launchedFrom: launchPath)

    // A command that started while OSMates was replaced runs nothing; OSMatesCommand says so.
    static var signature: String {
        own.signature
    }

    // The app at this command's path was replaced while it started.
    static let updated = CommandLineFailure.otherBuild(
        Explanation(
            code: ServiceError.EncodedCase.otherBuild.rawValue,
            problem: "OSMates was updated while this command started.", suggestion: "Run it again.",
            kind: .temporary),
        steps: [], status: ExitStatus.temporary.status)

    static func failure(meeting daemon: ServiceIdentity, runsAProgram: Bool) async -> CommandLineFailure {
        let (explanation, steps) = await explain(daemon, use: use)
        return .otherBuild(
            explanation, steps: steps,
            status: CommandLineCopy.exitStatus(meeting: daemon, launchPath: launchPath, runsAProgram: runsAProgram))
    }

    // At this path, the daemon is the installed build or the earlier one an update waits to end (ADR-0093 point 15).
    static func explain(_ daemon: ServiceIdentity, use: CommandLineCopy.Use) async
        -> (explanation: Explanation, steps: [CommandLineStep])
    {
        if CommandLineCopy.isOtherCopy(daemon, launchPath: launchPath) {
            let version = own.build?.version ?? "unknown"
            return CommandLineCopy.failure(own: (version, DisplayPath.bare(launchPath)), daemon: daemon, use: use)
        }
        let code = ServiceError.EncodedCase.otherBuild.rawValue
        if let installed = AppSignature.build(ofApp: launchPath), installed == daemon.build {
            let problem = "osmatesd was updated to \(daemon.build.version) while this ran."
            return (
                Explanation(code: code, problem: problem, suggestion: "Run the command again.", kind: .temporary), []
            )
        }
        let plan = try? await XPCUpdateService(connection: .commandLine(build: signature)).plan()
        let holders = plan?.holding.map(\.name) ?? []
        let held = holders.isEmpty ? "" : " It still runs \(holders.joined(separator: ", "))."
        let problem =
            "OSMates was updated, and osmatesd \(daemon.build.version) still runs from \(daemon.application).\(held)"
        return (
            Explanation(
                code: code, problem: problem, suggestion: "Open OSMates to finish the update.", kind: .temporary), []
        )
    }

    static var use: CommandLineCopy.Use {
        .command(arguments: Array(CommandLine.arguments.dropFirst()), link: startedThrough)
    }

    // _NSGetExecutablePath gives the path the process was started by, which may be a link (dyld(3)).
    static var startedThrough: String? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        let started = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let path =
            started.hasPrefix("/")
            ? started
            : URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory).appending(
                path: started
            ).path(percentEncoded: false)
        var status = stat()
        let isLink = lstat(path, &status) == 0 && status.st_mode & S_IFMT == S_IFLNK
        return CommandLineCopy.link(
            startedThrough: path, isLink: isLink,
            home: FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false))
    }
}
