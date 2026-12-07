import Foundation

// Long operations run as jobs in osmatesd, so that no request waits on them and any client can follow them by id.
public struct JobID: Hashable, Sendable, Codable, LosslessStringConvertible {
    public let rawValue: String

    public init() {
        rawValue = "job-" + UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(12)
    }

    public init?(_ description: String) {
        guard description.hasPrefix("job-"), description.dropFirst(4).isASCIIHex(count: 12, allowingUppercase: false)
        else { return nil }
        rawValue = description
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let id = JobID(text) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "\(text) is not a job id."))
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum JobRequest: Codable, Hashable, Sendable {
    case createMachine(MachineRequest)
    // Runs a recorded creation again (ADR-0047).
    case resumeCreation(String)
    case cloneMachine(CloneRequest)
    // Waits for a stop under way first (ADR-0060).
    case deleteMachine(String)
    case startMachine(name: String, readiness: MachineReadiness, options: StartOptions = StartOptions())
    // Saves the running machine's memory and devices to its bundle and turns it off (ADR-0064).
    case suspend(machine: String)
    case snapshot(machine: String, name: String?, includingMemory: Bool, force: Bool = false)
    case revert(machine: String, snapshot: String)
    // The whole output stays readable while the job is kept.
    case execute(machine: String, process: GuestProcessRequest, input: Data?)
    case run(RunRequest)
    case transfer(FileTransfer)
    case clipboard(ClipboardFileTransfer)
    // Rewrites a stopped machine's disk image in fewer pieces (ADR-0053).
    case compactDisk(machine: String)
    // Grows a stopped machine's disk image; its guest grows its system volume at its next start (ADR-0088).
    case growDisk(machine: String, size: UInt64)
    // A folder of the Mac copied into a running machine as its workspace, and the workspace's diff taken (ADR-0082).
    case workspacePush(machine: String, request: WorkspaceRequest, replace: Bool)
    case workspaceDiff(machine: String, output: String?)
    // A stopped machine's disk into a file the client opened, from a clone (ADR-0147 point 8).
    case exportDisk(DiskExportRequest)
    // A stopped library machine's bundle to the library on another volume (ADR-0159).
    case moveMachine(MachineMoveRequest)
    // Lists what Software Update offers a running macOS machine and, with `install`, saves the machine and installs
    // the update `label` names or the one of its own major; never an upgrade (ADR-0133).
    case updateMacOS(machine: String, label: String?, install: Bool)
    // Saves a stopped Windows machine, then puts Debian's newest EDK2 in its firmware.fd between a BitLocker suspend
    // and resume, or without asking Windows (ADR-0172).
    case updateFirmware(machine: String, withoutAgent: Bool)
    // The image cache's images to a folder of the person's, or back to the default folder (ADR-0068).
    case moveImageCache(ImageCacheMoveRequest)
    // A template to an OCI registry, and an image from one as a new template (ADR-0186).
    case pushTemplate(ImagePushRequest)
    case pullTemplate(ImagePullRequest)

    public var kind: JobKind {
        switch self {
        case .createMachine: .createMachine
        case .resumeCreation: .resumeCreation
        case .cloneMachine: .cloneMachine
        case .deleteMachine: .deleteMachine
        case .startMachine: .startMachine
        case .suspend: .suspend
        case .snapshot: .snapshot
        case .revert: .revert
        case .execute: .execute
        case .run: .run
        case .transfer: .transfer
        case .clipboard: .clipboard
        case .compactDisk: .compactDisk
        case .growDisk: .growDisk
        case .workspacePush: .workspacePush
        case .workspaceDiff: .workspaceDiff
        case .exportDisk: .exportDisk
        case .moveMachine: .moveMachine
        case .updateMacOS: .updateMacOS
        case .updateFirmware: .updateFirmware
        case .moveImageCache: .moveImageCache
        case .pushTemplate: .pushTemplate
        case .pullTemplate: .pullTemplate
        }
    }

    // What the job does, without anything secret in the request.
    public var summary: String {
        switch self {
        // An import's name may come from its settings once they are read (ADR-0117).
        case .createMachine(let request) where MachineTemplate.isImport(request.image):
            "Import \(request.name.isEmpty ? request.installationFileName ?? "a machine" : request.name)"
        case .createMachine(let request):
            "Create \(request.name) from \(request.imageURL.map(ImageURL.shown) ?? request.installationFileName ?? request.image)"
        case .resumeCreation(let name): "Resume creating \(name)"
        case .cloneMachine(let request): "Clone \(request.source ?? AgentTemplate.spoken) as \(request.name)"
        case .deleteMachine(let name): "Delete \(name)"
        case .startMachine(let name, let readiness, let options):
            "Start \(name)\(options.leftOut) and wait until \(readiness.rawValue)"
        case .suspend(let machine): "Suspend \(machine)"
        case .snapshot(let machine, let name, let memory, _):
            "Snapshot \(machine)\(name.map { " as \($0)" } ?? "")\(memory ? " with memory" : "")"
        case .revert(let machine, let snapshot): "Revert \(machine) to \(snapshot)"
        case .execute(let machine, let process, _):
            "Run \(process.arguments.joined(separator: " ")) in \(machine)\(process.placement)"
        case .run(let request):
            "Run \(request.process.arguments.joined(separator: " ")) in a clone of \(request.source ?? AgentTemplate.spoken)"
                + request.process.placement
        case .transfer(let transfer):
            transfer.direction == .push
                ? "Copy \(transfer.paths.host) to \(transfer.machine):\(transfer.paths.guest)"
                : "Copy \(transfer.machine):\(transfer.paths.guest) to \(transfer.paths.host)"
        case .clipboard(let transfer):
            switch (transfer.direction, transfer.paths.count) {
            case (.toGuest, 1): "Put \(transfer.paths[0]) on \(transfer.machine)'s clipboard"
            case (.toGuest, let count): "Put \(count) items on \(transfer.machine)'s clipboard"
            case (.toMac, _): "Copy the files on \(transfer.machine)'s clipboard to \(transfer.paths.first ?? "")"
            }
        case .compactDisk(let machine): "Compact the disk of \(machine)"
        case .growDisk(let machine, let size): "Grow the disk of \(machine) to \(DiskGrowth.spoken(size))"
        case .workspacePush(let machine, let request, _):
            "Copy \(request.folder) into \(machine) as its workspace"
                + (request.guestPath.map { " at \($0)" } ?? "")
        case .workspaceDiff(let machine, let output):
            "Take the diff of \(machine)'s workspace" + (output.map { " to \($0)" } ?? "")
        case .exportDisk(let request):
            "Export disk \(request.disk) of \(request.machine) as \(request.format.spoken)"
        case .moveMachine(let request): "Move \(request.machine) to \(request.volume)"
        case .updateMacOS(let machine, _, false): "List the macOS updates of \(machine)"
        case .updateMacOS(let machine, let label?, true): "Save \(machine), then install \(label)"
        case .updateMacOS(let machine, nil, true): "Save \(machine), then update its macOS"
        case .updateFirmware(let machine, false): "Save \(machine), then update its firmware"
        case .updateFirmware(let machine, true): "Save \(machine), then update its firmware without asking Windows"
        case .moveImageCache(let request): "Move the image cache to \(request.folder ?? "its default folder")"
        case .pushTemplate(let request): "Push \(request.template) to \(request.reference.tagged)"
        case .pullTemplate(let request):
            "Pull \(request.reference)" + (request.name.map { " as \($0)" } ?? "")
        }
    }

    public var machine: String {
        switch self {
        case .createMachine(let request): request.name
        case .resumeCreation(let name), .deleteMachine(let name): name
        case .cloneMachine(let request): request.name
        case .startMachine(let name, _, _), .suspend(let name), .snapshot(let name, _, _, _), .revert(let name, _),
            .execute(let name, _, _):
            name
        case .run(let request): request.source ?? AgentTemplate.image
        case .transfer(let transfer): transfer.machine
        case .clipboard(let transfer): transfer.machine
        case .compactDisk(let machine), .growDisk(let machine, _): machine
        case .workspacePush(let machine, _, _), .workspaceDiff(let machine, _): machine
        case .exportDisk(let request): request.machine
        case .moveMachine(let request): request.machine
        case .updateMacOS(let machine, _, _): machine
        case .updateFirmware(let machine, _): machine
        // No machine's: no agent reads it, and no machine's events name it.
        case .moveImageCache: ""
        case .pushTemplate(let request): request.template
        case .pullTemplate(let request): request.name ?? request.reference.suggestedName ?? ""
        }
    }
}

