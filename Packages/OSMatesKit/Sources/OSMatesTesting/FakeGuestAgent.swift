import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Runs a process by handing its command and input to `respond` once the input closes, as a program that reads all of
// its input before it writes does. A program named in `endless` runs until it is signalled.
public final class FakeGuestAgent: GuestAgent {
    public typealias Responder = @Sendable (GuestCommand) -> GuestCommandResult

    private struct Process {
        var request: GuestProcessRequest
        var input = Data()
        var inputClosed: Bool
        var outputs: [GuestOutputStream: Data] = [:]
        var exit: GuestProcessState?
        var signals: [GuestSignal] = []
    }

    private struct State {
        var connected = true
        var commands: [GuestCommand] = []
        var processes: [String: Process] = [:]
        var released: [String] = []
        var files: [String: Data] = [:]
        var clockSettings: [Date] = []
        var diskFlushes = 0
        var clipboard: [String] = []
        var session = GuestSessionState(isGraphical: true, user: "dat")
        var endless: Set<String> = []
        var nextProcess = 0
    }

    private let state = Mutex(State())
    private let respond: Responder

    public init(respond: @escaping Responder = { _ in GuestCommandResult(exitCode: 0) }) {
        self.respond = respond
    }

    public var isConnected: Bool {
        state.withLock { $0.connected }
    }

    public func disconnect() {
        state.withLock { $0.connected = false }
    }

    public func reconnect() {
        state.withLock { $0.connected = true }
    }

    public var endless: Set<String> {
        get { state.withLock { $0.endless } }
        set { state.withLock { $0.endless = newValue } }
    }

    public var commands: [GuestCommand] {
        state.withLock { $0.commands }
    }

    public var releasedProcesses: [String] {
        state.withLock { $0.released }
    }

    public func signals(of process: String) -> [GuestSignal] {
        state.withLock { $0.processes[process]?.signals ?? [] }
    }

    public var diskFlushes: Int {
        state.withLock { $0.diskFlushes }
    }

    public var clockSettings: [Date] {
        state.withLock { $0.clockSettings }
    }

    public var clipboard: [String] {
        state.withLock { $0.clipboard }
    }

    public var session: GuestSessionState {
        get { state.withLock { $0.session } }
        set { state.withLock { $0.session = newValue } }
    }

    public subscript(file path: String) -> Data? {
        get { state.withLock { $0.files[path] } }
        set { state.withLock { $0.files[path] = newValue } }
    }

    public func startProcess(_ request: GuestProcessRequest) async throws -> String {
        try checkConnected()
        let id = state.withLock { state in
            state.nextProcess += 1
            let id = String(format: "%016x", state.nextProcess)
            state.processes[id] = Process(request: request, inputClosed: !request.takesInput)
            return id
        }
        finishIfReady(id)
        return id
    }

    public func writeInput(_ data: Data, closing: Bool, to process: String, waiting wait: Duration) async throws
        -> Int
    {
        try checkConnected()
        try state.withLock { state in
            guard var record = state.processes[process] else { throw ServiceError.noSuchGuestProcess(process) }
            guard !record.inputClosed else { throw ServiceError.guestInputClosed }
            record.input.append(data)
            record.inputClosed = closing
            state.processes[process] = record
        }
        finishIfReady(process)
        return data.count
    }

    public func readOutput(
        _ stream: GuestOutputStream, of process: String, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        try checkConnected()
        func chunk() throws -> GuestOutputChunk {
            try state.withLock { state in
                guard let record = state.processes[process] else { throw ServiceError.noSuchGuestProcess(process) }
                let output = record.outputs[stream] ?? Data()
                let start = min(Int(offset), output.count)
                let end = min(start + length, output.count)
                return GuestOutputChunk(
                    data: output.subdata(in: start..<end), offset: offset,
                    isEnd: record.exit != nil && end == output.count)
            }
        }
        let first = try chunk()
        guard first.data.isEmpty, !first.isEnd, wait > .zero else { return first }
        try await Task.sleep(for: min(wait, Self.pollInterval))
        return try chunk()
    }

    public func waitForProcess(_ process: String, upTo wait: Duration) async throws -> GuestProcessState {
        try checkConnected()
        func current() throws -> GuestProcessState {
            try state.withLock { state in
                guard let record = state.processes[process] else { throw ServiceError.noSuchGuestProcess(process) }
                return record.exit ?? GuestProcessState(isRunning: true)
            }
        }
        let first = try current()
        guard first.isRunning, wait > .zero else { return first }
        try await Task.sleep(for: min(wait, Self.pollInterval))
        return try current()
    }

