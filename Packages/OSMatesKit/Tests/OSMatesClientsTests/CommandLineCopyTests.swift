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

    @Test func namesBothCopiesAndVersions() {
        let lines = CommandLineCopy.lines(
            own: own, daemon: daemon, use: .command(arguments: ["vm", "list"], link: nil))
        #expect(
            lines == [
                "osmates: this osmates is OSMates 0.3.0 at /Users/dat/Downloads/OSMates.app, and OSMates 0.4.0 at "
                    + "/Applications/OSMates.app runs the service.",
                "Use the osmates of the copy that runs the service.",
                "To run this command with it: '/Applications/OSMates.app/Contents/Helpers/osmates' vm list",
            ])
    }

    @Test func quotesOnlyWhatNeedsIt() throws {
        let lines = CommandLineCopy.lines(
            own: own, daemon: daemon, use: .command(arguments: ["vm", "exec", "my vm", "--", "ls"], link: nil))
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

        let lines = CommandLineCopy.lines(own: own, daemon: daemon, use: .command(arguments: ["status"], link: link))
        #expect(
            lines.last
                == "To point osmates at it: ln -sfn '/Applications/OSMates.app/Contents/Helpers/osmates' "
                + "~/.local/bin/osmates")
        #expect(lines.count == 4)
    }

    @Test func anAgentGetsTheMcpInstallLineAndNoLinkLine() {
        let lines = CommandLineCopy.lines(own: own, daemon: daemon, use: .agent)
        #expect(lines.count == 3)
        #expect(lines.first?.hasPrefix("This osmates is OSMates 0.3.0") == true, "a tool result names no program")
        #expect(
            lines.last
                == "To register this agent with it: '/Applications/OSMates.app/Contents/Helpers/osmates' mcp install "
                + "<client>")
    }

    @Test func anAgentGetsTheSamePathsWordsAsTheyAre() {
        let text = "osmatesd was updated to 0.4.0 while this ran; run the command again."
        #expect(CommandLineCopy.problem(text, use: .agent) == text, "the program's name keeps its case")
        #expect(CommandLineCopy.problem(text, use: .command(arguments: [], link: nil)) == "osmates: " + text)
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