extension GuestProcessRequest {
    fileprivate var placement: String {
        (runsOnDesktop ? " on the desktop" : "") + (architecture.map { " as \($0.rawValue)" } ?? "")
    }
}

public enum JobKind: String, Codable, Hashable, Sendable, CaseIterable {
    case createMachine = "create"
    case resumeCreation = "resume"
    case cloneMachine = "clone"
    case deleteMachine = "delete"
    case startMachine = "start"
    case suspend
    case snapshot
    case revert
    case execute = "exec"
    case run
    case transfer
    case clipboard
    case compactDisk = "compact"
    case growDisk = "grow-disk"
    case workspacePush = "workspace-push"
    case workspaceDiff = "workspace-diff"
    case exportDisk = "export-disk"
    case moveMachine = "move"
    case updateMacOS = "update-macos"
    case updateFirmware = "update-firmware"
    case moveImageCache = "move-image-cache"
    case pushTemplate = "template-push"
    case pullTemplate = "template-pull"
}

public enum MachineReadiness: String, Codable, Hashable, Sendable, CaseIterable {
    // The worker runs the machine.
    case running
    // Its guest agent answers, and the worker has checked the guest's network and clock (ADR-0078).
    case agent
}

public enum JobState: String, Codable, Hashable, Sendable, CaseIterable {
    case running, succeeded, failed, cancelled

