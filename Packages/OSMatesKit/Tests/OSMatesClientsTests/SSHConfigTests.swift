import Foundation
import OSMatesClients
import OSMatesDomain
import Testing

// The include goes in at the very top of ~/.ssh/config and out again byte for byte (ADR-0056).
@Suite final class SSHConfigEditorTests {
    let home: URL
    let included: URL
    let editor: SSHConfigEditor

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-ssh-home-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        included = home.appending(path: "Library/Application Support/OSMates/SSH/config")
        editor = SSHConfigEditor(home: home, includedFile: included)
    }

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    var config: URL { home.appending(path: ".ssh/config") }
    let original = "Host *\n  User someone\n\nHost web\n  HostName web.example.com\n"

    func write(_ text: String, mode: Int = 0o640) throws {
        try FileManager.default.createDirectory(
            at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: config)
        try Data(text.utf8).write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: config.path)
    }

    func contents() throws -> String {
        try String(contentsOf: config, encoding: .utf8)
    }

    func mode(of url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    func install() throws {
        try editor.apply(try #require(try editor.planInstall()))
    }

    func uninstall() throws {
        try editor.apply(try #require(try editor.planUninstall()))
    }

    @Test func putsTheMarkedIncludeAtTheTopAndKeepsTheRest() throws {
        try write(original)
        #expect(editor.includeLine == #"Include "~/Library/Application Support/OSMates/SSH/config""#)
        let plan = try #require(try editor.planInstall())
        #expect(plan.diff == "+\(editor.addedLines.replacing("\n", with: "\n+"))")

        try editor.apply(plan)

        let lines = try contents().components(separatedBy: "\n")
        #expect(lines.prefix(3) == [lines[0], editor.includeLine, ""] && lines[0].hasPrefix("# OSMates: "))
        #expect(try contents().hasSuffix("\n\n" + original))
        #expect(try mode(of: config) == 0o640, "the file keeps its mode")
        #expect(try String(contentsOf: editor.backup, encoding: .utf8) == original)
        #expect(editor.status() == .installed)
        #expect(try editor.planInstall() == nil, "a second install changes nothing")
    }

    @Test func uninstallGivesTheFileBackByteForByte() throws {
        for text in [original, "", "Host a\r\n  User b\r\n", "Host last-line-without-newline"] {
            try write(text)
            try install()
            try uninstall()
            #expect(try Data(contentsOf: config) == Data(text.utf8), "\(text.debugDescription)")
            #expect(editor.status() == .notInstalled)
            #expect(try editor.planUninstall() == nil)
        }
    }

    @Test func keepsCRLFLines() throws {
        try write("Host a\r\n  User b\r\n")
        try install()
        #expect(try contents().hasPrefix("# OSMates: osmates ssh-config uninstall removes these two lines.\r\n"))
        #expect(try contents().contains("\r\n\(editor.includeLine)\r\n\r\nHost a\r\n"))
    }

    @Test func makesTheFileAndItsFolderAndDeletesTheFileItMade() throws {
        #expect(editor.status() == .noFile)
        let plan = try #require(try editor.planInstall())
        #expect(plan.diff == "+\(editor.createdLines.replacing("\n", with: "\n+"))")

        try editor.apply(plan)

        #expect(try contents() == editor.createdLines + "\n")
        #expect(editor.createdLines.hasPrefix("# OSMates made this file; "))
        #expect(try mode(of: config.deletingLastPathComponent()) == 0o700)
        #expect(try mode(of: config) == 0o600)
        #expect(editor.status() == .installed)
        #expect(!FileManager.default.fileExists(atPath: editor.backup.path))

        let removal = try #require(try editor.planUninstall())
        #expect(removal.deletesFile)
        try editor.apply(removal)
        #expect(!FileManager.default.fileExists(atPath: config.path))
        #expect(FileManager.default.fileExists(atPath: config.deletingLastPathComponent().path), "~/.ssh stays")
        #expect(editor.status() == .noFile)
    }

    @Test func editsTheTargetOfALink() throws {
        let target = home.appending(path: "dotfiles/ssh_config")
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(original.utf8).write(to: target)
        try FileManager.default.createDirectory(
            at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)

        try install()

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: config.path) == target.path)
        #expect(try String(contentsOf: target, encoding: .utf8).hasSuffix(original))
        #expect(editor.status() == .installed)
    }

    @Test func refusesAFileThatChangedSinceThePlan() throws {
        try write(original)
        let plan = try #require(try editor.planInstall())
        try write(original + "Host late\n")

        #expect(throws: ClientError.changedSincePlan(config)) { try editor.apply(plan) }
        #expect(try contents() == original + "Host late\n")
    }

    @Test func countsTheLineAReadOnlyFileGetsByHand() throws {
        try write(original, mode: 0o440)
        let plan = try #require(try editor.planInstall())

        #expect(throws: ClientError.readOnly(config, .add(editor.includeLine))) { try editor.apply(plan) }
        #expect(try contents() == original)

        try write("\(editor.includeLine)\n\n\(original)", mode: 0o440)

        #expect(editor.status() == .installedByHand)
        #expect(try editor.planInstall() == nil)
        #expect(throws: ClientError.addedByThePerson(config, line: editor.includeLine)) { try editor.planUninstall() }
    }

    @Test func givesTheLinesToRemoveFromAFileThatBecameReadOnly() throws {
        try write(original)
        try install()
        try FileManager.default.setAttributes([.posixPermissions: 0o440], ofItemAtPath: config.path)
        let plan = try #require(try editor.planUninstall())
        let error = ClientError.readOnly(config, .remove(editor.addedLines))

        #expect(throws: error) { try editor.apply(plan) }
        #expect(error.description.hasSuffix("Remove these lines from it yourself:\n\(editor.addedLines)"))
        #expect(editor.status() == .installed)
    }

    @Test func countsAnIncludeOfItsFileOnlyBeforeAnyHostOrMatch() throws {
        let counted = [
            "include ~/Library/Application\\ Support/OSMates/SSH/config",
            "  Include = \"\(included.path)\" ~/.ssh/other",
            "Include \"../Library/Application Support/OSMates/SSH/config\"",
        ]
        for line in counted {
            try write("# mine\n\(line)\n\nHost *\n  User someone\n")
            #expect(editor.status() == .installedByHand, "\(line)")
        }
        let ignored = [
            "Host web\n  \(editor.includeLine)\n",
            "Match host web\n\(editor.includeLine)\n",
            "# \(editor.includeLine)\n",
            "Include \"~/Library/Application Support/OSMates/SSH/other\"\n",
            "Include %d/Library/Application\\ Support/OSMates/SSH/config\n",
        ]
        for text in ignored {
            try write(text)
            #expect(editor.status() == .notInstalled, "\(text)")
        }
    }
}

