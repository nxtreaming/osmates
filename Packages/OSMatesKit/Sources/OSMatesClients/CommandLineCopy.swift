import Foundation
import OSMatesApplication
import OSMatesDomain

// What `osmates` says when osmatesd of another build runs from another copy of OSMates (ADR-0127 point 6).
public enum CommandLineCopy {
    public enum Use: Hashable, Sendable {
        // `link`: the shell word of the ~/.local/bin link the command started through, if any.
        case command(arguments: [String], link: String?)
        case agent
    }

    // osmatesd names its app with links resolved, and this command may have been started through one.
    public static func isOtherCopy(_ daemon: ServiceIdentity, launchPath: URL) -> Bool {
        !UpdateTransition.isSamePath(daemon.application, launchPath)
    }

    // Running it again settles an unfinished update at this path (ADR-0093 point 15), never another copy.
    public static func exitStatus(meeting daemon: ServiceIdentity, launchPath: URL, runsAProgram: Bool) -> Int32 {
        guard isOtherCopy(daemon, launchPath: launchPath) else { return ExitStatus.temporary.status }
        return runsAProgram ? ExitStatus.ownFailure.status : ExitStatus.failed.status
    }

    // Code otherBuild, as the service error osmatesd answered with; the steps reach the copy that runs the service.
    public static func failure(own: (version: String, app: String), daemon: ServiceIdentity, use: Use)
        -> (explanation: Explanation, steps: [CommandLineStep])
    {
        let other = CommandLineLink.command(ofApp: URL(filePath: daemon.application, directoryHint: .isDirectory))
        let command = CommandLineRecovery.word(other.path(percentEncoded: false))
        let explanation = Explanation(
            code: ServiceError.EncodedCase.otherBuild.rawValue,
            problem: "This osmates is OSMates \(own.version) at \(own.app), and OSMates \(daemon.build.version) at "
                + "\(daemon.application) runs the service.",
            suggestion: "Use the osmates of the copy that runs the service.")
        switch use {
        case .command(let arguments, let link):
            let run = ([command] + arguments.map(CommandLineRecovery.word)).joined(separator: " ")
            let point = link.map {
                CommandLineStep(purpose: "point osmates at it", command: "ln -sfn \(command) \($0)")
            }
            return (
                explanation,
                [CommandLineStep(purpose: "run this command with it", command: run)] + [point].compactMap(\.self)
            )
        case .agent:
            return (
                explanation,
                [CommandLineStep(purpose: "register this agent with it", command: "\(command) mcp install <client>")]
            )
        }
    }

    // The link's shell word when `path`, the path the process was started by, is a link in home's .local/bin.
    public static func link(startedThrough path: String, isLink: Bool, home: String) -> String? {
        guard isLink else { return nil }
        let url = URL(filePath: path)
        let folder = URL(filePath: home, directoryHint: .isDirectory).appending(path: ".local/bin")
        guard DisplayPath.bare(url.deletingLastPathComponent()) == DisplayPath.bare(folder) else { return nil }
        return "~/.local/bin/" + CommandLineRecovery.word(url.lastPathComponent)
    }
}
