import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite struct ClientLocatorTests {
    let processes = FakeProcessMonitor()
    let identities = FakeCodeIdentity()
    let claude = FakeCodeIdentity.team(
        "/Users/dat/.local/share/claude/versions/2.1.296", identifier: "com.anthropic.claude-code", team: "Q6L2SF6YDW",
        organization: "Anthropic PBC")

    func owner(_ process: Int32) throws -> MachineOwner {
        try #require(processes.owner(process))
    }

    // osmates mcp (500) under zsh (400) under Claude Code (300), which a terminal's shell (200) started.
    func tree() throws {
        processes.run(200, startedAt: Date(timeIntervalSince1970: 10), parent: 1)
        processes.run(300, startedAt: Date(timeIntervalSince1970: 20), parent: 200)
        processes.run(400, startedAt: Date(timeIntervalSince1970: 30), parent: 300)
        processes.run(500, startedAt: Date(timeIntervalSince1970: 40), parent: 400)
        identities.sign(try owner(200), as: FakeCodeIdentity.platform("/bin/zsh"))
        identities.sign(try owner(300), as: claude)
        identities.sign(try owner(400), as: FakeCodeIdentity.platform("/bin/zsh"))
    }

    var locator: ClientLocator {
        ClientLocator(processes: processes, identities: identities)
    }

    @Test func skipsPartsOfMacOS() throws {
        try tree()
        let client = locator.client(of: try owner(500), reportedName: "Claude Code")
        #expect(client.kind == .team && client.name == "claude-code" && client.organization == "Anthropic PBC")
        #expect(client.reportedName == "Claude Code")
    }

    @Test func stopsAtLaunchdAsUnidentified() throws {
        processes.run(400, startedAt: Date(timeIntervalSince1970: 30), parent: 1)
        processes.run(500, startedAt: Date(timeIntervalSince1970: 40), parent: 400)
        identities.sign(try owner(400), as: FakeCodeIdentity.platform("/bin/zsh"))
        let client = locator.client(of: try owner(500), reportedName: "Claude Code")
        #expect(client.kind == .unidentified)
        #expect(client.key.hasPrefix("session:500@"))
    }

    // Claude Code's identifier went to another process while it was read: its start time differs.
    @Test func noticesAReusedProcessIdentifier() throws {
        try tree()
        identities.sign(MachineOwner(processIdentifier: 300, startedAt: Date(timeIntervalSince1970: 20)), as: claude)
        processes.run(300, startedAt: Date(timeIntervalSince1970: 99), parent: 200)
        let client = locator.client(of: try owner(500), reportedName: nil)
        #expect(client.kind == .unidentified)
    }

    @Test func givesUpAfterEightAncestors() throws {
        processes.run(100, startedAt: Date(timeIntervalSince1970: 1), parent: 1)
        identities.sign(try owner(100), as: claude)
        var parent: Int32 = 100
        for process in Int32(101)...Int32(109) {
            processes.run(process, startedAt: Date(timeIntervalSince1970: Double(process)), parent: parent)
            identities.sign(try owner(process), as: FakeCodeIdentity.platform("/bin/sh"))
            parent = process
        }
        processes.run(600, startedAt: Date(timeIntervalSince1970: 600), parent: parent)
        #expect(locator.client(of: try owner(600), reportedName: nil).kind == .unidentified)
    }

    @Test func returnsTheClientsProcess() throws {
        try tree()
        let found = locator.locate(from: try owner(500))
        #expect(found.process == (try owner(300)) && found.client.name == "claude-code")

        processes.run(600, startedAt: Date(timeIntervalSince1970: 60), parent: 1)
        let alone = locator.locate(from: try owner(600))
        #expect(alone.process == nil && alone.client.kind == .unidentified)
    }

    // A Homebrew bash that /etc/shells lists is passed as macOS's shells are; one it does not list is the client
    // (ADR-0143).
    @Test func walksPastListedShells() throws {
        processes.run(300, startedAt: Date(timeIntervalSince1970: 20), parent: 1)
        processes.run(400, startedAt: Date(timeIntervalSince1970: 30), parent: 300)
        processes.run(500, startedAt: Date(timeIntervalSince1970: 40), parent: 400)
        identities.sign(try owner(300), as: claude)
        identities.sign(try owner(400), as: FakeCodeIdentity.adHoc("/opt/homebrew/Cellar/bash/5.3/bin/bash"))

        let listed = ClientLocator(
            processes: processes, identities: identities, loginShells: { ["/opt/homebrew/Cellar/bash/5.3/bin/bash"] })
        #expect(listed.locate(from: try owner(500)).process == (try owner(300)))
        #expect(listed.locate(from: try owner(500)).client.name == "claude-code")

        let unlisted = locator.locate(from: try owner(500))
        #expect(unlisted.process == (try owner(400)) && unlisted.client.name == "bash")
    }

    // /etc/shells is read at each walk, so a shell the person lists while osmatesd runs counts from the next command.
    @Test func aShellListedLaterIsPassed() throws {
        processes.run(300, startedAt: Date(timeIntervalSince1970: 20), parent: 1)
        processes.run(400, startedAt: Date(timeIntervalSince1970: 30), parent: 300)
        processes.run(500, startedAt: Date(timeIntervalSince1970: 40), parent: 400)
        identities.sign(try owner(300), as: claude)
        identities.sign(try owner(400), as: FakeCodeIdentity.adHoc("/opt/homebrew/Cellar/bash/5.3/bin/bash"))
        let shells = Locked<Set<String>>([])
        let locator = ClientLocator(processes: processes, identities: identities, loginShells: { shells.value })

        #expect(locator.locate(from: try owner(500)).process == (try owner(400)))
        shells.withLock { _ = $0.insert("/opt/homebrew/Cellar/bash/5.3/bin/bash") }
        #expect(locator.locate(from: try owner(500)).process == (try owner(300)))
    }
}
