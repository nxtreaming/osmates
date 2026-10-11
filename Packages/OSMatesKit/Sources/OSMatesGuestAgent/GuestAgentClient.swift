import Foundation
import OSMatesApplication
import OSMatesDomain

// Protocol 2 (ADR-0032) over a channel to an agent of the app's build (ADR-0040).
public final class GuestAgentClient: GuestAgent {
    public static let protocolVersion = 2
    // A request that waits in the agent gets this much longer to answer.
    static let waitMargin = Duration.seconds(10)

    private let channel: GuestAgentChannel

    private init(channel: GuestAgentChannel) {
        self.channel = channel
    }

    // Any agent that answers hello connects; only one that identifies itself and serves this protocol gets a client.
    public static func connect(over connection: FileHandle, replyTimeout: Duration = .seconds(30)) async throws
        -> GuestAgentConnection
    {
        let channel = try GuestAgentChannel.open(over: connection, replyTimeout: replyTimeout)
        do {
            let (identity, servesVersion) = try await channel.hello(version: protocolVersion)
            let agent = identity != nil && servesVersion ? GuestAgentClient(channel: channel) : nil
            return GuestAgentConnection(identity: identity, agent: agent, updater: channel)
        } catch {
            channel.close(because: .guestAgentUnavailable("The agent did not greet the host."))
            throw error
        }
    }

    public var isConnected: Bool {
        channel.isConnected
    }

    public func startProcess(_ request: GuestProcessRequest) async throws -> String {
        let params = StartParams(
            argv: request.arguments, env: request.environment, cwd: request.workingDirectory, user: request.user,
            stdin: request.takesInput, timeoutMs: request.timeout.map(Self.milliseconds),
            desktop: request.runsOnDesktop, architecture: request.architecture?.rawValue)
        // Windows scans a program it has not seen before it starts it, which took 24 seconds on Windows 11.
        let started: Started = try await channel.call("process/start", params, timeout: .seconds(90))
        guard !started.process.isEmpty, started.process.count <= 64, started.process.allSatisfy(\.isHexDigit) else {
            throw channel.violation("The agent named a process \(started.process).")
        }
        return started.process
    }

    public func writeInput(_ data: Data, closing: Bool, to process: String, waiting wait: Duration) async throws
        -> Int
    {
        let params = InputParams(process: process, close: closing, waitMs: Self.milliseconds(wait))
        let input: Accepted = try await channel.call(
            "process/input", params, data: data, timeout: wait + Self.waitMargin)
        guard (0...data.count).contains(input.accepted) else {
            throw channel.violation("The agent took \(input.accepted) of \(data.count) bytes.")
        }
        return input.accepted
    }

    public func readOutput(
        _ stream: GuestOutputStream, of process: String, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        let params = OutputParams(
            process: process, stream: stream.rawValue, offset: offset, max: length, waitMs: Self.milliseconds(wait))
        let (output, data): (Output, Data) = try await channel.exchange(
            "process/output", params, timeout: wait + Self.waitMargin)
        guard output.offset == offset, data.count <= length else {
            throw channel.violation("The agent sent output that does not fit its request.")
        }
        return GuestOutputChunk(data: data, offset: offset, isEnd: output.end)
    }

    public func waitForProcess(_ process: String, upTo wait: Duration) async throws -> GuestProcessState {
        let state: ProcessState = try await channel.call(
            "process/wait", WaitParams(process: process, waitMs: Self.milliseconds(wait)),
            timeout: wait + Self.waitMargin)
        return GuestProcessState(
            isRunning: state.running, exitCode: state.exitCode, signal: state.signal, timedOut: state.timedOut)
    }

    public func signalProcess(_ process: String, with signal: GuestSignal) async throws {
        let _: Empty = try await channel.call("process/signal", SignalParams(process: process, signal: signal.rawValue))
    }

    public func releaseProcess(_ process: String) async throws {
        let _: Empty = try await channel.call("process/release", ProcessParams(process: process))
    }

