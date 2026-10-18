import AppKit
import Foundation
import OSMatesDomain

// Open in Terminal: a `.command` file that deletes itself and runs `osmates ssh <name>`, opened by whichever app opens
// `.command` files, Terminal unless the person chose another. No URL scheme and no Apple events (ADR-0056).
public enum TerminalScript {
    public static var folder: URL {
        FileManager.default.temporaryDirectory.appending(path: "OSMates SSH", directoryHint: .isDirectory)
    }

    public static func text(command: URL, machine: String) -> String {
        """
        #!/bin/sh
        rm -f -- "$0"; rmdir -- "${0%/*}" 2>/dev/null
        exec \(SSHConfiguration.shellQuoted(command.path)) ssh \(SSHConfiguration.shellQuoted(machine))

        """
    }

    // In a folder of its own, which only the person may open.
    public static func write(command: URL, machine: String, in folder: URL) throws -> URL {
        let directory = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let script = directory.appending(path: "\(machine).command")
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw SSHLaunchError.cannotWrite(script.path, error.localizedDescription)
        }
        guard
            FileManager.default.createFile(
                atPath: script.path, contents: Data(text(command: command, machine: machine).utf8),
                attributes: [.posixPermissions: 0o700])
        else { throw SSHLaunchError.cannotWrite(script.path, String(cString: strerror(errno))) }
        return script
    }

    @MainActor
    public static func open(command: URL, machine: String) throws {
        let script = try write(command: command, machine: machine, in: folder)
        guard NSWorkspace.shared.open(script) else {
            try? FileManager.default.removeItem(at: script.deletingLastPathComponent())
            throw SSHLaunchError.notOpened(script.lastPathComponent)
        }
    }
}

// Open in VS Code: the command-line tool VS Code documents, `code --remote ssh-remote+<host> <path>`, of the app that
// opens vscode:// URLs. The tool starts VS Code through `open`, so VS Code is not OSMates' child.
public enum VSCode {
    public static func application() -> URL? {
        guard let scheme = URL(string: "vscode://"), let app = NSWorkspace.shared.urlForApplication(toOpen: scheme)
        else { return nil }
        return FileManager.default.isExecutableFile(atPath: command(in: app).path) ? app : nil
    }

    public static func command(in app: URL) -> URL {
        app.appending(path: "Contents/Resources/app/bin/code")
    }

    public static func arguments(host: String, home: String) -> [String] {
        ["--remote", "ssh-remote+\(host)", home]
    }

    public static func openRemote(host: String, home: String) async throws {
        guard let app = application() else { throw SSHLaunchError.noVSCode }
        let process = Process()
        process.executableURL = command(in: app)
        process.arguments = arguments(host: host, home: home)
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { ended in
                let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                if ended.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(
                        throwing: SSHLaunchError.vsCodeFailed(
                            ended.terminationStatus, said.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: SSHLaunchError.vsCodeFailed(-1, error.localizedDescription))
            }
        }
    }
}

public enum SSHLaunchError: Error, Equatable, Sendable {
    case cannotWrite(String, String)
    case notOpened(String)
    case noVSCode
    case vsCodeFailed(Int32, String)
}

extension SSHLaunchError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .cannotWrite(let path, let reason):
            "\(path) could not be written: \(reason)"
        case .notOpened(let name):
            "No app opened \(name). Copy the command and paste it into a terminal."
        case .noVSCode:
            "VS Code is not installed, or its code command is missing from the app."
        case .vsCodeFailed(let status, let said):
            "VS Code's code command exited with \(status)\(said.isEmpty ? "." : ": \(said)")"
        }
    }
}
