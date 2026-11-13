import Foundation
import OSMatesDomain

// The machines of a trajectory run, through the person's own requests to osmatesd (ADR-0203).
public protocol TrajectoryMachines: Sendable {
    // The source's system and configured memory, the Mac's memory and what the machines that run take of it.
    func source(named name: String) async throws -> TrajectorySource
    // osmatesd stops and deletes it once process `owner` exits, so a killed run leaves no clone.
    func clone(_ source: String, as name: String, owner: Int32) async throws
    // Until its guest agent answers; a macOS clone waits for one of the two macOS places.
    func start(_ machine: String) async throws
    // `script` on the program's standard input, as the guest's administrator, within `limit`.
    func check(_ script: Data, in machine: String, limit: Duration) async throws -> GuestProcessState
    // Turns it off and deletes it; false when there was no such machine.
    func delete(_ machine: String) async throws -> Bool
    // The machine's identifier while it is in the library.
    func identifier(of machine: String) async throws -> VirtualMachineID?
    // The recordings of a machine, also once it is deleted.
    func recordings(of machine: VirtualMachineID) async throws -> [RecordingSummary]
}

public struct TrajectorySource: Hashable, Sendable {
    public var name: String
    public var system: GuestOperatingSystem
    public var memorySize: UInt64
    public var hostMemory: UInt64
    // The configured memory of the machines that run now.
    public var inUse: UInt64

    public init(name: String, system: GuestOperatingSystem, memorySize: UInt64, hostMemory: UInt64, inUse: UInt64) {
        self.name = name
        self.system = system
        self.memorySize = memorySize
        self.hostMemory = hostMemory
        self.inUse = inUse
    }
}

// An agent's program on the Mac, its output into files, ended at its limit or a cancel, with its process group.
public protocol AgentPrograms: Sendable {
    func run(
        _ command: [String], environment: [String: String], in folder: String, output: String, errors: String,
        within limit: Duration
    ) async throws -> AgentProgramExit
}

public struct AgentProgramExit: Hashable, Sendable {
    public var exitCode: Int32?
    public var signal: Int32?
    public var timedOut: Bool

    public init(exitCode: Int32?, signal: Int32? = nil, timedOut: Bool = false) {
        self.exitCode = exitCode
        self.signal = signal
        self.timedOut = timedOut
    }
}

// Writes a recording as a trajectory entry into a new folder (ADR-0203).
public protocol TrajectoryEntryWriting: Sendable {
    func write(_ recording: RecordingID, as entry: TrajectoryEntryDraft, to folder: String) async throws
        -> TrajectoryEntry
}

// What the entry says beside its recording: its name, the task, its outcome, the agent's run and its own files.
public struct TrajectoryEntryDraft: Hashable, Sendable {
    public var id: String
    public var task: TrajectoryTask
    public var outcome: TrajectoryOutcome
    public var agent: TrajectoryAgentRun?
    // Files of the entry's folder written before it, such as the agent's output.
    public var files: [String]
    public var started: Date?
    public var ended: Date?

    public init(
        id: String, task: TrajectoryTask, outcome: TrajectoryOutcome, agent: TrajectoryAgentRun? = nil,
        files: [String] = [], started: Date? = nil, ended: Date? = nil
    ) {
        self.id = id
        self.task = task
        self.outcome = outcome
        self.agent = agent
        self.files = files
        self.started = started
        self.ended = ended
    }
}
