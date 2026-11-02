import Foundation
import OSMatesApplication
import OSMatesTesting
import Testing

@testable import OSMatesPlatform

// The shells the walk to an agent's client passes, as /etc/shells lists them and as their links resolve (ADR-0143).
@Suite struct LoginShellsTests {
    @Test func readsTheListedShells() {
        #expect(LoginShells.read().isSuperset(of: ["/bin/zsh", "/bin/bash", "/bin/sh"]))
    }

    @Test func keepsAShellAsListedAndAsItResolves() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "shells-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let real = folder.appending(path: "bash-5.3")
        #expect(FileManager.default.createFile(atPath: real.path, contents: Data()))
        let link = folder.appending(path: "bash")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let shells = LoginShells.resolved([link.path, "relative/zsh", "/no/such/shell"])

        let resolved = try #require(realpath(real.path, nil))
        defer { free(resolved) }
        #expect(shells.contains(link.path) && shells.contains(String(cString: resolved)))
        #expect(shells.contains("/no/such/shell") && !shells.contains("relative/zsh"))
    }

    // An upgrade moves a Homebrew shell's link to a new version: the walk after it passes the new one (ADR-0143).
    @Test func aRetargetedLinkCountsAtTheNextWalk() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "shells-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = folder.appending(path: "bash-5.2")
        let new = folder.appending(path: "bash-5.3")
        #expect(FileManager.default.createFile(atPath: old.path, contents: Data()))
        #expect(FileManager.default.createFile(atPath: new.path, contents: Data()))
        let link = folder.appending(path: "bash")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)
        let processes = FakeProcessMonitor()
        let identities = FakeCodeIdentity()
        processes.run(300, startedAt: Date(timeIntervalSince1970: 20), parent: 1)
        processes.run(400, startedAt: Date(timeIntervalSince1970: 30), parent: 300)
        processes.run(500, startedAt: Date(timeIntervalSince1970: 40), parent: 400)
        let claude = try #require(processes.owner(300))
        let shell = try #require(processes.owner(400))
        identities.sign(
            claude,
            as: FakeCodeIdentity.team("/usr/local/bin/claude", identifier: "claude", team: "T", organization: "O"))
        let locator = ClientLocator(
            processes: processes, identities: identities, loginShells: { LoginShells.resolved([link.path]) })

        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: new)
        let resolved = try #require(realpath(new.path, nil))
        defer { free(resolved) }
        identities.sign(shell, as: FakeCodeIdentity.adHoc(String(cString: resolved)))

        #expect(locator.locate(from: try #require(processes.owner(500))).process == claude)
    }
}
