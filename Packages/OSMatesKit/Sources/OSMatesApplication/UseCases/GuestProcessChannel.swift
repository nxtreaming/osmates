import Foundation
import OSMatesDomain
import Synchronization

// One guest process's streams and exit, whether the agent is in this process (a worker) or a few hops away.
public protocol GuestProcessChannel: Sendable {
    // `offset` is where the data's first byte sits in the program's input; returns the bytes the input took in all.
    func writeInput(_ data: Data, at offset: UInt64, closing: Bool, waiting wait: Duration) async throws -> UInt64
    func readOutput(_ stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration) async throws
        -> GuestOutputChunk
    func wait(upTo wait: Duration) async throws -> GuestProcessState
    func signal(_ signal: GuestSignal) async throws
    func release() async throws
    // What a cancelled caller does to end the program.
    func killAfterCancel()
    // Releases a program that has ended or a helper whose transfer failed, without failing the caller.
    func releaseWhenAnswered() async
}

extension GuestProcessChannel {
    public func killAfterCancel() {
        Task { try? await signal(.kill) }
    }

    public func releaseWhenAnswered() async {
        try? await release()
    }
}

public struct AgentProcessChannel: GuestProcessChannel {
    public let agent: any GuestAgent
    public let process: String

    public init(agent: any GuestAgent, process: String) {
        self.agent = agent
        self.process = process
    }

    public func writeInput(_ data: Data, at offset: UInt64, closing: Bool, waiting wait: Duration) async throws
        -> UInt64
    {
        try await agent.writeInput(data, at: offset, closing: closing, to: process, waiting: wait)
    }

    public func readOutput(_ stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration)
        async throws -> GuestOutputChunk
    {
        try await agent.readOutput(stream, of: process, at: offset, length: length, waiting: wait)
    }

    public func wait(upTo wait: Duration) async throws -> GuestProcessState {
        try await agent.waitForProcess(process, upTo: wait)
    }

    public func signal(_ signal: GuestSignal) async throws {
        try await agent.signalProcess(process, with: signal)
    }

    public func release() async throws {
        try await agent.releaseProcess(process)
    }
}

public struct ServiceProcessChannel: GuestProcessChannel {
    public let service: any VirtualMachineService
    public let process: GuestProcessID

    public init(service: any VirtualMachineService, process: GuestProcessID) {
        self.service = service
        self.process = process
    }

    public func writeInput(_ data: Data, at offset: UInt64, closing: Bool, waiting wait: Duration) async throws
        -> UInt64
    {
        try await service.writeInput(data, at: offset, closing: closing, to: process, waiting: wait)
    }

    public func readOutput(_ stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration)
        async throws -> GuestOutputChunk
    {
        try await service.readOutput(stream, of: process, at: offset, length: length, waiting: wait)
    }

    public func wait(upTo wait: Duration) async throws -> GuestProcessState {
        try await service.waitForProcess(process, upTo: wait)
    }

    public func signal(_ signal: GuestSignal) async throws {
        try await service.signalProcess(process, with: signal)
    }

    public func release() async throws {
        try await service.releaseProcess(process)
    }
}

// A program a caller started and follows through a slow or silent agent: what can be sent again is asked again while
// the rule waits, and a follower that gives up names the program's PID and neither kills nor releases it. A signal
// and a release go once; a cancel's kill and release ask again in a task of their own (ADR-0071).
public struct FollowedProcess: GuestProcessChannel {
    public typealias Note = @Sendable (GuestSilence?) async -> Void

    public let channel: any GuestProcessChannel
    // For messages: the machine's name, and the program's first argument and the guest's process id for it, while
    // known.
    public let machine: String
    public let program: String
    public let pid: UInt32?
    public let rule: GuestWait
    let notes: SilenceNotes

    // A silence that ends with an answer at once is asked again after this pause, which keeps a request that fails
    // fast from asking without end.
    static let pause = Duration.milliseconds(250)

    public init(
        channel: any GuestProcessChannel, machine: String, program: String, pid: UInt32?, rule: GuestWait = .following,
        note: @escaping Note = { _ in }
    ) {
        self.init(channel: channel, machine: machine, program: program, pid: pid, rule: rule, notes: SilenceNotes(note))
    }

    init(
        channel: any GuestProcessChannel, machine: String, program: String, pid: UInt32?, rule: GuestWait,
        notes: SilenceNotes
    ) {
        self.channel = channel
        self.machine = machine
        self.program = program
        self.pid = pid
        self.rule = rule
        self.notes = notes
    }

    public func writeInput(_ data: Data, at offset: UInt64, closing: Bool, waiting wait: Duration) async throws
        -> UInt64
    {
        try await patiently { try await channel.writeInput(data, at: offset, closing: closing, waiting: wait) }
    }

    public func readOutput(_ stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration)
        async throws -> GuestOutputChunk
    {
        try await patiently { try await channel.readOutput(stream, at: offset, length: length, waiting: wait) }
    }

    public func wait(upTo wait: Duration) async throws -> GuestProcessState {
        try await patiently { try await channel.wait(upTo: wait) }
    }

    public func signal(_ signal: GuestSignal) async throws {
        try await channel.signal(signal)
    }

    public func release() async throws {
        try await channel.release()
    }

    public func killAfterCancel() {
        Task { await killWhenAnswered() }
    }

