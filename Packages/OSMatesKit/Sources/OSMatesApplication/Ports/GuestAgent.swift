import Foundation
import OSMatesDomain

// The guest is untrusted: implementations check every reply against its request.
public protocol GuestAgent: Sendable {
    // A closed connection fails every request; connect again instead.
    var isConnected: Bool { get }

    // Processes outlive the connection; the strings are the agent's ids for them.
    func startProcess(_ request: GuestProcessRequest) async throws -> String
    // Takes what fits in the agent's input buffer, waiting up to `wait` for room, and returns how many bytes it took.
    // Closing applies once every byte is taken.
    func writeInput(_ data: Data, closing: Bool, to process: String, waiting wait: Duration) async throws -> Int
    func readOutput(
        _ stream: GuestOutputStream, of process: String, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk
    func waitForProcess(_ process: String, upTo wait: Duration) async throws -> GuestProcessState
    func signalProcess(_ process: String, with signal: GuestSignal) async throws
    func releaseProcess(_ process: String) async throws

    func read(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk
    func write(_ chunk: GuestFileWrite) async throws
    func status(ofFile path: String) async throws -> GuestFileStatus
    func digest(ofFile path: String) async throws -> GuestFileDigest
    // Writes what the guest's file systems hold in memory to its disks.
    func flushDisks() async throws
    func setClock(to date: Date) async throws
    func info() async throws -> GuestInfo
    func sessionState() async throws -> GuestSessionState
    // On the clipboard of the user signed in at the guest's screen.
    func setClipboard(_ text: String) async throws
}
