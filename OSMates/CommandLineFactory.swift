import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesPlatform
import OSMatesPresentation

// Settings > General > Command Line, which a Debug UI test points at a home of its own with zsh (ADR-0127 point 12).
enum CommandLineFactory {
    static func setup(app: URL, readOnly: Bool) -> CommandLineSetup {
        let (linker, editor, repairs) = adapters()
        let home = linker.home
        let thisApp = app.resolvingSymlinksInPath().path(percentEncoded: false)
        let state: @Sendable (ServiceIdentity?) -> CommandLineState = { elsewhere in
            CommandLineState.of(
                linker.scan(), thisApp: thisApp, pathLines: pathLines(editor.status()), readOnly: readOnly,
                serviceElsewhere: elsewhere)
        }
        let addPath: @Sendable () throws -> Void = {
            do {
                if let change = try editor.planInstall() { try editor.apply(change) }
            } catch ClientError.readOnly(let file, .append(let lines)) {
                throw CommandLineSetup.ReadOnlyFile(file: DisplayPath.abbreviated(file, home: home), lines: lines)
            }
        }
        let removePath: @Sendable () throws -> Void = {
            if let change = try editor.planUninstall() { try editor.apply(change) }
        }
        let repair: (@Sendable () throws -> Void)? =
            repairs && !readOnly ? { @Sendable in _ = try linker.repairIfGone(app: app) } : nil
        return CommandLineSetup(
            personalLink: DisplayPath.abbreviated(linker.personalLink, home: home),
            folder: DisplayPath.abbreviated(linker.folder, home: home),
            display: { DisplayPath.abbreviated(URL(filePath: $0), home: home) }, state: state,
            shell: { shell(editor, home: home) }, link: { try linker.link(to: app) },
            unlink: { try linker.unlink() }, addPath: addPath, removePath: removePath, repair: repair)
    }

    // A Debug build reads and writes only in the UI tests' home, and repairs nothing outside it.
    private static func adapters() -> (CommandLineLinker, ShellPathEditor, repairs: Bool) {
        let build: @Sendable (URL) -> AppBuild? = { AppSignature.build(ofApp: $0) }
        #if DEBUG
            if let test = TestClientHome.folder {
                return (
                    CommandLineLinker(
                        home: test, homebrewFolder: nil, caskroom: nil, systemFolder: nil, buildOfApp: build),
                    ShellPathEditor(home: test, shell: .zsh), true
                )
            }
            let repairs = false
        #else
            let repairs = true
        #endif
        let home = FileManager.default.homeDirectoryForCurrentUser
        return (
            CommandLineLinker.person(home: home, buildOfApp: build),
            ShellPathEditor(home: home, shell: .current), repairs
        )
    }

    nonisolated private static func pathLines(_ status: ShellPathEditor.Status) -> CommandLineState.PathLines {
        switch status {
        case .installed: .on
        case .unsupported(let shell): .unsupported(shell: shell)
        case .notInstalled, .noFile, .unreadable: .off
        }
    }

    nonisolated private static func shell(_ editor: ShellPathEditor, home: URL) -> CommandLineSetup.Shell {
        let status = editor.status()
        if case .unsupported(let shell) = status { return .init(kind: .unsupported(shell: shell)) }
        let file = editor.file.map { DisplayPath.abbreviated($0, home: home) } ?? ""
        let unreadable: String? = if case .unreadable(let reason) = status { reason } else { nil }
        if editor.shell == .fish {
            return .init(kind: .ownFile(file: file), unreadable: unreadable)
        }
        switch status {
        case .noFile, .installed(madeFile: true):
            return .init(kind: .makes(file: file), unreadable: unreadable)
        default:
            let backup = editor.backup.map { DisplayPath.abbreviated($0, home: home) } ?? file + ".osmates-backup"
            return .init(kind: .appends(file: file, backup: backup), unreadable: unreadable)
        }
    }
}
