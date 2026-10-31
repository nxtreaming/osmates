import Foundation
import OSMatesClients
import OSMatesDomain
import Testing

// Two marked lines at the end of the login shell's startup file, in and out again byte for byte (ADR-0127 point 2).
@Suite final class ShellPathEditorTests {
    let home: URL
    let editor: ShellPathEditor
    let original = "export EDITOR=vi\neval \"$(tool init zsh)\"\n"

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-shell-home-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        editor = ShellPathEditor(home: home, shell: .zsh)
    }

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    var zprofile: URL { home.appending(path: ".zprofile") }
    let marker = "# OSMates: Settings > General > Command Line removes these two lines."
    let line = #"case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$PATH:$HOME/.local/bin" ;; esac"#

    func write(_ text: String, to file: URL? = nil, mode: Int = 0o644) throws {
        let file = file ?? zprofile
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }

    func contents(_ file: URL? = nil) throws -> String {
        try String(contentsOf: file ?? zprofile, encoding: .utf8)
    }

    func install(_ editor: ShellPathEditor? = nil) throws {
        let editor = editor ?? self.editor
        try editor.apply(try #require(try editor.planInstall()))
    }

    func uninstall(_ editor: ShellPathEditor? = nil) throws {
        let editor = editor ?? self.editor
        try editor.apply(try #require(try editor.planUninstall()))
    }

    @Test func picksTheFileForEachShell() throws {
        #expect(ShellPathEditor(home: home, shell: .zsh).file == zprofile)
        let bash = ShellPathEditor(home: home, shell: .bash)
        #expect(bash.file == home.appending(path: ".bash_profile"), "bash with none of its three")
        try write("", to: home.appending(path: ".profile"))
        #expect(bash.file == home.appending(path: ".profile"))
        try write("", to: home.appending(path: ".bash_login"))
        #expect(bash.file == home.appending(path: ".bash_login"), "the first of the three that exists")
        #expect(
            ShellPathEditor(home: home, shell: .fish).file == home.appending(path: ".config/fish/conf.d/osmates.fish"))
        let tcsh = ShellPathEditor(home: home, shell: ShellPathEditor.LoginShell(path: "/bin/tcsh"))
        #expect(tcsh.file == nil)
        #expect(tcsh.status() == .unsupported(shell: "/bin/tcsh"))
        #expect(try tcsh.planInstall() == nil)
        #expect(ShellPathEditor.LoginShell(path: "/opt/homebrew/bin/fish") == .fish)
        #expect(ShellPathEditor.LoginShell(path: "/bin/bash") == .bash)
    }

    @Test func appendsTwoLinesAfterABlankLine() throws {
        try write(original)
        #expect(editor.status() == .notInstalled)

        try install()

        #expect(try contents() == original + "\n" + marker + "\n" + line + "\n")
        #expect(editor.status() == .installed(madeFile: false))
        try write("export EDITOR=vi")
        try install()
        #expect(try contents() == "export EDITOR=vi\n\n" + marker + "\n" + line + "\n", "a last line without LF")
    }

    @Test func makesAFileWithItsMarker() throws {
        #expect(editor.status() == .noFile)
        let plan = try #require(try editor.planInstall())
        #expect(plan.backup == nil)

        try editor.apply(plan)

        let made = "# OSMates made this file; Settings > General > Command Line removes these two lines and it."
        #expect(try contents() == made + "\n" + line + "\n")
        #expect(editor.status() == .installed(madeFile: true))
        #expect(
            try FileManager.default.attributesOfItem(atPath: zprofile.path)[.posixPermissions] as? Int == 0o644)
    }

    @Test func makesAndDeletesFishsFile() throws {
        let fish = ShellPathEditor(home: home, shell: .fish)
        let file = try #require(fish.file)

        try install(fish)

        #expect(
            try contents(file)
                == "# OSMates made this file; Settings > General > Command Line removes it.\n"
                + "fish_add_path --path --append ~/.local/bin\n")
        try uninstall(fish)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path), "conf.d stays")
    }

    @Test func installsNothingWhenTheLinesAreIn() throws {
        try write(original)
        try install()

        #expect(try editor.planInstall() == nil)

        try write("")
        #expect(try editor.planUninstall() == nil)
    }

    @Test func uninstallRemovesExactlyTheLinesAndTheBlankLine() throws {
        try write(original)
        try install()
        try write(try contents() + "export LATER=1\n")

        try uninstall()

        #expect(try contents() == original + "export LATER=1\n")
        #expect(editor.status() == .notInstalled)
        try write("\n\n")
        try install()
        try uninstall()
        #expect(try contents() == "\n\n", "only the blank line install added")
    }

    @Test func deletesAFileItMadeWhenNothingElseIsLeft() throws {
        try install()
        try uninstall()
        #expect(!FileManager.default.fileExists(atPath: zprofile.path))

        try install()
        try write(try contents() + "export MINE=1\n")
        try uninstall()
        #expect(try contents() == "export MINE=1\n", "the person's line keeps the file")
    }

    @Test func keepsCRLF() throws {
        let crlf = "export EDITOR=vi\r\nexport PAGER=less\r\n"
        try write(crlf)

        try install()

        #expect(try contents() == crlf + "\r\n" + marker + "\r\n" + line + "\r\n")
        #expect(editor.status() == .installed(madeFile: false))
        try uninstall()
        #expect(try contents() == crlf)
    }

    @Test func backsUpFirst() throws {
        try write(original)
        let plan = try #require(try editor.planInstall())
        #expect(plan.backup == home.appending(path: ".zprofile.osmates-backup"))

        try editor.apply(plan)

        #expect(try contents(home.appending(path: ".zprofile.osmates-backup")) == original)
    }

    @Test func writesThroughALinkedFile() throws {
        let dotfile = home.appending(path: "dotfiles/zprofile")
        try write(original, to: dotfile, mode: 0o600)
        try FileManager.default.createSymbolicLink(at: zprofile, withDestinationURL: dotfile)

        try install()

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: zprofile.path) == dotfile.path)
        #expect(try contents(dotfile) == original + "\n" + marker + "\n" + line + "\n")
        #expect(try FileManager.default.attributesOfItem(atPath: dotfile.path)[.posixPermissions] as? Int == 0o600)
        try uninstall()
        #expect(try contents(dotfile) == original)
    }

    @Test func givesTheLinesForAFileThatCannotBeWritten() throws {
        try write(original, mode: 0o444)
        let plan = try #require(try editor.planInstall())

        #expect(throws: ClientError.readOnly(zprofile, .append(marker + "\n" + line))) { try self.editor.apply(plan) }

        #expect(try contents() == original)
    }

    @Test func refusesAFileChangedSinceThePlan() throws {
        try write(original)
        let plan = try #require(try editor.planInstall())
        try write(original + "export LATER=1\n")

        #expect(throws: ClientError.changedSincePlan(zprofile)) { try self.editor.apply(plan) }

        #expect(try contents() == original + "export LATER=1\n")
    }

    // The line twice, as a nested login shell runs it: the folder once, last.
    @Test(.timeLimit(.minutes(1))) func theLineAddsTheFolderOnceAtTheEnd() throws {
        for (shell, options) in [("/bin/zsh", ["-f"]), ("/bin/bash", ["--noprofile", "--norc"])] {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(filePath: shell)
            process.arguments = options + ["-c", "\(line)\n\(line)\nprintf '%s' \"$PATH\""]
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": DisplayPath.bare(home)]
            process.standardOutput = output
            try process.run()
            let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()

            let folder = DisplayPath.bare(home) + "/.local/bin"
            #expect(process.terminationStatus == 0, "\(shell)")
            #expect(printed == "/usr/bin:/bin:\(folder)", "\(shell)")
        }
    }
}