    public var isFinal: Bool { self != .running }
}

public struct JobProgress: Codable, Hashable, Sendable {
    // From 0 to 1, when the job knows how far it is.
    public var fraction: Double?
    // The guest's words in it stay pieces apart, as a silent agent's last error (ADR-0102).
    public var message: HostText
    // A creation's step, for clients that show it their own way (ADR-0047).
    public var step: CreationStep?

    public init(fraction: Double? = nil, message: HostText, step: CreationStep? = nil) {
        self.fraction = fraction
        self.message = message
        self.step = step
    }

    // With why the creation's machine is paused, while it waits for room on the host's volume (ADR-0046).
    public init(_ step: CreationStep, pauseReason: String? = nil) {
        self.init(
            fraction: step.fraction,
            message: HostText(host: step.description + (pauseReason.map { ", paused: \($0)" } ?? "")), step: step)
    }
}

public enum JobResult: Codable, Hashable, Sendable {
    case machine(MachineDetails)
    case deleted(creation: Bool)
    case started(VirtualMachineStatus, guest: GuestInfo?, readiness: GuestReadiness?)
    // The status carries the suspension.
    case suspended(VirtualMachineStatus)
    case snapshot(SnapshotRecord)
    case reverted(RevertResult)
    case process(GuestProcessState)
    case run(RunResult)
    case transfer(TransferResult)
    case clipboard(ClipboardFileCopy)
    case compaction(DiskCompaction)
    case diskGrowth(DiskGrowthResult)
    case workspace(WorkspaceRecord)
    case workspaceDiff(WorkspaceDiffResult)
    case exported(DiskExportResult)
    case moved(MachineMoveResult)
    case macOSUpdate(MacOSUpdateResult)
    case firmwareUpdate(FirmwareUpdateResult)
    case imageCacheMoved(ImageCacheMoveResult)
    case pushed(ImagePushResult)
    case pulled(ImagePullResult)