    // Waits out the agent's silence for the kill and the release, also in a cancelled task.
    func killWhenAnswered() async {
        await Task {
            try? await patiently { try await channel.signal(.kill) }
            try? await patiently { try await channel.release() }
        }.value
    }

    // Once the agent answers, in a task that outlives the caller, which a silent agent does not hold up.
    public func releaseWhenAnswered() async {
        Task { try? await patiently { try await channel.release() } }
    }

    func patiently<Value: Sendable>(_ request: () async throws -> Value) async throws -> Value {
        while true {
            do {
                let value = try await request()
                await notes.answered()
                return value
            } catch ServiceError.guestAgentSilent(let silence) {
                let verdict = rule.verdict(silence)
                guard verdict == .wait else {
                    throw ServiceError.guestAgentStalled(
                        machine: machine, program: program, pid: pid, silence: silence, capped: verdict == .capped)
                }
                await notes.silent(silence)
                try await Task.sleep(for: Self.pause)
            }
        }
    }
}

// Hands a follower's note each silence, and nil once when the agent answers after one.
// One note for the requests that wait at once, and then one each 30 s of the silence.
final class SilenceNotes: Sendable {
    static let every = Duration.seconds(30)

    // How long the agent had been silent at the last note; nil while it answers.
    private let noted = Mutex<Duration?>(nil)
    private let note: FollowedProcess.Note

    init(_ note: @escaping FollowedProcess.Note) {
        self.note = note
    }

    func silent(_ silence: GuestSilence) async {
        let isDue = noted.withLock { noted in
            if let last = noted, silence.agentSilentFor < last + Self.every { return false }
            noted = silence.agentSilentFor
            return true
        }
        if isDue {
            await note(silence)
        }
    }

    func answered() async {
        let wasSilent = noted.withLock { noted in
            defer { noted = nil }
            return noted != nil
        }
        if wasSilent {
            await note(nil)
        }
    }
}

extension GuestProcessChannel {
    // Sends `next()`'s data until it returns nil, then closes the input. A program that stops reading ends it.
    public func sendInput(_ next: () async throws -> Data?) async throws {
        var offset: UInt64 = 0
        while let data = try await next() {
            guard try await send(data[...], from: &offset, closing: false) else { return }
        }
        _ = try await send(Data()[...], from: &offset, closing: true)
    }

    // False when the program no longer reads its input. Each request starts where the input's taken bytes end, so one
    // whose answer was lost is sent again whole and its bytes are taken once.
    private func send(_ data: Data.SubSequence, from offset: inout UInt64, closing: Bool) async throws -> Bool {
        let start = offset
        let end = start + UInt64(data.count)
        repeat {
            let piece = data.dropFirst(Int(offset - start)).prefix(GuestProcessLimits.maximumChunk)
            let last = piece.endIndex == data.endIndex
            do {
                offset = try await writeInput(
                    Data(piece), at: offset, closing: closing && last, waiting: GuestProcessLimits.maximumWait)
            } catch ServiceError.guestInputClosed {
                return false
            }
        } while offset < end
        return true
    }

    // Hands each part of the stream to `receive` as it arrives, until the stream closes.
    public func receiveOutput(_ stream: GuestOutputStream, _ receive: (Data) async throws -> Void) async throws {
        var offset: UInt64 = 0
        while true {
            let chunk = try await readOutput(
                stream, at: offset, length: GuestProcessLimits.maximumChunk, waiting: GuestProcessLimits.maximumWait)
            if !chunk.data.isEmpty {
                try await receive(chunk.data)
            }
            offset += UInt64(chunk.data.count)
            if chunk.isEnd { return }
        }
    }

    // Runs `body`, and kills the program if the task is cancelled meanwhile: its streams then end, and `body` finishes
    // with all the program wrote.
    public func killingOnCancel<Value>(_ body: () async throws -> Value) async throws -> Value {
        try await withTaskCancellationHandler(operation: body) {
            killAfterCancel()
        }
    }

    public func waitForExit() async throws -> GuestProcessState {
        while true {
            let state = try await wait(upTo: GuestProcessLimits.maximumWait)
            if !state.isRunning { return state }
        }
    }

    // Runs a command to its end: feeds its input, keeps up to `outputLimit` bytes of each stream and drops the rest.
    // The caller releases the process.
    public func complete(input: Data?, outputLimit: Int) async throws -> GuestCommandResult {
        async let feeding: Void = feed(input)
        async let standardOutput = keep(.standardOutput, limit: outputLimit)
        async let standardError = keep(.standardError, limit: outputLimit)
        let (output, errors, _) = try await (standardOutput, standardError, feeding)
        let state = try await waitForExit()
        return GuestCommandResult(
            exitCode: state.exitCode, signal: state.signal, standardOutput: output.data,
            standardError: errors.data, standardOutputTruncated: output.truncated,
            standardErrorTruncated: errors.truncated, timedOut: state.timedOut)
    }

    private func feed(_ input: Data?) async throws {
        guard let input else { return }
        var pending: Data? = input
        try await sendInput {
            defer { pending = nil }
            return pending
        }
    }

    private func keep(_ stream: GuestOutputStream, limit: Int) async throws -> (data: Data, truncated: Bool) {
        var kept = Data()
        var truncated = false
        try await receiveOutput(stream) { data in
            let room = limit - kept.count
            kept.append(data.prefix(room))
            truncated = truncated || data.count > room
        }
        return (kept, truncated)
    }
}
