import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesProcess
import Synchronization

// The person's agent as a child of the app, its standard input and output one end of a socket pair that LineSocket
// reads (ADR-0200). It gets the app's environment, with its own folder and the installers' folders on the PATH, so an
// npm script's `env node` resolves; nothing of OSMates' is added.
public struct ChildLocalAgents: LocalAgentLauncher, LocalAgentFinder {
    // A diff of a large file comes as one line.
    public static let lineLimit = 32 << 20
    public static let errorsKept = 8 << 10

    private let environment: [String: String]
    private let home: URL
    private let installerFolders: [URL]

    // `installerFolders` nil is the catalog's.
    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser, installerFolders: [URL]? = nil
    ) {
        self.environment = environment
        self.home = home
        self.installerFolders = installerFolders ?? LocalAgentCatalog.installerFolders(home: home)
    }

    var searchFolders: [URL] {
        let path = (environment["PATH"] ?? "").split(separator: ":").map { URL(filePath: String($0)) }
        let versions = home.appending(path: ".nvm/versions/node")
        let nodes = ((try? FileManager.default.contentsOfDirectory(atPath: versions.path)) ?? [])
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { versions.appending(path: $0).appending(path: "bin") }
        var seen = Set<String>()
        return (path + installerFolders + nodes).filter {
            seen.insert($0.standardizedFileURL.path).inserted
        }
    }

    public func installed() -> [LocalAgentProgram] {
        let folders = searchFolders
        return LocalAgentCatalog.entries.compactMap { entry in
            for command in entry.commands {
                for folder in folders {
                    let candidate = folder.appending(path: command)
                    if FileManager.default.isExecutableFile(atPath: candidate.path) {
                        return LocalAgentProgram(
                            name: entry.name, executable: candidate.path(percentEncoded: false),
                            arguments: entry.arguments)
                    }
                }
            }
            return nil
        }
    }

    func childEnvironment(for program: LocalAgentProgram) -> [String: String] {
        var environment = environment
        let own = URL(filePath: program.executable).deletingLastPathComponent().path
        var seen = Set<String>()
        environment["PATH"] = ([own] + searchFolders.map(\.path))
            .filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        environment["HOME"] = home.path
        return environment
    }

    public func start(_ program: LocalAgentProgram, in folder: String) throws -> any LocalAgentProcess {
        guard program.executable.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: program.executable)
        else {
            throw LocalAgentFailure.cannotStart(program: program.name, reason: "\(program.executable) can't be run.")
        }
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw LocalAgentFailure.cannotStart(program: program.name, reason: String(cString: strerror(errno)))
        }
        // Neither end may reach another child: the agent holding the app's end would never read as ended.
        for descriptor in descriptors {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        }
        let agentEnd = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        let appEnd = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let errors = Pipe()
        let process = Process()
        process.executableURL = URL(filePath: program.executable)
        process.arguments = program.arguments
        process.environment = childEnvironment(for: program)
        process.currentDirectoryURL = URL(filePath: folder, directoryHint: .isDirectory)
        process.standardInput = agentEnd
        process.standardOutput = agentEnd
        process.standardError = errors
        let child = ChildLocalAgent(errors: errors.fileHandleForReading)
        process.terminationHandler = { ended in
            let status = ended.terminationStatus
            child.ended(ended.terminationReason == .exit ? .status(status) : .signal(status))
        }
        do {
            try process.run()
        } catch {
            throw LocalAgentFailure.cannotStart(program: program.name, reason: error.localizedDescription)
        }
        try? agentEnd.close()
        child.started(process, channel: LineSocket(appEnd, limit: Self.lineLimit))
        return child
    }
}

final class ChildLocalAgent: LocalAgentProcess {
    enum End: Sendable {
        case status(Int32)
        case signal(Int32)
    }

    private struct State {
        var pid: pid_t?
        // Kept until its end, which its termination handler reports.
        var process: Process?
        var channel: LineSocket?
        var end: End?
        var errors = Data()
        var waiting: [CheckedContinuation<LocalAgentExit, Never>] = []
    }

    private let state = Mutex(State())

    init(errors: FileHandle) {
        errors.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.state.withLock { state in
                state.errors.append(data)
                if state.errors.count > ChildLocalAgents.errorsKept {
                    state.errors = Data(state.errors.suffix(ChildLocalAgents.errorsKept))
                }
            }
        }
    }

    var channel: any LineChannel {
        guard let channel = state.withLock({ $0.channel }) else {
            preconditionFailure("A started agent has a channel.")
        }
        return channel
    }

    func started(_ process: Process, channel: LineSocket) {
        let pid = process.processIdentifier
        state.withLock { state in
            state.pid = pid
            state.channel = channel
            if state.end == nil {
                state.process = process
            }
        }
    }

    func ended(_ end: End) {
        let (waiting, exit) = state.withLock { state in
            state.end = end
            state.process = nil
            defer { state.waiting = [] }
            return (state.waiting, Self.exit(state))
        }
        for continuation in waiting {
            continuation.resume(returning: exit)
        }
    }

    func exited() async -> LocalAgentExit {
        await withCheckedContinuation { continuation in
            let exit = state.withLock { state -> LocalAgentExit? in
                guard state.end != nil else {
                    state.waiting.append(continuation)
                    return nil
                }
                return Self.exit(state)
            }
            if let exit {
                continuation.resume(returning: exit)
            }
        }
    }

    // The pid is signalled only before its end is known, so that a pid used again is left alone.
    func terminate() {
        guard send(SIGTERM) else { return }
        Task {
            try? await Task.sleep(for: ChildProcess.killAfter)
            _ = send(SIGKILL)
        }
    }

    private func send(_ signal: Int32) -> Bool {
        state.withLock { state in
            guard let pid = state.pid, state.end == nil else { return false }
            kill(pid, signal)
            return true
        }
    }

    private static func exit(_ state: State) -> LocalAgentExit {
        let errors = String(decoding: state.errors, as: UTF8.self)
        switch state.end {
        case .status(let status): return LocalAgentExit(status: status, errors: errors)
        case .signal(let signal): return LocalAgentExit(signal: signal, errors: errors)
        case nil: return LocalAgentExit(errors: errors)
        }
    }
}
