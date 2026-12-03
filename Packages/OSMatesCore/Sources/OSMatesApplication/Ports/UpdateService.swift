import Foundation
import OSMatesDomain

// An osmatesd's side of an update, which a client of any build reaches through the bootstrap (ADR-0093).
public protocol UpdateService: Sendable {
    func identity() async throws -> ServiceIdentity
    func plan() async throws -> UpdatePlan
    // The choices by item id; `application` is the path of the app that sends them; `unattended`, a finish with
    // nobody at the Mac, which the edition decides (ADR-0164).
    func drain(_ choices: [String: UpdateChoice], application: String, unattended: Bool) async throws -> UpdatePlan
    // Only from a client of osmatesd's own build.
    func bringBackStatus() async throws -> [BringBack]
}

// What osmatesd answers through the bootstrap, and hears from processes of other builds (ADR-0093).
public protocol UpdateHost: Sendable {
    func identity() async -> ServiceIdentity
    func plan() async -> UpdatePlan
    // `caller` is the build the drain's sender carries.
    func drain(_ choices: [String: UpdateChoice], application: String, caller: String) async throws -> UpdatePlan
    func bringBackStatus() async -> [BringBack]
    // A message of another build came in, which osmatesd answers with this identity before it reads the body.
    func noteOtherBuild(_ build: String) async -> ServiceIdentity
    // A worker of another build runs a library machine, which only `control` ends.
    func announce(_ worker: ForeignWorker, control: any ForeignControl) async
    // The app asked through the bootstrap, which keeps a ready osmatesd a while longer.
    func noteAppRequest() async
}

// A worker of another build announces its machine this way every 10 seconds (ADR-0093 point 14).
public struct ForeignWorker: Codable, Hashable, Sendable {
    public var machine: VirtualMachineID
    public var name: String
    public var pid: Int32
    // The worker's build and its engine revision.
    public var version: String
    public var signature: String
    public var engineRevision: String?
    public var state: VirtualMachineState
    // It runs on OSMates' engine.
    public var engine: Bool
    public var memory: UInt64
    // Why it cannot suspend now; nil when it can.
    public var refusal: String?

    public init(
        machine: VirtualMachineID, name: String, pid: Int32, version: String, signature: String,
        engineRevision: String?, state: VirtualMachineState, engine: Bool, memory: UInt64, refusal: String?
    ) {
        self.machine = machine
        self.name = name
        self.pid = pid
        self.version = version
        self.signature = signature
        self.engineRevision = engineRevision
        self.state = state
        self.engine = engine
        self.memory = memory
        self.refusal = refusal
    }

    // "0.1.0 (cccc3333)"
    public var build: String {
        AppBuild(version: version, signature: signature).description
    }
}

// osmatesd's way to end a worker of another build: `end` with its own quit, which asks nothing (ADR-0091 point 4).
public protocol ForeignControl: Sendable {
    // Returns once the worker took it; throws its refusal.
    func end(_ way: QuitWay) async throws
}

// A machine the update marked, as the new osmatesd brings it back (ADR-0093 point 10).
public struct BringBack: Codable, Hashable, Sendable {
    public enum Step: String, Codable, Hashable, Sendable {
        case waiting
        case starting
        case started
        // It runs in another process, which holds its bundle; its file stays.
        case skipped
        case failed
    }

    public var name: String
    public var step: Step
    public var detail: String?
    // It started from its disk: the memory the update saved did not load, and was discarded.
    public var fromDisk: Bool

    public init(name: String, step: Step, detail: String? = nil, fromDisk: Bool = false) {
        self.name = name
        self.step = step
        self.detail = detail
        self.fromDisk = fromDisk
    }

    public var isDone: Bool { step != .waiting && step != .starting }
}
