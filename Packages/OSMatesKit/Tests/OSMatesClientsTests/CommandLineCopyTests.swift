import Foundation
import OSMatesClients
import OSMatesDomain
import Testing

// osmates beside osmatesd of another build at another path (ADR-0127 point 6).
struct CommandLineCopyTests {
    let daemon = ServiceIdentity(
        build: AppBuild(version: "0.4.0", signature: "bb"), application: "/Applications/OSMates.app",
        processIdentifier: 512, phase: .serving)
    let own = (version: "0.3.0", app: "/Users/dat/Downloads/OSMates.app")

    // What the command prints, through the renderer every failure takes.
    func printed(_ use: CommandLineCopy.Use) -> [String] {
        let (explanation, steps) = CommandLineCopy.failure(own: own, daemon: daemon, use: use)
        return CommandLineRecovery.render(.otherBuild(explanation, steps: steps, status: 1), json: false).lines
    }

    @Test func namesBothCopiesAndVersions() {
        #expect(
            printed(.command(arguments: ["vm", "list"], link: nil)) == [
                "osmates: This osmates is OSMates 0.3.0 at /Users/dat/Downloads/OSMates.app, and OSMates 0.4.0 at "
                    + "/Applications/OSMates.app runs the service.",
                "Use the osmates of the copy that runs the service.",
                "To run this command with it: '/Applications/OSMates.app/Contents/Helpers/osmates' vm list",
            ])
    }

    @Test func quotesOnlyWhatNeedsIt() throws {
        let lines = printed(.command(arguments: ["vm", "exec", "my vm", "--", "ls"], link: nil))
        #expect(
            try #require(lines.last)
                == "To run this command with it: '/Applications/OSMates.app/Contents/Helpers/osmates' vm exec 'my vm' "
                + "-- ls")
    }

    @Test func addsTheLinkLineOnlyForALinkInLocalBin() throws {
        let home = "/Users/dat"
        let link = try #require(
            CommandLineCopy.link(startedThrough: "/Users/dat/.local/bin/osmates", isLink: true, home: home))
        #expect(link == "~/.local/bin/osmates")
        #expect(CommandLineCopy.link(startedThrough: "/Users/dat/.local/bin/osmates", isLink: false, home: home) == nil)
        #expect(CommandLineCopy.link(startedThrough: "/usr/local/bin/osmates", isLink: true, home: home) == nil)
        #expect(
            CommandLineCopy.link(startedThrough: "/Users/dat/.local/bin/../bin/osmates", isLink: true, home: home + "/")
                == link)

        let lines = printed(.command(arguments: ["status"], link: link))
        #expect(
            lines.last
                == "To point osmates at it: ln -sfn '/Applications/OSMates.app/Contents/Helpers/osmates' "
                + "~/.local/bin/osmates")
        #expect(lines.count == 4)
    }

    // The words are the same; `osmates mcp` puts the step after the actions of its tool result.
    @Test func anAgentGetsTheMcpInstallStepAndNoLinkStep() {
        let (explanation, steps) = CommandLineCopy.failure(own: own, daemon: daemon, use: .agent)
        let (command, _) = CommandLineCopy.failure(
            own: own, daemon: daemon, use: .command(arguments: ["status"], link: "~/.local/bin/osmates"))
        #expect(explanation == command)
        #expect(explanation.code == "otherBuild")
        #expect(
            steps == [
                CommandLineStep(
                    purpose: "register this agent with it",
                    command: "'/Applications/OSMates.app/Contents/Helpers/osmates' mcp install <client>")
            ])
    }

    @Test func anotherCopyExits1() {
        let launchPath = URL(filePath: own.app, directoryHint: .isDirectory)
        #expect(CommandLineCopy.isOtherCopy(daemon, launchPath: launchPath))
        #expect(CommandLineCopy.exitStatus(meeting: daemon, launchPath: launchPath, runsAProgram: false) == 1)
    }

    @Test func anotherCopyFromExecExits125() {
        let launchPath = URL(filePath: own.app, directoryHint: .isDirectory)
        #expect(CommandLineCopy.exitStatus(meeting: daemon, launchPath: launchPath, runsAProgram: true) == 125)
    }

    @Test func samePathKeeps75() {
        let launchPath = URL(filePath: daemon.application, directoryHint: .isDirectory)
        #expect(!CommandLineCopy.isOtherCopy(daemon, launchPath: launchPath))
        #expect(CommandLineCopy.exitStatus(meeting: daemon, launchPath: launchPath, runsAProgram: false) == 75)
        #expect(CommandLineCopy.exitStatus(meeting: daemon, launchPath: launchPath, runsAProgram: true) == 75)
    }
}