    // How long a wait for a running process lasts here, however long the caller would wait.
    static let pollInterval = Duration.milliseconds(2)

    public func signalProcess(_ process: String, with signal: GuestSignal) async throws {
        try checkConnected()
        try state.withLock { state in
            guard state.processes[process] != nil else { throw ServiceError.noSuchGuestProcess(process) }
            state.processes[process]?.signals.append(signal)
            if state.processes[process]?.exit == nil {
                state.processes[process]?.exit = GuestProcessState(isRunning: false, signal: 9)
            }
        }
    }

    public func releaseProcess(_ process: String) async throws {
        try checkConnected()
        state.withLock { state in
            state.processes[process] = nil
            state.released.append(process)
        }
    }

    // The process's command runs once its input is complete.
    private func finishIfReady(_ process: String) {
        guard
            let command = state.withLock({ state -> GuestCommand? in
                guard let record = state.processes[process], record.inputClosed, record.exit == nil else { return nil }
                let request = record.request
                guard !state.endless.contains(request.arguments[0]) else { return nil }
                return GuestCommand(
                    request.arguments, environment: request.environment, workingDirectory: request.workingDirectory,
                    user: request.user, standardInput: request.takesInput ? record.input : nil,
                    timeout: request.timeout ?? GuestCommand.defaultTimeout)
            })
        else { return }
        let result = respond(command)
        state.withLock { state in
            state.commands.append(command)
            state.processes[process]?.outputs = [
                .standardOutput: result.standardOutput, .standardError: result.standardError,
            ]
            state.processes[process]?.exit = GuestProcessState(
                isRunning: false, exitCode: result.exitCode, signal: result.signal, timedOut: result.timedOut)
        }
    }

    public func read(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk {
        try checkConnected()
        guard let contents = self[file: path] else { throw ServiceError.guestRequestFailed("cannot open \(path)") }
        let start = min(Int(offset), contents.count)
        let end = min(start + length, contents.count)
        return GuestFileChunk(data: contents.subdata(in: start..<end), isEnd: end - start < length)
    }

    public func write(_ chunk: GuestFileWrite) async throws {
        try checkConnected()
        try state.withLock { state in
            var contents: Data
            if chunk.truncates {
                contents = Data()
            } else {
                guard let existing = state.files[chunk.path] else {
                    throw ServiceError.guestRequestFailed("cannot open \(chunk.path)")
                }
                contents = existing
            }
            let end = Int(chunk.offset) + chunk.data.count
            if contents.count < end {
                contents.append(Data(count: end - contents.count))
            }
            contents.replaceSubrange(Int(chunk.offset)..<end, with: chunk.data)
            state.files[chunk.path] = contents
        }
    }

    public func status(ofFile path: String) async throws -> GuestFileStatus {
        try checkConnected()
        if let contents = self[file: path] {
            return GuestFileStatus(kind: .file, size: UInt64(contents.count))
        }
        let folder = path.hasSuffix("/") ? path : path + "/"
        guard state.withLock({ $0.files.keys.contains { $0.hasPrefix(folder) } }) else {
            throw ServiceError.guestRequestFailed("cannot stat \(path): No such file or directory")
        }
        return GuestFileStatus(kind: .directory, size: 0)
    }

    public func digest(ofFile path: String) async throws -> GuestFileDigest {
        try checkConnected()
        guard let contents = self[file: path] else { throw ServiceError.guestRequestFailed("cannot open \(path)") }
        let hash = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        return GuestFileDigest(size: UInt64(contents.count), sha256: hash)
    }

    public static let info = GuestInfo(
        hostname: "fake", operatingSystem: "Fake Linux", kernel: "6.12",
        addresses: [GuestAddress(interface: "enp0s1", address: "192.168.64.2")], agentVersion: "0.2.0")

    public func info() async throws -> GuestInfo {
        try checkConnected()
        return Self.info
    }

    public func sessionState() async throws -> GuestSessionState {
        try checkConnected()
        return session
    }

    public func setClipboard(_ text: String) async throws {
        try checkConnected()
        state.withLock { $0.clipboard.append(text) }
    }

    public func flushDisks() async throws {
        try checkConnected()
        state.withLock { $0.diskFlushes += 1 }
    }

    public func setClock(to date: Date) async throws {
        try checkConnected()
        state.withLock { $0.clockSettings.append(date) }
    }

    private func checkConnected() throws {
        guard isConnected else { throw ServiceError.guestAgentUnavailable("The connection is closed.") }
    }
}