    // Each value under a label, never Swift's positional `_0` (ADR-0169).
    enum MachineCodingKeys: String, CodingKey { case _0 = "configuration" }
    enum StartedCodingKeys: String, CodingKey {
        case _0 = "status"
        case guest, readiness
    }
    enum SuspendedCodingKeys: String, CodingKey { case _0 = "status" }
    enum SnapshotCodingKeys: String, CodingKey { case _0 = "record" }
    enum RevertedCodingKeys: String, CodingKey { case _0 = "result" }
    enum ProcessCodingKeys: String, CodingKey { case _0 = "state" }
    enum RunCodingKeys: String, CodingKey { case _0 = "result" }
    enum TransferCodingKeys: String, CodingKey { case _0 = "result" }
    enum ClipboardCodingKeys: String, CodingKey { case _0 = "copy" }
    enum CompactionCodingKeys: String, CodingKey { case _0 = "result" }
    enum DiskGrowthCodingKeys: String, CodingKey { case _0 = "result" }
    enum WorkspaceCodingKeys: String, CodingKey { case _0 = "record" }
    enum WorkspaceDiffCodingKeys: String, CodingKey { case _0 = "result" }
    enum ExportedCodingKeys: String, CodingKey { case _0 = "result" }
    enum MovedCodingKeys: String, CodingKey { case _0 = "result" }
    enum MacOSUpdateCodingKeys: String, CodingKey { case _0 = "result" }
    enum FirmwareUpdateCodingKeys: String, CodingKey { case _0 = "result" }
    enum ImageCacheMovedCodingKeys: String, CodingKey { case _0 = "result" }
    enum PushedCodingKeys: String, CodingKey { case _0 = "result" }
    enum PulledCodingKeys: String, CodingKey { case _0 = "result" }
}

// A revert, with the snapshot taken of the machine before it, or why there is none or why it holds the disks only
// (ADR-0079).
public struct RevertResult: Codable, Hashable, Sendable {
    public var status: VirtualMachineStatus
    public var savedBefore: SnapshotRecord?
    public var notSavedBecause: String?

    public init(status: VirtualMachineStatus, savedBefore: SnapshotRecord? = nil, notSavedBecause: String? = nil) {
        self.status = status
        self.savedBefore = savedBefore
        self.notSavedBecause = notSavedBecause
    }
}

