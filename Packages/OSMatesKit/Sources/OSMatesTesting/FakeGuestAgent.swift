import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakeGuestAgent: GuestAgent {
    public typealias Responder = @Sendable (GuestCommand) -> GuestCommandResult

    private struct State {
        var connected = true
        var commands: [GuestCommand] = []
        var files: [String: Data] = [:]
        var clockSettings: [Date] = []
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

    public var commands: [GuestCommand] {
        state.withLock { $0.commands }
    }

    public var clockSettings: [Date] {
        state.withLock { $0.clockSettings }
    }

    public subscript(file path: String) -> Data? {
        get { state.withLock { $0.files[path] } }
        set { state.withLock { $0.files[path] = newValue } }
    }

    public func run(_ command: GuestCommand) async throws -> GuestCommandResult {
        try checkConnected()
        state.withLock { $0.commands.append(command) }
        return respond(command)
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

    public static let info = GuestInfo(
        hostname: "fake", operatingSystem: "Fake Linux", kernel: "6.12",
        addresses: [GuestAddress(interface: "enp0s1", address: "192.168.64.2")])

    public func info() async throws -> GuestInfo {
        try checkConnected()
        return Self.info
    }

    public func setClock(to date: Date) async throws {
        try checkConnected()
        state.withLock { $0.clockSettings.append(date) }
    }

    private func checkConnected() throws {
        guard isConnected else { throw ServiceError.guestAgentUnavailable("The connection is closed.") }
    }
}
