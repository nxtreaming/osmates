import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesProcess

// Starts the agent's program as a shell would, so a bare name is found on PATH (ADR-0203).
public struct HostAgentPrograms: AgentPrograms {
    public init() {}

    public func run(
        _ command: [String], environment: [String: String], in folder: String, output: String, errors: String,
        within limit: Duration
    ) async throws -> AgentProgramExit {
        guard let name = command.first else { throw ServiceError.invalidInput("A run needs an agent's program.") }
        var merged = ProcessInfo.processInfo.environment
        merged.merge(environment) { $1 }
        let program = try Self.locate(name, in: folder, path: merged["PATH"] ?? "/usr/bin:/bin")
        let outputs = try [output, errors].map(Self.create)
        defer {
            for handle in outputs {
                try? handle.close()
            }
        }
        let ended = try await ChildProcess.run(
            program, Array(command.dropFirst()), environment: merged,
            in: URL(filePath: folder, directoryHint: .isDirectory),
            output: outputs[0], errors: outputs[1], within: limit)
        return AgentProgramExit(
            exitCode: ended.signal == nil ? ended.status : nil, signal: ended.signal, timedOut: ended.timedOut)
    }

    static func locate(_ name: String, in folder: String, path: String) throws -> URL {
        if name.contains("/") {
            let url = URL(filePath: name, relativeTo: URL(filePath: folder, directoryHint: .isDirectory))
            guard access(url.path(percentEncoded: false), X_OK) == 0 else {
                throw ServiceError.invalidInput("\(name) is not a program you can run.")
            }
            return url.absoluteURL
        }
        for directory in path.split(separator: ":") where !directory.isEmpty {
            let candidate = String(directory) + "/" + name
            if access(candidate, X_OK) == 0 {
                return URL(filePath: candidate)
            }
        }
        throw ServiceError.invalidInput("\(name) is not on PATH.")
    }

    // A new file, 0600, through no link at its name.
    private static func create(_ path: String) throws -> FileHandle {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}
