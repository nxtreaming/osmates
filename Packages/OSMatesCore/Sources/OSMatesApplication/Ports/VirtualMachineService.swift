import Foundation
import OSMatesDomain

public protocol VirtualMachineService: Sendable {
    func status() async throws -> ServiceStatus
    // Returns status `starting` until the worker reports otherwise.
    func start(_ spec: VirtualMachineSpec) async throws -> VirtualMachineStatus
    // Asks the guest to shut down; with `force`, turns the machine off at once, as a power cut (ADR-0060). An
    // ephemeral machine with a workspace takes its diff first, unless `workspace` says it is taken or discarded, and
    // the answer names where the diff goes (ADR-0082). A suspended machine is refused unless `discardingMemory`, which
    // throws its saved memory away and leaves it stopped (ADR-0064).
    func stop(_ id: VirtualMachineID, force: Bool, workspace: WorkspaceAtStop, discardingMemory: Bool) async throws
        -> String?
    // Saves a running machine's memory and devices to its bundle and turns it off; returns it suspended (ADR-0064).
    func suspendMachine(named name: String) async throws -> VirtualMachineStatus
    // The person's pause of a running machine, and its end; neither is an agent's tool (ADR-0048).
    func pause(_ id: VirtualMachineID) async throws
    func resume(_ id: VirtualMachineID) async throws
    func virtualMachines() async throws -> [VirtualMachineStatus]
    // What its bundle and snapshots take only when asked, as that walks the bundle (ADR-0124).
    func info(of machine: String, includingSpace: Bool) async throws -> MachineInfo
    // Applied to the running machine first, then recorded; a machine from a spec file changes while it runs only.
    func change(_ change: MachineSettingChange, of machine: String) async throws -> MachineInfo
    // The guest mounts its shares again, for content it keeps stale (ADR-0082).
    func remountShares(of machine: String) async throws -> ShareMount
    // The person's alone; each part goes back on by hand (ADR-0243).
    func isolate(_ machine: String, network: IsolationNetwork) async throws -> IsolationReport
    // The USB devices macOS gives OSMates as the machine sees them, and those it remembers; an attach remembers the
    // device and a detach forgets it, also while the machine is shut down (ADR-0191).
    func usbDevices(of machine: String) async throws -> USBDeviceListing
    func attachUSB(_ device: USBDeviceSelector, to machine: String) async throws -> USBDeviceChange
    func detachUSB(_ device: USBDeviceSelector, from machine: String) async throws -> USBDeviceChange

    // Displays count from 0; a machine of display ports, or a Windows machine on the engine, may have up to 4
    // (ADR-0188, ADR-0226).
    func screenshot(of id: VirtualMachineID, display: Int) async throws -> Screenshot
    func displayState(of id: VirtualMachineID, display: Int) async throws -> DisplayState
    func waitForDisplay(of id: VirtualMachineID, display: Int, until condition: DisplayCondition, timeout: Duration)
        async throws -> DisplayWait
    // A frame keeps pointer actions to its epoch (ADR-0108).
    func perform(_ actions: [InputAction], on id: VirtualMachineID, frame: FrameID?) async throws
    // The person asked for the machine's window; the worker answers once the window has their attention (ADR-0074).
    func showWindow(of id: VirtualMachineID) async throws
    // Changes a display of a running machine, or display 0 in the configuration of a stopped one; without a scale, it
    // keeps the machine's. Displays count from 0, and only display 0's size is the machine's (ADR-0226).
    func resizeDisplay(of machine: String, display: Int, width: Int, height: Int, scale: Int?) async throws
        -> DisplayResizeResult
    // A running Windows machine's apps in Mac windows of their own, or back in its window; a refusal is the state with
    // its reason (ADR-0249 point 2).
    func setSeamless(machine: String, on: Bool) async throws -> SeamlessState
    // Waits while the machine starts and its guest boots (ADR-0016).
    func guest(_ request: GuestRequest, in id: VirtualMachineID) async throws -> GuestReply
    // The agent once it answers, waiting at most `wait` and 30 s, also while the machine starts; otherwise what the
    // guest did meanwhile (ADR-0071).
    func waitForGuestAgent(of id: VirtualMachineID, upTo wait: Duration) async throws -> GuestAgentWait
    // Types the account's password from the Keychain at the login screen; it never leaves osmatesd otherwise.
    // `assumingLocked` says the screen shows the lock screen, for a guest that cannot tell.
    func signIn(_ machine: String, assumingLocked: Bool) async throws -> Verification
    func setPassword(_ password: String, of machine: String) async throws
    // The machine's key authorized for `user`, the machine's account by default, and its host keys pinned or checked,
    // for the person's ssh; `renewHostKey` replaces the pin with what the guest reports now (ADR-0056). Its addresses
    // may be none, for ssh to go through the guest agent (ADR-0084).
    func sshEndpoint(of machine: String, user: String?, renewHostKey: Bool) async throws -> SSHEndpoint
    // A running machine's stream to its guest's localhost:port through the guest agent, for ssh (ADR-0084).
    func openGuestStream(of machine: String, port: UInt16) async throws -> FileHandle
    // Removes, then adds or replaces, forwards of the Mac's 127.0.0.1 and ::1 to the guest: a running machine's worker
    // binds first, and then the change is recorded. With nothing to change it lists them (ADR-0084).
    func changeForwards(of machine: String, adding: [PortForward], removing: [PortForward.Key]) async throws
        -> [ForwardStatus]

