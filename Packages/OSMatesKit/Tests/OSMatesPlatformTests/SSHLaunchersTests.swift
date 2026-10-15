import Foundation
import OSMatesPlatform
import Testing

// Open in Terminal runs a `.command` that deletes itself; nothing here opens an app (ADR-0056).
@Suite(.timeLimit(.minutes(1))) final class TerminalScriptTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-terminal-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func deletesItselfAndRunsOSMatesSSH() {
        let text = TerminalScript.text(command: URL(filePath: "/A B/O's/osmates"), machine: "dev")
        #expect(text.hasPrefix("#!/bin/sh\n"))
        #expect(text.contains(#"rm -f -- "$0"; rmdir -- "${0%/*}" 2>/dev/null"#))
        #expect(text.hasSuffix(#"exec '/A B/O'\''s/osmates' ssh 'dev'"# + "\n"))
    }

    @Test func runsOnceInAFolderOfItsOwn() throws {
        // A stand-in for the CLI, which prints its arguments.
        let command = folder.appending(path: "bin/fake osmates")
        try FileManager.default.createDirectory(
            at: command.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho \"$@\"\n".utf8).write(to: command)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)

        let script = try TerminalScript.write(command: command, machine: "dev", in: folder.appending(path: "scripts"))

        #expect(script.lastPathComponent == "dev.command")
        let attributes = try FileManager.default.attributesOfItem(atPath: script.path)
        #expect(attributes[.posixPermissions] as? Int == 0o700)
        let folderMode = try FileManager.default.attributesOfItem(atPath: script.deletingLastPathComponent().path)
        #expect(folderMode[.posixPermissions] as? Int == 0o700)

        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [script.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        #expect(printed == "ssh dev\n")
        #expect(!FileManager.default.fileExists(atPath: script.path))
        #expect(!FileManager.default.fileExists(atPath: script.deletingLastPathComponent().path))
    }
}

@Suite struct VSCodeTests {
    @Test func opensTheHomeOfTheMachineOverRemoteSSH() {
        #expect(VSCode.arguments(host: "dev", home: "/home/dat") == ["--remote", "ssh-remote+dev", "/home/dat"])
        #expect(
            VSCode.arguments(host: "win.osmates", home: "/C:/Users/dat")
                == ["--remote", "ssh-remote+win.osmates", "/C:/Users/dat"])
        let app = URL(filePath: "/Applications/Visual Studio Code.app")
        #expect(VSCode.command(in: app).path == "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code")
    }
}