// The person's patterns, through ~/.ssh/config and what it includes, as ssh reads them.
@Suite(.timeLimit(.minutes(1))) final class SSHUserConfigurationTests {
    let home: URL
    let own: URL

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-ssh-person-\(UUID().uuidString)", directoryHint: .isDirectory)
        own = home.appending(path: "Library/Application Support/OSMates/SSH/config")
        try FileManager.default.createDirectory(at: own.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: home.appending(path: ".ssh/config.d"), withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    func write(_ text: String, to path: String) throws {
        let file = home.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func patterns() async -> [String] {
        await SSHUserConfiguration(home: home, excluding: own).hostPatterns()
    }

    @Test func followsIncludesAsSSHDoes() async throws {
        try write(
            """
            Include "~/Library/Application Support/OSMates/SSH/config"
            Include config.d/*
            Host dev
            Include ~/extra/ssh
            Include %d/tokens ${HOME}/variables
            """, to: ".ssh/config")
        try write("Host from-own-file\n", to: "Library/Application Support/OSMates/SSH/config")
        try write("Host a1\n", to: ".ssh/config.d/a")
        try write("Host b1\nInclude nested\n", to: ".ssh/config.d/b")
        try write("Host nested-host\n", to: ".ssh/nested")
        try write("Match host extra-host\n", to: "extra/ssh")
        try write("Host from-token\n", to: "tokens")

        #expect(await patterns() == ["dev", "a1", "b1", "nested-host", "extra-host"])
    }

    @Test func stopsSixteenIncludesDeep() async throws {
        try write("Host level0\nInclude level1\n", to: ".ssh/config")
        for level in 1...20 {
            try write("Host level\(level)\nInclude level\(level + 1)\n", to: ".ssh/level\(level)")
        }
        #expect(await patterns() == (0...16).map { "level\($0)" })
    }

    @Test func skipsWhatItCannotRead() async throws {
        try write("Include unreadable\nHost dev\n", to: ".ssh/config")
        try write("Host secret\n", to: ".ssh/unreadable")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: home.appending(path: ".ssh/unreadable").path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: home.appending(path: ".ssh/unreadable").path)
        }
        #expect(await patterns() == ["dev"])
        #expect(await SSHUserConfiguration(home: home.appending(path: "nobody"), excluding: own).hostPatterns().isEmpty)
    }
}