// What clients see of a job. It never holds the request itself, which can carry a password.
public struct JobStatus: Codable, Hashable, Sendable, Identifiable {
    public var id: JobID
    public var kind: JobKind
    public var summary: String
    public var machine: String
    public var state: JobState
    public var progress: JobProgress?
    public var result: JobResult?
    public var failure: ServiceFailure?
    // Bytes the job has written to each of its streams.
    public var output: [GuestOutputStream: UInt64]
    // A throwaway run's steps so far, in order; nil for other jobs (ADR-0185).
    public var steps: [JobStep]?
    // A creation's steps so far, in order, with a step that only moves its fraction kept once at its newest, so that a
    // follower that reads once a second still sees each; nil for other jobs.
    public var creationSteps: [CreationStep]?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: JobID, kind: JobKind, summary: String, machine: String, state: JobState = .running,
        progress: JobProgress? = nil, result: JobResult? = nil, failure: ServiceFailure? = nil,
        output: [GuestOutputStream: UInt64] = [:], steps: [JobStep]? = nil, creationSteps: [CreationStep]? = nil,
        createdAt: Date = .now, updatedAt: Date = .now
    ) {
        self.id = id
        self.kind = kind
        self.summary = summary
        self.machine = machine
        self.state = state
        self.progress = progress
        self.result = result
        self.failure = failure
        self.output = output
        self.steps = steps
        self.creationSteps = creationSteps
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

extension JobStatus {
    public static let creationStepLimit = 64

    // A step of another kind follows the last; one of the same kind, such as a newer fraction, takes its place.
    public mutating func note(_ step: CreationStep) {
        var steps = creationSteps ?? []
        if let last = steps.indices.last, steps[last].encodedCase == step.encodedCase {
            steps[last] = step
        } else {
            steps.append(step)
        }
        creationSteps = Array(steps.suffix(Self.creationStepLimit))
    }
}

// What a follower of a job shows at each read: each creation step it has not shown or whose value moved on, then the
// progress, never the same twice in a row.
public struct JobProgressFollower: Sendable {
    private var steps: [JobProgress] = []
    private var last: JobProgress?

    public init() {}

    public mutating func news(in status: JobStatus) -> [JobProgress] {
        var news: [JobProgress] = []
        for (index, step) in (status.creationSteps ?? []).map({ JobProgress($0) }).enumerated() {
            if index < steps.count {
                guard steps[index] != step else { continue }
                steps[index] = step
            } else {
                steps.append(step)
            }
            news.append(step)
        }
        news += status.progress.map { [$0] } ?? []
        var shown: [JobProgress] = []
        for progress in news where progress != last {
            shown.append(progress)
            last = progress
        }
        return shown
    }
}

// What a throwaway run does, in the order it does it; a step it has nothing for is left out (ADR-0185).
public enum RunStep: String, Codable, Hashable, Sendable, CaseIterable {
    case clone, start, signIn, workspace, copyIn, program, copyOut, diff, delete

    // As a report names it.
    public var title: String {
        switch self {
        case .clone: "clone"
        case .start: "start"
        case .signIn: "sign in"
        case .workspace: "workspace"
        case .copyIn: "copy in"
        case .program: "program"
        case .copyOut: "copy out"
        case .diff: "diff"
        case .delete: "delete"
        }
    }

    // The steps a run of `request` takes when nothing fails; a sign-in only when the clone shows its login screen.
    public static func planned(for request: RunRequest) -> [RunStep] {
        allCases.filter { step in
            switch step {
            case .clone, .start, .program, .delete: true
            case .signIn: false
            case .workspace, .diff: request.workspace != nil
            case .copyIn: !request.copiesIn.isEmpty
            case .copyOut: !request.copiesOut.isEmpty
            }
        }
    }
}

// A step of a job: when it began and when the next one or the job's end took over.
public struct JobStep: Codable, Hashable, Sendable {
    public var step: RunStep
    public var started: Date
    public var ended: Date?
    // What went wrong in a step the job went on after, such as a clone it could not delete.
    public var problem: String?

    public init(_ step: RunStep, started: Date, ended: Date? = nil, problem: String? = nil) {
        self.step = step
        self.started = started
        self.ended = ended
        self.problem = problem
    }
}

// A failed job's error as its explanation, whose guest's words stay pieces apart (ADR-0102): the error itself belongs
// to the application layer (ADR-0104).
public struct ServiceFailure: Error, Codable, Hashable, Sendable, CustomStringConvertible, HostTextConvertible {
    public var explanation: Explanation

    public init(explanation: Explanation) {
        self.explanation = explanation
    }

    public var text: HostText { explanation.text }

    public var description: String { explanation.description }

    // The explanation itself, so the API's JSON gives a job's failure as its error object.
    public init(from decoder: any Decoder) throws {
        explanation = try decoder.singleValueContainer().decode(Explanation.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(explanation)
    }
}

// Clones a machine for one command: copies files in, runs it, copies files out, and deletes the clone whatever
// happens, once the person no longer has it (ADR-0085). A workspace goes in before the copies and its diff comes out
// after them (ADR-0082).
public struct RunRequest: Codable, Hashable, Sendable {
    // Nil clones the template for agents, which the run makes first when there is none (ADR-0162).
    public var source: String?
    public var snapshot: String?
    public var process: GuestProcessRequest
    public var copiesIn: [FileCopy]
    public var copiesOut: [FileCopy]
    public var workspace: WorkspaceRequest?
    // Where the workspace's patch goes; nil puts it in OSMates' folder of diffs.
    public var diffOutput: String?
    // A macOS clone waits for one of the two macOS machines that run to stop (ADR-0104).
    public var queue: Bool

    public init(
        source: String?, snapshot: String? = nil, process: GuestProcessRequest, copiesIn: [FileCopy] = [],
        copiesOut: [FileCopy] = [], workspace: WorkspaceRequest? = nil, diffOutput: String? = nil, queue: Bool = false
    ) {
        self.source = source
        self.snapshot = snapshot
        self.process = process
        self.copiesIn = copiesIn
        self.copiesOut = copiesOut
        self.workspace = workspace
        self.diffOutput = diffOutput
        self.queue = queue
    }
}

// A host path and a guest path; which is which follows from the direction.
public struct FileCopy: Codable, Hashable, Sendable {
    public var host: String
    public var guest: String

    public init(host: String, guest: String) {
        self.host = host
        self.guest = guest
    }
}

public struct RunResult: Codable, Hashable, Sendable {
    public var clone: String
    // The clone's identifier, by which its egress log is read once it is gone (ADR-0086).
    public var machine: VirtualMachineID
    public var exit: GuestProcessState
    public var copiedOut: [TransferResult]
    // The clone's network and clock when the command started; the run goes on whatever they are (ADR-0078).
    public var readiness: GuestReadiness?
    public var workspace: WorkspaceDiffResult?

    public init(
        clone: String, machine: VirtualMachineID, exit: GuestProcessState, copiedOut: [TransferResult],
        readiness: GuestReadiness? = nil, workspace: WorkspaceDiffResult? = nil
    ) {
        self.clone = clone
        self.machine = machine
        self.exit = exit
        self.copiedOut = copiedOut
        self.readiness = readiness
        self.workspace = workspace
    }
}

// Copies a file or a folder between the host and a running machine.
public struct FileTransfer: Codable, Hashable, Sendable {
    public enum Direction: String, Codable, Hashable, Sendable {
        case push, pull
    }

    public var machine: String
    public var direction: Direction
    public var paths: FileCopy
    // The guest account that owns what a push creates in Linux and macOS.
    public var owner: String?

    public init(machine: String, direction: Direction, paths: FileCopy, owner: String? = nil) {
        self.machine = machine
        self.direction = direction
        self.paths = paths
        self.owner = owner
    }
}

public struct ClipboardFileTransfer: Codable, Hashable, Sendable {
    public var machine: String
    public var direction: ClipboardDirection
    // To the guest: the Mac's files and folders. To the Mac: the folder they go in.
    public var paths: [String]

    public init(machine: String, direction: ClipboardDirection, paths: [String]) {
        self.machine = machine
        self.direction = direction
        self.paths = paths
    }
}

// Where files copied across the clipboard are, on the side they went to.
public struct ClipboardFileCopy: Codable, Hashable, Sendable {
    public var paths: [String]
    public var bytes: UInt64

    public init(paths: [String], bytes: UInt64) {
        self.paths = paths
        self.bytes = bytes
    }
}

public struct TransferResult: Codable, Hashable, Sendable {
    // Where the copy is, on the side it went to.
    public var destination: String
    public var bytes: UInt64
    public var files: Int
    public var verification: Verification
    // The file's SHA-256 both ends had; nil for a folder.
    public var sha256: String?

    public init(
        destination: String, bytes: UInt64, files: Int, verification: Verification, sha256: String? = nil
    ) {
        self.destination = destination
        self.bytes = bytes
        self.files = files
        self.verification = verification
        self.sha256 = sha256
    }
}

// Whether an operation is known to have had its effect, and how.
public struct Verification: Codable, Hashable, Sendable, CustomStringConvertible {
    public enum Status: String, Codable, Hashable, Sendable, CaseIterable {
        case verified, unverified, failed
    }

    public var status: Status
    public var evidence: String

    public init(_ status: Status, _ evidence: String) {
        self.status = status
        self.evidence = evidence
    }

    public var description: String {
        "\(status.rawValue.capitalized): \(evidence)"
    }
}

extension StartOptions {
    fileprivate var leftOut: String {
        let parts = [
            opensWindow ? nil : "its window", withoutNetwork ? "its network" : nil,
            basicDisplay ? "its virtio GPU" : nil,
        ].compactMap(\.self)
        let drivers = installsDrivers ? ", installing Windows drivers," : ""
        let recovery = inRecovery ? " in macOS Recovery" : ""
        return recovery + drivers + (parts.isEmpty ? "" : " without " + parts.joined(separator: " and "))
    }
}

extension JobResult: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case machine, deleted, started, suspended, snapshot, reverted, process, run, transfer, clipboard, compaction
        case diskGrowth, workspace, workspaceDiff, exported, moved, macOSUpdate, firmwareUpdate, imageCacheMoved
        case pushed, pulled
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .machine: .machine
        case .deleted: .deleted
        case .started: .started
        case .suspended: .suspended
        case .snapshot: .snapshot
        case .reverted: .reverted
        case .process: .process
        case .run: .run
        case .transfer: .transfer
        case .clipboard: .clipboard
        case .compaction: .compaction
        case .diskGrowth: .diskGrowth
        case .workspace: .workspace
        case .workspaceDiff: .workspaceDiff
        case .exported: .exported
        case .moved: .moved
        case .macOSUpdate: .macOSUpdate
        case .firmwareUpdate: .firmwareUpdate
        case .imageCacheMoved: .imageCacheMoved
        case .pushed: .pushed
        case .pulled: .pulled
        }
    }
}
