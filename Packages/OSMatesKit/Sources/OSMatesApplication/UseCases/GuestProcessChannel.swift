import Foundation
import OSMatesDomain

// One guest process's streams and exit, whether the agent is in this process (a worker) or a few hops away.
public protocol GuestProcessChannel: Sendable {
    func writeInput(_ data: Data, closing: Bool, waiting wait: Duration) async throws -> Int
    func readOutput(_ stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration) async throws
        -> GuestOutputChunk
    func wait(upTo wait: Duration) async throws -> GuestProcessState
    func signal(_ signal: GuestSignal) async throws
    func release() async throws
}

public struct AgentProcessChannel: GuestProcessChannel {
    public let agent: any GuestAgent
    public let process: String

    public init(agent: any GuestAgent, process: String) {
        self.agent = agent
        self.process = process
    }

    public func writeInput(_ data: Data, closing: Bool, waiting wait: Duration) async throws -> Int {
        try await agent.writeInput(data, closing: closing, to: process, waiting: wait)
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

    public func writeInput(_ data: Data, closing: Bool, waiting wait: Duration) async throws -> Int {
        try await service.writeInput(data, closing: closing, to: process, waiting: wait)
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

extension GuestProcessChannel {
    // Sends `next()`'s data until it returns nil, then closes the input. A program that stops reading ends it.
    public func sendInput(_ next: () async throws -> Data?) async throws {
        while let data = try await next() {
            guard try await send(data[...], closing: false) else { return }
        }
        _ = try await send(Data()[...], closing: true)
    }

    // False when the program no longer reads its input.
    private func send(_ data: Data.SubSequence, closing: Bool) async throws -> Bool {
        var remaining = data
        repeat {
            let piece = remaining.prefix(GuestProcessLimits.maximumChunk)
            let last = piece.count == remaining.count
            let accepted: Int
            do {
                accepted = try await writeInput(
                    Data(piece), closing: closing && last, waiting: GuestProcessLimits.maximumWait)
            } catch ServiceError.guestInputClosed {
                return false
            }
            remaining = remaining.dropFirst(accepted)
        } while !remaining.isEmpty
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
            Task { try? await signal(.kill) }
        }
    }

    public func waitForExit() async throws -> GuestProcessState {
        while true {
            let state = try await wait(upTo: GuestProcessLimits.maximumWait)
            if !state.isRunning { return state }
        }
    }

    // Runs a command to its end: feeds its input, keeps up to `outputLimit` bytes of each stream and drops the rest,
    // and releases the process whatever happens.
    public func complete(input: Data?, outputLimit: Int) async throws -> GuestCommandResult {
        do {
            async let feeding: Void = feed(input)
            async let standardOutput = keep(.standardOutput, limit: outputLimit)
            async let standardError = keep(.standardError, limit: outputLimit)
            let (output, errors, _) = try await (standardOutput, standardError, feeding)
            let state = try await waitForExit()
            try? await release()
            return GuestCommandResult(
                exitCode: state.exitCode, signal: state.signal, standardOutput: output.data,
                standardError: errors.data, standardOutputTruncated: output.truncated,
                standardErrorTruncated: errors.truncated, timedOut: state.timedOut)
        } catch {
            try? await release()
            throw error
        }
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

extension GuestAgent {
    public func run(_ command: GuestCommand) async throws -> GuestCommandResult {
        let process = try await startProcess(command.process)
        return try await AgentProcessChannel(agent: self, process: process)
            .complete(input: command.standardInput, outputLimit: command.outputLimit)
    }
}