    // What machines can be made from; a creation runs as a job (ADR-0047).
    func templates() async throws -> [MachineTemplate]
    // The newest macOS this Mac runs, from Apple.
    func latestRestoreImage() async throws -> RestoreImage
    // What each machine's bundle and snapshots take only when asked (ADR-0124).
    func library(includingSpace: Bool) async throws -> LibraryListing
    // Nil for a machine without a display, or with no picture yet.
    func thumbnail(of machine: VirtualMachineID) async throws -> MachineThumbnail?
    // What osmatesd sees of a file handed over for the template, before a creation copies it.
    func inspectInstallationFile(_ file: HandedFile, for template: String) async throws -> InstallationFileInfo
    // What the unpacker reads of a handed disk image, and the checksum file beside an image's URL that lists it
    // (ADR-0090).
    func inspectDiskImage(_ file: HandedFile) async throws -> DiskImageInfo
    func offeredChecksum(for url: URL) async throws -> URL?
    // What osmatesd's import child reads of another app's machine, before anything is recorded (ADR-0117).
    func surveyImport(_ source: HandedSource) async throws -> ImportSurvey
    // The OSMATES disc, written into a file the client opened for writing (ADR-0117).
    func writePreparationDisc(into file: FileHandle) async throws
    // The space a machine of the template with a disk of `diskSize` needs, the file handed for it included, or a
    // disk image's download by its URL and its inspection.
    func storageEstimate(
        template: String, diskSize: UInt64, file: InstallationFileInfo?, imageURL: URL?, image: DiskImageInfo?,
        volume: String?
    ) async throws -> StorageEstimate
    func cloneMachine(_ request: CloneRequest) async throws -> MachineDetails
    // A shut-down library machine becomes a template, which never starts or changes and which new machines are clones
    // of, and a template a machine again (ADR-0161).
    func makeTemplate(of machine: String) async throws -> MachineDetails
    func removeTemplate(of machine: String) async throws -> MachineDetails
    func startMachine(named name: String, options: StartOptions) async throws -> VirtualMachineStatus
    // Stop, then start with the run's window and network choice: the person's, which applies a policy that waits for
    // it; an agent stops and starts the machine instead (ADR-0086 decision 5).
    func restartMachine(named name: String) async throws -> VirtualMachineStatus
    // Deletes a machine, or a creation, which stops first.
    func deleteMachine(named name: String) async throws
    // The person's setting: every machine bundle goes into Time Machine backups, or none does (ADR-0124).
    func setMachineBackups(included: Bool) async throws

    // Memory can be included only while the machine runs, or from its suspension (ADR-0064). A name another snapshot
    // has is refused (ADR-0079), and so is a running Windows machine whose disk may stall it, unless forced (ADR-0053).
    func createSnapshot(of machine: String, named name: String?, includingMemory: Bool, force: Bool) async throws
        -> SnapshotRecord
    // The person's, as `osmates code` opens a session: an automatic snapshot, with memory as the machine's policy
    // says, whose newest `osmates code --undo` reverts to (ADR-0163).
    func snapshotCodeSession(of machine: String, agent: CodingAgent) async throws -> SnapshotRecord
    // Oldest first; what deleting each frees only when asked, as it takes a file system call per file (ADR-0079).
    func snapshots(of machine: String, includingReclaimableBytes: Bool) async throws -> [SnapshotDetails]
    // A snapshot with memory resumes the machine, with the hardware it was taken with; one without boots it again if
    // it was running. The machine's policy has its current state saved first (ADR-0079).
    func revert(_ machine: String, to snapshot: String) async throws -> RevertResult
    func deleteSnapshot(_ snapshot: String, of machine: String, force: Bool) async throws
    func editSnapshot(_ snapshot: String, of machine: String, _ edit: SnapshotEdit) async throws -> SnapshotRecord
    // The display when the snapshot was taken, a PNG; nil when none was kept.
    func snapshotScreen(_ snapshot: String, of machine: String) async throws -> Data?
    // The processors and memory the machine may have on this Mac (ADR-0079).
    func resourceLimits(of machine: String) async throws -> ResourceLimits

    func log(_ source: MachineLogSource, of machine: String, limit: Int) async throws -> String
    // Events after `sequence`, of one machine by name or id or of all, waiting up to `wait` for the first. A machine
    // osmatesd no longer lists is found by its events.
    func events(after sequence: UInt64?, of machine: String?, waiting wait: Duration) async throws
        -> [VirtualMachineEvent]