    public func read(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk {
        let (chunk, data): (Chunk, Data) = try await channel.exchange(
            "file/read", ReadParams(path: path, offset: offset, length: length))
        // Chunks are put together by their offsets, so only the file's last one may be short.
        guard data.count == length || (chunk.eof && data.count < length) else {
            throw channel.violation("The agent sent a chunk of a file that does not fit its request.")
        }
        return GuestFileChunk(data: data, isEnd: chunk.eof)
    }

    public func write(_ chunk: GuestFileWrite) async throws {
        let params = WriteParams(
            path: chunk.path, offset: chunk.offset, truncate: chunk.truncates, mode: chunk.mode, owner: chunk.owner)
        let _: Empty = try await channel.call("file/write", params, data: chunk.data)
    }

    public func status(ofFile path: String) async throws -> GuestFileStatus {
        try await channel.call("file/stat", PathParams(path: path))
    }

    // Reading a large file through takes a while.
    public func digest(ofFile path: String) async throws -> GuestFileDigest {
        let digest: GuestFileDigest = try await channel.call(
            "file/digest", PathParams(path: path), timeout: .seconds(300))
        guard digest.sha256.count == 64, digest.sha256.allSatisfy(\.isHexDigit) else {
            throw channel.violation("The agent sent a digest that is not SHA-256.")
        }
        return digest
    }

    public func flushDisks() async throws {
        let _: Empty = try await channel.call("disk/flush", Empty(), timeout: .seconds(60))
    }

    public func setClock(to date: Date) async throws {
        let interval = date.timeIntervalSince1970
        let seconds = interval.rounded(.down)
        let params = ClockParams(
            seconds: Int64(seconds), nanoseconds: min(UInt32((interval - seconds) * 1e9), 999_999_999))
        let _: Empty = try await channel.call("clock/set", params)
    }

    public func info() async throws -> GuestInfo {
        try await channel.call("guest/info", Empty())
    }

    public func sessionState() async throws -> GuestSessionState {
        let session: Session = try await channel.call("session/state", Empty())
        return GuestSessionState(
            isGraphical: session.graphical, user: session.user, showsLoginScreen: session.loginScreen,
            isLocked: session.locked, dialogs: session.dialogs.compactMap(GuestDialog.init(rawValue:)))
    }

    public func setClipboard(_ text: String) async throws {
        let _: Empty = try await channel.call("clipboard/set", ClipboardParams(text: text), timeout: .seconds(20))
    }

    public func setDisplay(_ display: DisplaySpec) async throws -> GuestDisplayState {
        let params = DisplayParams(width: display.width, height: display.height, scale: display.scale)
        let shown: DisplayReply = try await channel.call("display/set", params, timeout: .seconds(20))
        let state = GuestDisplayState(width: shown.width, height: shown.height, dpi: shown.dpi, scale: shown.scale)
        guard state.answers(display) else {
            throw channel.violation(
                "The agent answered display/set with \(shown.width) x \(shown.height) at scale \(shown.scale) and "
                    + "\(shown.dpi) DPI.")
        }
        return state
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return max(0, seconds * 1000 + attoseconds / 1_000_000_000_000_000)
    }
}

// MARK: - Messages

private struct StartParams: Encodable {
    let argv: [String]
    let env: [String: String]
    let cwd: String?
    let user: String?
    let stdin: Bool
    let timeoutMs: Int64?
    let desktop: Bool
    let architecture: String?
}

private struct Started: Decodable {
    let process: String
}

private struct ProcessParams: Encodable {
    let process: String
}

private struct InputParams: Encodable {
    let process: String
    let close: Bool
    let waitMs: Int64
}

private struct Accepted: Decodable {
    let accepted: Int
}

private struct OutputParams: Encodable {
    let process: String
    let stream: String
    let offset: UInt64
    let max: Int
    let waitMs: Int64
}

private struct Output: Decodable {
    let offset: UInt64
    let end: Bool
}

private struct WaitParams: Encodable {
    let process: String
    let waitMs: Int64
}

private struct ProcessState: Decodable {
    let running: Bool
    let exitCode: Int32?
    let signal: Int32?
    let timedOut: Bool
}

private struct SignalParams: Encodable {
    let process: String
    let signal: String
}

private struct PathParams: Encodable {
    let path: String
}

private struct Session: Decodable {
    let graphical: Bool
    let user: String?
    let loginScreen: Bool
    let locked: Bool?
    let dialogs: [String]
}

private struct ClipboardParams: Encodable {
    let text: String
}

private struct DisplayParams: Encodable {
    let width: Int
    let height: Int
    let scale: Int
}

private struct DisplayReply: Decodable {
    let width: Int
    let height: Int
    let dpi: Int
    let scale: Int
}

private struct ReadParams: Encodable {
    let path: String
    let offset: UInt64
    let length: Int
}

private struct Chunk: Decodable {
    let eof: Bool
}

private struct WriteParams: Encodable {
    let path: String
    let offset: UInt64
    let truncate: Bool
    let mode: UInt16?
    let owner: String?
}

private struct ClockParams: Encodable {
    let seconds: Int64
    let nanoseconds: UInt32
}