    // An agent's session takes or renews the machine's lease for 1 to 240 minutes, waiting up to `wait` for another
    // session's to end, and gives it back (ADR-0077 point 9).
    func acquireControl(of machine: String, minutes: Int?, waiting wait: Duration) async throws -> MachineLease
    func releaseControl(of machine: String) async throws
    // The person pauses, resumes or ends the agent's lease; nil once none is left.
    func control(_ change: PersonControl, of machine: String) async throws -> MachineLease?
    // Ends the agent's session on the machine and reverts it to the snapshot the session began with, after saving it
    // as its policy says (ADR-0079). A latest session snapshot other than `snapshot` is refused (ADR-0077 point 10).
    func undoAgentSession(of machine: String, expecting snapshot: SnapshotRecord.ID) async throws -> RevertResult
}

public protocol JobService: Sendable {
    // `media` is the installation file of a creation, or of a creation resumed after its copy was cut, or another
    // app's machine as its handed files (ADR-0117).
    func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus
    // Returns once the job ends or `wait` passes.
    func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus
    // Unlike a guest process's, a job's output stays readable from any offset while the job is kept.
    func jobOutput(_ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration)
        async throws -> GuestOutputChunk
    func cancelJob(_ id: JobID) async throws
    func jobs() async throws -> [JobStatus]
}

extension VirtualMachineService {
    public func createSnapshot(of machine: String, named name: String?, includingMemory: Bool) async throws
        -> SnapshotRecord
    {
        try await createSnapshot(of: machine, named: name, includingMemory: includingMemory, force: false)
    }

    public func deleteSnapshot(_ snapshot: String, of machine: String) async throws {
        try await deleteSnapshot(snapshot, of: machine, force: false)
    }

    public func resizeDisplay(of machine: String, width: Int, height: Int, scale: Int?) async throws
        -> DisplayResizeResult
    {
        try await resizeDisplay(of: machine, display: 0, width: width, height: height, scale: scale)
    }

    public func info(of machine: String) async throws -> MachineInfo {
        try await info(of: machine, includingSpace: false)
    }

    public func screenshot(of id: VirtualMachineID) async throws -> Screenshot {
        try await screenshot(of: id, display: 0)
    }

    public func displayState(of id: VirtualMachineID) async throws -> DisplayState {
        try await displayState(of: id, display: 0)
    }

    public func waitForDisplay(of id: VirtualMachineID, until condition: DisplayCondition, timeout: Duration)
        async throws -> DisplayWait
    {
        try await waitForDisplay(of: id, display: 0, until: condition, timeout: timeout)
    }

    public func library() async throws -> LibraryListing {
        try await library(includingSpace: false)
    }

    public func perform(_ actions: [InputAction], on id: VirtualMachineID) async throws {
        try await perform(actions, on: id, frame: nil)
    }

    public func stop(_ id: VirtualMachineID, force: Bool, workspace: WorkspaceAtStop) async throws -> String? {
        try await stop(id, force: force, workspace: workspace, discardingMemory: false)
    }

    public func stop(_ id: VirtualMachineID, force: Bool) async throws {
        _ = try await stop(id, force: force, workspace: .take)
    }

    public func stop(_ id: VirtualMachineID) async throws {
        try await stop(id, force: false)
    }

    public func startMachine(named name: String) async throws -> VirtualMachineStatus {
        try await startMachine(named: name, options: StartOptions())
    }

    public func storageEstimate(template: String, diskSize: UInt64, file: InstallationFileInfo?) async throws
        -> StorageEstimate
    {
        try await storageEstimate(
            template: template, diskSize: diskSize, file: file, imageURL: nil, image: nil, volume: nil)
    }
}

extension JobService {
    public func startJob(_ request: JobRequest) async throws -> JobStatus {
        try await startJob(request, media: nil)
    }
}

public struct ServiceStatus: Codable, Hashable, Sendable {
    public var processIdentifier: Int32
    public var startedAt: Date
    public var version: String
    // Its shared and host-only networks that run now (ADR-0148).
    public var runningNetworks: [NetworkSpec]
    public var host: HostCapacity
    // The build osmatesd runs; nil where nothing read it, as in tests (ADR-0093).
    public var build: AppBuild?
    // Machine bundles go into Time Machine backups; off by default (ADR-0124).
    public var backsUpMachines: Bool
    // Where the image cache is; nil for an agent, which learns no path of the Mac's (ADR-0068).
    public var imageCache: ImageCacheStatus?
    // A newer release osmatesd found; nil in a build that doesn't check (ADR-0240).
    public var update: UpdateStatus?

    public init(
        processIdentifier: Int32, startedAt: Date, version: String, runningNetworks: [NetworkSpec], host: HostCapacity,
        build: AppBuild? = nil, backsUpMachines: Bool = false, imageCache: ImageCacheStatus? = nil,
        update: UpdateStatus? = nil
    ) {
        self.processIdentifier = processIdentifier
        self.startedAt = startedAt
        self.version = version
        self.runningNetworks = runningNetworks
        self.host = host
        self.build = build
        self.backsUpMachines = backsUpMachines
        self.imageCache = imageCache
        self.update = update
    }
}
