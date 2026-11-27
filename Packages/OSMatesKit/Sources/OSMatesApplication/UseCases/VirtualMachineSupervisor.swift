import Foundation
import OSMatesDomain

public actor VirtualMachineSupervisor {
    private struct Record {
        var spec: VirtualMachineSpec
        var status: VirtualMachineStatus
        // A new record is a new run, which an answer that waited across a stop and a start is checked against.
        let run = UUID()
        var sharedNetwork: NetworkLease?
        var control: (any MachineControl)?
        // Its owner exited before its worker checked in.
        var isOrphaned = false
        var stoppedAt: ContinuousClock.Instant?
        // A forced stop asked its worker to power the machine off (ADR-0060).
        var poweringOff = false
        // The worker osmatesd launched, which a worker that exits before it checks in is known by.
        var launched: Int32?
        // The bundle's lock its worker holds (ADR-0093 point 14).
        var lock: URL?
        // Once a creation starts to end, no check-in or rejoin takes the record (ADR-0063).
        var installation: MachineAssignment.Installation?
        var isEnding = false
        // Set on any stopping state; only an unmarked stop ends an installation (ADR-0072).
        var stopRequested = false
        var opensWindow = true
        var launchedAt = SuspendingClock.now
        // How long the guest was held, paused or for a snapshot of the running machine, which deadlines on its worker
        // leave out (ADR-0071), on the suspending clock as withDeadline counts (ADR-0109).
        var heldTotal = Duration.zero
        var heldSince: SuspendingClock.Instant?
        var isSnapshotting = false

        func heldTime(at now: SuspendingClock.Instant) -> Duration {
            heldTotal + (heldSince.map { now - $0 } ?? .zero)
        }

        mutating func noteHold(at now: SuspendingClock.Instant) {
            let isHeld = status.state == .paused || isSnapshotting
            if isHeld, heldSince == nil {
                heldSince = now
            } else if !isHeld, let since = heldSince {
                heldTotal += now - since
                heldSince = nil
            }
        }
        // A worker that said it ends with its report, as with a machine still starting that it could not stop; the
        // next start waits for it (ADR-0078).
        var endingWorker: Int32?
        // Why the run started otherwise than asked, which its first report of running says (ADR-0079).
        var startNote: String?
        // The snapshot its start took first, which that report says before the note (ADR-0094).
        var savedFirst: String?
        // What an update marked the machine for when this run started, which decides what memory that does not load
        // becomes (ADR-0093 point 10).
        var afterUpdate: AfterUpdate?
        // Its agent answered in this run (ADR-0093 point 13).
        var agentAnswered = false
        // An agent sandbox's screen settings its guest took in this run: "" the machine's, else an account's.
        var keptScreens: Set<String> = []
        // The machine's took effect only at Windows' next start, which the next try waits for.
        var screenWaitsForRestart = false
        // The account the agent last said is at the screen, until a login screen shows or the guest restarts.
        var signedIn: String?
        // Why its start failed, as osmatesd worded the worker's report, which an installation fails with (ADR-0104).
        var startError: ServiceError?
        // The framework refused the installation or set-up boot the line handed a place to, which waits again.
        var waitsForPlace = false
        // Windows shows its basic display after a fall back the worker recorded in this boot (ADR-0114).
        var displayFellBack = false
        // Nil while a change or a settling may have reached the worker unanswered (ADR-0086 decision 13).
        var egressRevision: Int? = 0
        // The Mac's answer when a run with Rosetta started, and the guest's answer since (ADR-0134).
        var rosettaAtStart: RosettaAvailability?
        var rosettaGuest: RosettaGuest?
        // The guest programs a caller on the Mac follows in this run (ADR-0131 point 10).
        var followedPrograms: Set<String> = []

        // The pid it reported, or the one osmatesd launched.
        func isWorker(_ worker: Int32) -> Bool {
            status.workerProcessIdentifier == worker || launched == worker
        }
    }

    // A creation this supervisor works on, by its job's task or by watching a worker that installs (ADR-0047).
    private struct ActiveCreation {
        var record: MachineCreation
        var step: CreationStep
        var job: JobID?
        var task: Task<MachineConfiguration, any Error>?
        // Its job's, which hears each step and pause as it comes.
        var progress: CreationProgress?
        var published: JobProgress?
    }

    // A library machine in a worker of another build, as its announcements say (ADR-0093 point 14).
    private struct ForeignMachine {
        var worker: ForeignWorker
        var control: any ForeignControl
        var seen: ContinuousClock.Instant
    }

    private struct Thumbnail {
        var thumbnail: MachineThumbnail
        var taken: ContinuousClock.Instant
        var saved: ContinuousClock.Instant?
    }

    public struct Timing: Sendable {
        // How long the firmware has to start Windows Setup.
        public var setupBootTimeout: Duration
        // How long the login screen gets to settle before each key, how still it has to stand, and how long the guest
        // gets to sign in after the password.
        public var signInSettle: Duration
        public var signInQuiet: Duration
        public var signInVerification: Duration
        // How long a restarted daemon waits for workers to rejoin before it deletes ephemeral machines without one,
        // and calls an installation without its worker interrupted.
        public var rejoinGrace: Duration
        // How long a thumbnail is served again, and how often one is written into the bundle.
        public var thumbnailReuse: Duration
        public var thumbnailSaving: Duration
        // How long the picture of a machine it stops may take.
        public var finalThumbnail: Duration
        // How long an installation may run, leaving out the time its machine is paused and the Mac sleeps (ADR-0046).
        public var installTimeout: Duration
        // The worker's 15 minutes to the shutdown, and the stop, with room to spare, counted as installTimeout.
        public var setUpTimeout: Duration
        // A desktop's set-up boot, counted as installTimeout: about 4 minutes when measured, the rest for slow mirrors
        // (ADR-0136).
        public var desktopSetUpTimeout: Duration
        // How long a desktop's guest has after `installed` to turn itself off, counted as installTimeout; then its
        // worker turns it off.
        public var desktopStopGrace: Duration
        // An installer's boot: about a minute when measured, from its ISO with no downloads (ADR-0156).
        public var installerSetUpTimeout: Duration
        // A template's set-up boot, cloud-init's first boot with no downloads, counted as installTimeout (ADR-0162).
        public var templateSetUpTimeout: Duration
        // The Xcode boot's wait for the agent, Xcode's share and the account's login, how often it looks, and its
        // wait for macOS to shut down once its steps ended; each step has its own limit (ADR-0179).
        public var xcodeBootWait: Duration
        public var xcodePoll: Duration
        public var xcodeStopWait: Duration
        // A deleted machine's or a creation's worker gets this from the stop to exit (ADR-0063).
        public var workerExit: Duration
        // How long a worker gets to turn its machine off, and a force-quit one to exit before it is killed (ADR-0060,
        // ADR-0063).
        public var powerOffTimeout: Duration
        public var forceQuitTimeout: Duration
        // ADR-0049's old bound plus a margin, past which a stop that discards the disk is forced (ADR-0060).
        public var stopTimeout: Duration
        // How long a machine forced off for a revert, or past stopTimeout, gets to end (ADR-0064 point 20).
        public var turnOffWait: Duration
        // How long ssh's request waits for the guest's agent and an IPv4 address, and the guest for its host keys
        // (ADR-0056).
        public var sshAddressWait: Duration
        public var sshAccess: SSHAccess.Timing
        // How long the record of a machine outside the library stays after the machine ends, as a job does (ADR-0005,
        // ADR-0031).
        public var recordRetention: Duration
        // How long osmatesd waits for a worker's screenshot or thumbnail, the display's state or another quick
        // answer; input and guest requests have bounds of their own (ADR-0071).
        public var screenshotAnswer: Duration
        public var quickAnswer: Duration
        // Reading a worker's log scans the Mac's whole unified log, which took 16 to 35 s on a 2.5 GB one.
        public var logAnswer: Duration
        // Scales the bounds of input and guest requests, which the domain gives, for tests.
        public var answerScale: Double
        // A sign-in while macOS draws nothing of the window: the waits before Control and between it and the password.
        public var signInUndrawnBefore: Duration
        public var signInUndrawnAfter: Duration
        // A Windows sign-in's wait for the password box to have the keyboard, and one round of it (ADR-0145).
        public var signInFocus: Duration
        public var signInFocusRound: Duration
        // How long a start waits for the worker of the last run that said it ends (ADR-0078).
        public var endingWorkerWait: Duration
        // How long the agent of an ephemeral machine with a workspace has to answer before its stop keeps it, and
        // how long the diff at its stop may take (ADR-0082).
        public var workspaceAgentWait: Duration
        public var workspaceDiffAtStop: Duration
        // How long a Linux machine whose agent never answered runs before it is told how to install the agent: a
        // start's timeout (ADR-0090).
        public var agentHintDelay: Duration
        // How often a Windows creation reads its first logon's record once the agent answers (ADR-0072).
        public var firstLogonRead: Duration
        // The time leases expire at, and the clock the lease watch sleeps on between sweeps, which tests replace.
        var leaseTime: @Sendable () -> Date = { .now }
        var leaseWatchClock: any Clock<Duration> = ContinuousClock()
        // The clock the start line's check sleeps on, which tests replace.
        var queueWatchClock: any Clock<Duration> = ContinuousClock()
        // The clock a request's wait for a machine that is starting counts on, which tests move.
        var startClock: any Clock<Duration> = SuspendingClock()
        // The clock a worker's answer and a forced stop's power-off count their bounds on, which tests move.
        var answerClock: any Clock<Duration> = SuspendingClock()

        public init(
            setupBootTimeout: Duration = .seconds(60), signInSettle: Duration = .seconds(10),
            signInQuiet: Duration = .milliseconds(300),
            signInVerification: Duration = .seconds(20), rejoinGrace: Duration = VirtualMachineSupervisor.rejoinGrace,
            thumbnailReuse: Duration = .seconds(2), thumbnailSaving: Duration = .seconds(30),
            finalThumbnail: Duration = .seconds(2), installTimeout: Duration = .seconds(2 * 60 * 60),
            setUpTimeout: Duration = .seconds(30 * 60), desktopSetUpTimeout: Duration = .seconds(60 * 60),
            desktopStopGrace: Duration = .seconds(2 * 60),
            installerSetUpTimeout: Duration = .seconds(20 * 60), templateSetUpTimeout: Duration = .seconds(10 * 60),
            xcodeBootWait: Duration = .seconds(10 * 60), xcodePoll: Duration = .seconds(2),
            xcodeStopWait: Duration = .seconds(5 * 60),
            workerExit: Duration = .seconds(10),
            powerOffTimeout: Duration = .seconds(5),
            forceQuitTimeout: Duration = VirtualMachineRunner.longestTermination + .seconds(5),
            stopTimeout: Duration = VirtualMachineRunner.longestShutDown + .seconds(15),
            turnOffWait: Duration = .seconds(10),
            sshAddressWait: Duration = .seconds(30), sshAccess: SSHAccess.Timing = SSHAccess.Timing(),
            recordRetention: Duration = .seconds(60 * 60),
            screenshotAnswer: Duration = .seconds(30), quickAnswer: Duration = .seconds(10),
            logAnswer: Duration = .seconds(5 * 60), answerScale: Double = 1,
            signInUndrawnBefore: Duration = .seconds(1), signInUndrawnAfter: Duration = .seconds(3),
            signInFocus: Duration = .seconds(60), signInFocusRound: Duration = .seconds(3),
            endingWorkerWait: Duration = .seconds(5), workspaceAgentWait: Duration = .seconds(10),
            workspaceDiffAtStop: Duration = .seconds(30 * 60), agentHintDelay: Duration = .seconds(180),
            firstLogonRead: Duration = .seconds(5)
        ) {
            self.agentHintDelay = agentHintDelay
            self.firstLogonRead = firstLogonRead
            self.workspaceAgentWait = workspaceAgentWait
            self.workspaceDiffAtStop = workspaceDiffAtStop
            self.sshAddressWait = sshAddressWait
            self.sshAccess = sshAccess
            self.screenshotAnswer = screenshotAnswer
            self.quickAnswer = quickAnswer
            self.logAnswer = logAnswer
            self.answerScale = answerScale
            self.signInUndrawnBefore = signInUndrawnBefore
            self.signInUndrawnAfter = signInUndrawnAfter
            self.signInFocus = signInFocus
            self.signInFocusRound = signInFocusRound
            self.recordRetention = recordRetention
            self.endingWorkerWait = endingWorkerWait
            self.setupBootTimeout = setupBootTimeout
            self.signInSettle = signInSettle
            self.signInQuiet = signInQuiet
            self.signInVerification = signInVerification
            self.rejoinGrace = rejoinGrace
            self.thumbnailReuse = thumbnailReuse
            self.thumbnailSaving = thumbnailSaving
            self.finalThumbnail = finalThumbnail
            self.installTimeout = installTimeout
            self.setUpTimeout = setUpTimeout
            self.desktopSetUpTimeout = desktopSetUpTimeout
            self.desktopStopGrace = desktopStopGrace
            self.installerSetUpTimeout = installerSetUpTimeout
            self.templateSetUpTimeout = templateSetUpTimeout
            self.xcodeBootWait = xcodeBootWait
            self.xcodePoll = xcodePoll
            self.xcodeStopWait = xcodeStopWait
            self.workerExit = workerExit
            self.powerOffTimeout = powerOffTimeout
            self.forceQuitTimeout = forceQuitTimeout
            self.stopTimeout = stopTimeout
            self.turnOffWait = turnOffWait
        }
    }

    private let networks: any NetworkProvider
    // The library's networks with fixed addresses; nil leaves machines without them (ADR-0148 point 8, amended).
    private let networkRecords: (any NetworkRecordStore)?
    private let launcher: any WorkerLauncher
    let library: MachineLibrary
    // The person's credentials, which grants name; nil leaves machines without them (ADR-0160).
    let credentials: CredentialLibrary?
    // The credential listeners of running machines, which `serveCredentials(with:)` sets.
    var broker: CredentialBroker?
    private var brokerNotices: Task<Void, Never>?
    // The environment a program's first start went with, which a start sent again carries too (ADR-0160 point 4).
    var credentialEnvironments: [GuestProcessID: [String: String]] = [:]
    // The Mac's firewall and route, which a network problem names (ADR-0078).
    private let hostNetwork: any HostNetwork
    private let processes: any ProcessMonitor
    // Grants and questions of agents' sessions, which End Session, Undo and deletions change (ADR-0077).
    private let access: AgentAccess?
    // What a workspace's push and diff need of the Mac; nil leaves machines without workspaces (ADR-0082).
    private let workspaceTools: WorkspaceSync.Tools?
    // The suspension places of machines from spec files, which a stop that discards the memory empties (ADR-0064).
    private let suspensions: (any SuspensionStore)?
    private let identity: (processIdentifier: Int32, version: String, startedAt: Date)
    // The build osmatesd runs, and what an update lets it do (ADR-0093).
    private let build: AppBuild?
    private let gate: UpdateGate
    // Lifecycle, leases, workspaces, the guest's network and osmatesd's own snapshots go to the trail (ADR-0098).
    private let audit: (any AuditRecorder)?
    // Set after both exist: the recorder reads machines through the supervisor (ADR-0101).
    private var recording: (any SessionRecording)?
    // Set after both exist, as the recorder is: they read machines through the supervisor (ADR-0110, ADR-0158).
    private var sinks: [any MachineEventSink] = []
    // Machines whose macOS Update macOS… installs, which the watchdog leaves alone through the restart (ADR-0133).
    private var updatingMacOS: Set<VirtualMachineID> = []
    // Which writable shares hold a repository, which `info` names (ADR-0168).
    private var shareWatch: ShareWatch?
    let timing: Timing
    private var records: [VirtualMachineID: Record] = [:]
    private var events: [VirtualMachineEvent] = []
    private var lastSequence: UInt64 = 0
    // What goes one at a time for a machine, with what waits its turn: its setting changes and starts, so that a start
    // reads the hardware a change recorded, and the edits of its snapshots' manifests.
    private var turns: [Turn: [CheckedContinuation<Void, Never>]] = [:]
    private var activeCreations: [VirtualMachineID: ActiveCreation] = [:]
    // Why recorded creations that nothing works on stopped.
    private var interruptions: [VirtualMachineID: CreationInterruption] = [:]
    // Installations a previous daemon left, whose workers may still rejoin.
    private var pendingInstalls: Set<VirtualMachineID> = []
    // A desktop set-up's or a Linux installer's reading of its console (ADR-0136).
    private var desktopReads: [VirtualMachineID: DesktopRead] = [:]
    // The template for agents' set-up's reading of its console (ADR-0162).
    private var sealReads: [VirtualMachineID: ConsoleReading<TemplateSealReport>] = [:]
    // Installations whose installed system's agent runs the end of their first boot now (ADR-0173).
    private var endingFirstBoots: Set<VirtualMachineID> = []
    // Windows creations whose agent answered, by their reads' run, and the first logon's failed step once their record
    // names one (ADR-0072).
    private var firstLogonReads: [VirtualMachineID: UUID] = [:]
    private var failedFirstLogons: [VirtualMachineID: WindowsFirstLogonStep] = [:]
    // Creations a resume has claimed, with its job, until their task runs.
    private var claimedResumes: [VirtualMachineID: JobID?] = [:]
    private var thumbnails: [VirtualMachineID: Thumbnail] = [:]
    private var reporters: [VirtualMachineID: AsyncStream<CreationStep>.Continuation] = [:]
    // What applies each creation's reported steps, in their order.
    private var stepFollowers: [VirtualMachineID: Task<Void, Never>] = [:]
    // The layout of each library machine's disk image, counted off the request path, and the count under way
    // (ADR-0053).
    private var layouts: [VirtualMachineID: DiskLayout] = [:]
    private var layoutCounts: [VirtualMachineID: UUID] = [:]
    // Machines whose disk a job compacts or grows, with the job, machines being reverted, and machines a delete holds
    // until it trashes them: each refuses the others' work.
    private var compacting: [VirtualMachineID: JobID] = [:]
    private var growing: [VirtualMachineID: JobID] = [:]
    // Machines a job moves to another volume (ADR-0159).
    private var moving: [VirtualMachineID: JobID] = [:]
    // Machines whose firmware a job updates, from its refusals to its last stop (ADR-0172).
    var updatingFirmware: [VirtualMachineID: JobID] = [:]
    // Each running machine's views, counted from the open's start (ADR-0174 point 1).
    private var remoteViews: [VirtualMachineID: [UUID: RemoteViewSlot]] = [:]
    private var viewersSequence: UInt64 = 0
    // The job that moves the image cache, and the creations named before their task runs, which refuse each other
    // (ADR-0068).
    private var imageCacheMove: JobID?
    private var creationsStarting: [UUID: String] = [:]
    private var reverting: Set<VirtualMachineID> = []
    private var deleting: Set<VirtualMachineID> = []
    // Machines that become templates now, which neither revert nor compact meanwhile (ADR-0161).
    private var templating: Set<VirtualMachineID> = []
    // Reverts that restore memory of a run that recorded the Mac's microphone, which no lease waits out (ADR-0144).
    private var recordingRestores: Set<VirtualMachineID> = []
    // Creations whose install worker osmatesd ends, which no worker can rejoin meanwhile (ADR-0063).
    private var endingInstalls: Set<VirtualMachineID> = []
    // By machine, the bounds of the input calls forwarded to its worker and not answered yet, and those past their
    // deadline, while which later input is answered at once (ADR-0071).
    private var inputAhead: [VirtualMachineID: [UUID: Duration]] = [:]
    private var stuckInput: [VirtualMachineID: [UUID: ContinuousClock.Instant]] = [:]
    // Agents' leases, which outlive a stop in memory and a restart through the workers (ADR-0077 point 9).
    private var leases = LeaseBook()
    private var leaseWatch: Task<Void, Never>?
    // The sessions whose process is watched, with the machines they took a snapshot of.
    private var sessionMachines: [AgentSessionID: Set<VirtualMachineID>] = [:]
    private var keepRemote: (@Sendable (RemoteSessionID, String) async -> Void)?
    private var foundRemote: [(RemoteSessionID, String)] = []
    // A lease whose session snapshot is being taken, which the session's other calls wait for.
    private var leaseStarts: [VirtualMachineID: Task<MachineLease, any Error>] = [:]
    // Machines an Undo Agent Session holds from its check of the latest session snapshot to its end, which no other
    // session's lease starts on (ADR-0077 point 10).
    private var undoing: Set<VirtualMachineID> = []
    // The last lease message queued for each machine's worker, which the next one waits for (ADR-0074 point 15).
    private var controlMessages: [VirtualMachineID: Task<Void, Never>] = [:]
    // The machines each client's or agent's session's caller sent a key or button down to, which hear of its end
    // (ADR-0074, ADR-0143).
    private var leftDown: [InputCaller: Set<VirtualMachineID>] = [:]
    // Ephemeral machines whose stop takes their workspace's diff first, and why one that stopped is kept (ADR-0082).
    private var takingDiffs: [VirtualMachineID: String] = [:]
    private var keepReasons: [VirtualMachineID: String] = [:]
    // A push or a diff under way, one at a time per machine, as they share its bundle's workspace folder.
    private var workspaceWork: [VirtualMachineID: String] = [:]
    // Runs' throwaway clones whose run ended while the person had them, kept until they give control back, close the
    // window or the lease ends without it shown, or the clone stops; their workers hand them a restart (ADR-0085).
    private var keptForThePerson: Set<VirtualMachineID> = []
    // Owned machines whose owner ended while no record of them was here, as while osmatesd was away: acted on once
    // their worker rejoins, or a worker of another build shows them (ADR-0124 point 9).
    private var ownerGone: Set<VirtualMachineID> = []
    // Linux machines whose wait for the agent ended without it in this osmatesd's run, and those whose first agent
    // answer waits for their settings turn to be recorded (ADR-0090).
    private var agentWaitsEnded: Set<VirtualMachineID> = []
    private var recordingFirstAnswers: Set<VirtualMachineID> = []
    // Clones whose agent sets their guest's host name now (ADR-0156).
    private var namingGuests: Set<VirtualMachineID> = []
    private var keepingScreens: Set<ScreenTurn> = []
    // Creations a delete ends, whose disk image download's partial file goes with them (ADR-0090).
    private var deletedCreations: Set<VirtualMachineID> = []
    // Xcode boots of the template for Xcode work, and those whose steps ended and that osmatesd stops (ADR-0179).
    private var xcodeBoots: Set<VirtualMachineID> = []
    private var xcodeStops: Set<VirtualMachineID> = []
    // Machines in workers of another build, and creations a drain stops for the next osmatesd (ADR-0093).
    private var foreign: [VirtualMachineID: ForeignMachine] = [:]
    private var pausedForUpdate: Set<VirtualMachineID> = []
    // Memory the update saved did not load: it is discarded and the machine starts from its disk (ADR-0093 point 10).
    private var discardingUpdatesMemory: Set<VirtualMachineID> = []
    // The macOS of the last run whose guest network connected (ADR-0104).
    private let systems: (any HostSystemHistory)?
    // VZLinuxRosettaDirectoryShare.availability, read at each start of a run with Rosetta (ADR-0134).
    private let rosettaAvailability: @Sendable () -> RosettaAvailability
    // Starts past the framework's two macOS machines, or past the machines the edition runs at once, wait in line
    // (ADR-0104, ADR-0164).
    private var startLine = StartLine()
    // What this Mac may run, read at each check (ADR-0164).
    public nonisolated let editions: Editions
    // What the organization set through its MDM, read at each check and above the person's settings (ADR-0195).
    public nonisolated let policy: OrganizationPolicy
    // A start or an installation that took a place, until its worker's record holds it.
    private var reservedPlaces: [VirtualMachineID: Place] = [:]
    // A revert, a restart, or a start from the disk after memory that did not load, keeps the place of the run it ends.
    private var keptPlaces: Set<VirtualMachineID> = []
    // A start the line handed on, until it runs.
    private var handedOn: [VirtualMachineID: StartLine.Entry] = [:]
    // A head the framework refused waits for one of these to let go of its place.
    private var refusedWhile: Set<VirtualMachineID>?
    private var installationWaits: [VirtualMachineID: CheckedContinuation<Void, any Error>] = [:]
    private var handingOn = false
    private var handOnAgain = false
    private var queueWatch: Task<Void, Never>?
    // A restart programs in the guest asked for, between its stop and its start; the person's or an agent's start,
    // stop, suspend, revert or delete takes the mark away (ADR-0131).
    private var guestRestarts: [VirtualMachineID: UUID] = [:]
    // osmatesd's answers to programs in the guest, which `answerGuests(with:)` sets.
    private var guestRequests: GuestHostRequests?
    // The machines' egress logs and their folder, purged once a day (ADR-0086 decision 16).
    private var egressLogs: (log: any EgressLog, folder: URL)?
    private var egressPurge: Task<Void, Never>?

    static let retainedEvents = 2000
    // Also how long an installation's worker waits for a daemon that takes it back (ADR-0063).
    public static let rejoinGrace = Duration.seconds(60)

    public init(
        networks: any NetworkProvider,
        launcher: any WorkerLauncher,
        library: MachineLibrary,
        hostNetwork: any HostNetwork,
        processes: any ProcessMonitor,
        access: AgentAccess? = nil,
        processIdentifier: Int32,
        version: String,
        startedAt: Date = .now,
        timing: Timing = Timing(),
        workspaceTools: WorkspaceSync.Tools? = nil,
        suspensions: (any SuspensionStore)? = nil,
        build: AppBuild? = nil,
        gate: UpdateGate = UpdateGate(),
        audit: (any AuditRecorder)? = nil,
        systems: (any HostSystemHistory)? = nil,
        rosettaAvailability: @escaping @Sendable () -> RosettaAvailability = { .installed },
        credentials: CredentialLibrary? = nil,
        editions: Editions = .everything,
        policy: OrganizationPolicy = .unmanaged,
        networkRecords: (any NetworkRecordStore)? = nil
    ) {
        self.networkRecords = networkRecords
        self.editions = editions
        self.policy = policy
        self.credentials = credentials
        self.systems = systems
        self.rosettaAvailability = rosettaAvailability
        self.build = build
        self.gate = gate
        self.audit = audit
        self.workspaceTools = workspaceTools
        self.suspensions = suspensions
        self.networks = networks
        self.launcher = launcher
        self.library = library
        self.hostNetwork = hostNetwork
        self.processes = processes
        self.access = access
        self.timing = timing
        identity = (processIdentifier, version, startedAt)
    }

    public func record(with recording: any SessionRecording) {
        self.recording = recording
    }

    // The share watch hears every event, as a sink does, and answers which shares hold a repository (ADR-0168).
    public func watchShares(with watch: ShareWatch) {
        shareWatch = watch
        sinks.append(watch)
    }

    // A machine a worker runs or starts, with the shares it serves now.
    public func watchedMachine(_ id: VirtualMachineID) -> WatchedMachine? {
        guard let record = records[id], !record.status.state.isFinal else { return nil }
        return WatchedMachine(name: record.status.name, shares: record.spec.shares ?? [])
    }

    public func notify(with sink: any MachineEventSink) {
        sinks.append(sink)
    }

    public func answerGuests(with requests: GuestHostRequests) {
        guestRequests = requests
    }

    // What the broker reports is applied in the machine's settings turn: an ended grant is recorded, new routes go to
    // the worker, and records to its egress log (ADR-0160).
    public func serveCredentials(with broker: CredentialBroker) async {
        self.broker = broker
        await broker.start()
        brokerNotices?.cancel()
        let notices = broker.notices
        brokerNotices = Task { [weak self] in
            for await notice in notices {
                await self?.take(notice)
            }
        }
    }

    // Logs last written 14 days ago go once a day, deleted machines' too, never a running machine's: the first purge
    // waits for the workers that rejoin a restarted osmatesd, which only then knows what runs.
    public func keepEgressLogs(_ log: any EgressLog, in folder: URL, every interval: Duration = .seconds(24 * 60 * 60))
    {
        egressLogs = (log, folder)
        egressPurge?.cancel()
        let grace = timing.rejoinGrace
        egressPurge = Task { [weak self] in
            try? await Task.sleep(for: grace)
            while !Task.isCancelled {
                await self?.purgeEgressLogs()
                try? await Task.sleep(for: interval)
            }
        }
    }

    func purgeEgressLogs(now: Date = .now) async {
        guard let (log, folder) = egressLogs else { return }
        let running = Set(records.filter { !$0.value.status.state.isFinal }.keys)
        let cutoff = now.addingTimeInterval(-TimeInterval(EgressLogs.kept / .seconds(1)))
        _ = try? log.purge(in: folder, writtenBefore: cutoff, keeping: running)
    }

    // A machine's egress log, by its name or by its identifier once it is gone, as a deleted throwaway run's.
    private func egressLog(of name: String, limit: Int) async throws -> String {
        guard let (log, folder) = egressLogs else { throw ServiceError.noEgressLog(machine: name) }
        let id: VirtualMachineID
        if let (configuration, record) = try? await lookUp(name), let found = configuration?.id ?? record?.status.id {
            id = found
        } else if let parsed = VirtualMachineID(name) {
            id = parsed
        } else {
            throw ServiceError.noSuchMachine(name)
        }
        let file = EgressLogs.file(of: id, in: folder)
        let records: [EgressRecord]
        do {
            // A summary line takes 32 bytes at least, so these are enough to fill `limit`.
            records = try log.tail(of: file, limit: min(10_000, limit / 32 + 1))
        } catch {
            throw ServiceError.noEgressLog(machine: name)
        }
        guard !records.isEmpty else { throw ServiceError.noEgressLog(machine: name) }
        return records.map(\.summary).joined(separator: "\n")
    }

    // Picks up what a previous daemon left: owners to watch, ephemeral machines whose worker did not rejoin, and
    // creations. An installation goes on if its worker rejoins; a copy cut off needs its file again (ADR-0047).
    public func resume() async {
        let machines = (try? await library.machines()) ?? []
        for machine in machines {
            if let owner = machine.owner {
                watch(owner, of: machine.id)
            }
        }
        await endSessionsWithoutProcess(in: machines)
        let ephemeral = machines.filter(\.isEphemeral).map(\.id)
        let creations = (try? await library.creations()) ?? []
        // A creation that failed stays interrupted by its own failure.
        for creation in creations where creation.failure == nil {
            if creation.needsInstallationFile {
                interrupt(creation, .installationFileNeeded(creation.installationFile?.name ?? creation.name))
            } else if creation.phase.hasWorker, records[creation.id] == nil {
                pendingInstalls.insert(creation.id)
            }
        }
        guard !ephemeral.isEmpty || creations.contains(where: \.phase.hasWorker) else { return }
        Task {
            try? await Task.sleep(for: timing.rejoinGrace)
            for id in ephemeral {
                await removeIfEphemeral(id)
            }
            await interruptStoppedInstalls()
        }
    }

    // A worker that hangs and never rejoined may still hold a creation's files (ADR-0063).
    private func interruptStoppedInstalls() async {
        let creations = (try? await library.creations()) ?? []
        for creation in creations where creation.phase.hasWorker && !isTakenBack(creation.id) {
            await endInstallWorker(of: creation.id, name: creation.name)
        }
        for id in pendingInstalls where activeCreations[id] == nil {
            if let creation = creations.first(where: { $0.id == id }) {
                interrupt(creation, creation.phase == .setUp ? .setUpStopped : .installerStopped)
            }
        }
        pendingInstalls = []
    }

    private func isTakenBack(_ id: VirtualMachineID) -> Bool {
        activeCreations[id] != nil || claimedResumes[id] != nil || records[id] != nil || deleting.contains(id)
            || endingInstalls.contains(id)
    }

    private func interrupt(_ creation: MachineCreation, _ interruption: CreationInterruption) {
        interruptions[creation.id] = interruption
        append(.creationInterrupted(interruption), for: creation.id, name: creation.name)
    }

    // The creations a restarted daemon goes on with by itself: those downloading, verifying or unpacking.
    public func resumableCreations() async -> [String] {
        let creations = (try? await library.creations()) ?? []
        return creations.filter { creation in
            !creation.phase.hasWorker && !creation.needsInstallationFile && creation.failure == nil
                && !isWorkedOn(creation.id) && interruptions[creation.id] == nil && !deleting.contains(creation.id)
        }
        .map(\.name)
    }

    private func update(_ id: VirtualMachineID, _ change: (inout VirtualMachineStatus) -> Void) {
        guard var record = records[id] else { return }
        let before = record.status
        change(&record.status)
        if record.status.state != .paused {
            record.status.pauseReason = nil
        }
        if record.status.state == .stopping {
            record.stopRequested = true
        } else {
            record.status.shutdownWait = nil
        }
        if record.status.state != .starting {
            handedOn[id] = nil
        }
        record.status.updatedAt = .now
        if record.status.state.isFinal {
            record.status.canSuspend = false
        }
        // A network lives while a machine uses it (ADR-0148).
        var endedLease: NetworkLease?
        if record.status.state.isFinal, !before.state.isFinal {
            record.stoppedAt = .now
            keptForThePerson.remove(id)
            endedLease = record.sharedNetwork
            record.sharedNetwork = nil
        }
        record.noteHold(at: .now)
        records[id] = record
        let after = record.status
        if after.state != before.state || after.detail != before.detail {
            append(.state(after.state, detail: after.detail), for: id, name: after.name)
            publishProgress(of: id)
        }
        if after.state.isFinal, !before.state.isFinal {
            let networks = networks
            // A suspension keeps the run's guest, and with it the grants that last until the machine stops.
            let ended = after.state != .suspended
            Task {
                if let endedLease {
                    await networks.release(endedLease)
                }
                await removeIfEphemeral(id)
                await self.broker?.stop(id)
                if ended {
                    await endGrantsAtStop(of: id)
                }
                await self.endViewsAtStop(of: id, name: after.name)
                await countLayoutAfterStop(of: id)
            }
            handOnPlace()
        }
    }

    func append(
        _ kind: VirtualMachineEvent.Kind, for id: VirtualMachineID, name: String,
        configuration: MachineConfiguration? = nil
    ) {
        lastSequence += 1
        let event = VirtualMachineEvent(sequence: lastSequence, machine: id, name: name, kind: kind)
        events.append(event)
        if !kind.auditLines.isEmpty {
            audit?.note(.event(event, configuration))
        }
        if kind.concernsRecordings {
            recording?.note(event)
        }
        for sink in sinks {
            sink.note(event)
        }
        if events.count > Self.retainedEvents {
            events.removeFirst(events.count - Self.retainedEvents)
        }
    }

    // A paused machine shows its screen, but whatever needs its guest to answer is refused with the reason.
    private func runningMachine(_ id: VirtualMachineID, allowingPaused: Bool = false) throws -> any MachineControl {
        reapExitedWorkers()
        // A worker of another build answers only its end, which `vm suspend` and `vm stop` send (ADR-0093 point 14).
        if let refusal = foreignRefusal(id) { throw refusal }
        guard let record = records[id], !record.status.state.isFinal else { throw ServiceError.unknownMachine(id) }
        if record.status.state == .paused, !allowingPaused {
            throw ServiceError.machinePaused(
                id, record.status.detail ?? "it waits for its host", reason: record.status.pauseReason)
        }
        // The stop of an ephemeral machine with a workspace runs its diff in the guest first (ADR-0082).
        let takesDiff = record.status.state == .stopping && takingDiffs[id] != nil
        if record.status.state == .stopping, !takesDiff { throw ServiceError.machineStopping(id) }
        guard record.status.state == .running || record.status.state == .paused || takesDiff,
            let control = record.control
        else {
            throw ServiceError.workerNotReady(id)
        }
        return control
    }

    // Waits while the machine starts, as it does right after a start or a revert. A suspended machine says how to
    // resume or discard it (ADR-0064).
    func startedMachine(_ id: VirtualMachineID, allowingPaused: Bool = false) async throws
        -> any MachineControl
    {
        try await waitWhileStarting(id, on: timing.startClock)
        do {
            return try runningMachine(id, allowingPaused: allowingPaused)
        } catch ServiceError.unknownMachine(let unknown) {
            if let machine = await library.machine(id: unknown), let refusal = await suspendedRefusal(of: machine) {
                throw refusal
            }
            throw ServiceError.unknownMachine(unknown)
        }
    }

    // What refuses a suspended machine, naming how it resumes or its memory is discarded; nil when it is not one.
    func suspendedRefusal(of machine: MachineConfiguration) async -> ServiceError? {
        guard !isActive(machine.id), let held = await library.suspension(of: machine) else { return nil }
        if case .unreadable(let reason) = held {
            return .suspensionUnreadable(machine.name, reason: reason)
        }
        return .machineSuspended(machine.name)
    }

    private func isSuspended(_ machine: MachineConfiguration) async -> Bool {
        await suspendedRefusal(of: machine) != nil
    }

    // A suspended machine runs no agent until it resumes, so the agent's input and guest work and the person's Take
    // Control and Resume Agent are refused before any lease changes (ADR-0064).
    public func refuseIfSuspended(_ id: VirtualMachineID) async throws {
        guard !isActive(id), let machine = await library.machine(id: id),
            let refusal = await suspendedRefusal(of: machine)
        else { return }
        throw refusal
    }

    static let startTimeout = Duration.seconds(30)

    private func waitWhileStarting(_ id: VirtualMachineID, on clock: some Clock<Duration>) async throws {
        let deadline = clock.now.advanced(by: Self.startTimeout)
        while records[id]?.status.state == .starting, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            reapExitedWorkers()
        }
    }

    private func controllableMachine(_ id: VirtualMachineID, allowingPaused: Bool = false) async throws
        -> any MachineControl
    {
        let control = try await startedMachine(id, allowingPaused: allowingPaused)
        guard records[id]?.spec.display != nil else { throw ServiceError.displayUnavailable(id) }
        return control
    }

    // A worker that exits before it checks in is known by the process osmatesd launched. A creation's end records its
    // worker's force-quit itself and drops the record once the worker has gone (ADR-0063).
    private func reapExitedWorkers() {
        // Once gone, its process identifier may be another process's.
        for (id, record) in records {
            if let ending = record.endingWorker, !launcher.isRunning(ending) {
                records[id]?.endingWorker = nil
                handOnPlace()
            }
        }
        for (id, record) in records where !record.status.state.isFinal && !record.isEnding {
            let reported = record.status.workerProcessIdentifier
            guard let worker = reported ?? record.launched, !launcher.isRunning(worker) else { continue }
            update(id) { status in
                if record.poweringOff {
                    status.state = .stopped
                    status.detail = "Powered off; the worker did not answer and was force-quit."
                } else {
                    status.state = .failed
                    status.detail =
                        reported == nil
                        ? "The worker exited before it checked in."
                        : "The worker exited without reporting a final state."
                }
            }
        }
    }

    func isActive(_ id: VirtualMachineID) -> Bool {
        reapExitedWorkers()
        return records[id].map { !$0.status.state.isFinal } ?? false
    }

    // A library machine is listed from its bundle and a creation's record goes with its creation, so only machines
    // started from a spec file are forgotten (ADR-0005).
    private func forgetEnded(besides library: [MachineConfiguration]) {
        let kept = Set(library.map(\.id))
        let now = ContinuousClock.now
        for (id, record) in records where !kept.contains(id) && record.installation == nil && !isWorkedOn(id) {
            guard record.status.state.isFinal, let ended = record.stoppedAt, now - ended >= timing.recordRetention
            else { continue }
            records[id] = nil
            thumbnails[id] = nil
            agentWaitsEnded.remove(id)
            forgetControl(of: id)
        }
    }

    private func libraryMachines() async throws -> [MachineConfiguration] {
        reapExitedWorkers()
        let machines = try await library.machines()
        forgetEnded(besides: machines)
        return machines
    }

    // MARK: - Owners and ephemeral machines (ADR-0033)

    private func watch(_ owner: MachineOwner, of id: VirtualMachineID) {
        processes.watch(owner) { [weak self] in
            Task { await self?.ownerExited(id) }
        }
    }

    // A throwaway run's clone goes as its run's end has it; any other ephemeral machine stops with its workspace's diff
    // taken (ADR-0124 point 9).
    private func ownerExited(_ id: VirtualMachineID) async {
        guard isActive(id) else {
            if records[id] == nil {
                ownerGone.insert(id)
                if let held = foreign[id], !held.worker.state.isFinal {
                    endOwnedForeign(id)
                }
            }
            return await removeIfEphemeral(id)
        }
        guard records[id]?.status.workerProcessIdentifier != nil else {
            // A machine still starting has no worker to stop yet; it is stopped when its worker checks in.
            records[id]?.isOrphaned = true
            return
        }
        if let machine = await library.machine(id: id), machine.isEphemeral {
            if machine.ownedByRun == true {
                try? await discardRunClone(id, workspace: .take)
            } else {
                _ = try? await stop(id, force: false, workspace: .take)
            }
            return
        }
        try? await requestStop(id)
    }

    // One whose workspace's diff was not taken stays until `workspace diff` or a delete (ADR-0082). One being reverted
    // is left to the revert's end; checked before the first wait, during which the revert can end.
    private func removeIfEphemeral(_ id: VirtualMachineID) async {
        guard !isActive(id), !reverting.contains(id),
            let machine = try? await library.machines().first(where: { $0.id == id }),
            machine.isEphemeral
        else { return }
        if let workspace = machine.workspace {
            guard !deleting.contains(id), takingDiffs[id] == nil, workspaceWork[id] == nil
            else { return }
            let reason = keepReasons.removeValue(forKey: id) ?? "it stopped without OSMates stopping it"
            guard workspace.outstanding == nil else { return }
            _ = try? await library.updateWorkspace(workspace.id, of: machine) { $0.outstanding = reason }
            append(.workspaceKept(reason: reason), for: id, name: machine.name)
            return
        }
        try? await remove(machine)
    }

    // The machine takes no other work from here: a stop under way ends first, forced past ADR-0049's old bound as any
    // stop that throws the disk away (ADR-0060), then its worker, and it goes only if nothing started it meanwhile. A
    // cancelled job's delete stops waiting for the stop and leaves the machine.
    private func remove(_ machine: MachineConfiguration) async throws {
        await endStartWait(of: machine.id, because: .cancelled)
        let isStopping = records[machine.id]?.status.state == .stopping
        if isActive(machine.id), !isStopping {
            throw ServiceError.machineRunning(machine.name)
        }
        if !isStopping {
            try await refuseHeldElsewhere(machine)
        }
        try refuseWhileBusy(machine.id, name: machine.name)
        try refuseDuringWorkspaceWork(machine)
        deleting.insert(machine.id)
        defer { deleting.remove(machine.id) }
        if isStopping {
            let stopped = try await forceUnlessStopped(machine.id)
            guard stopped else { throw ServiceError.controlFailed("\(machine.name) did not stop.") }
        }
        // In a task of its own: a cancelled job's task would end every sleep at once.
        await Task { await self.waitForWorker(of: machine.id) }.value
        if isActive(machine.id) {
            throw ServiceError.machineRunning(machine.name)
        }
        try await library.delete(machine)
        records[machine.id] = nil
        thumbnails[machine.id] = nil
        // An imported machine's identifier comes back when it is imported again (ADR-0117).
        agentWaitsEnded.remove(machine.id)
        ownerGone.remove(machine.id)
        forgetLayout(of: machine.id)
        if let lease = leases.end(machine.id, because: .machineDeleted) {
            append(
                .controlEnded(holder: lease.holder.displayName, reason: .machineDeleted), for: machine.id,
                name: machine.name)
        }
        forgetControl(of: machine.id)
        try? await access?.machineDeleted(machine.id)
        append(.deleted, for: machine.id, name: machine.name)
    }

    // A worker may hold its machine's files for a moment after it reports the machine stopped; APFS would free them
    // at its exit, outside the trash. One that keeps its window lets go of them then and stays, so the wait runs from
    // the stop (ADR-0053).
    private func waitForWorker(of id: VirtualMachineID) async {
        guard let record = records[id], let worker = record.status.workerProcessIdentifier else { return }
        await waitForExit(of: worker, until: (record.stoppedAt ?? .now) + timing.workerExit)
    }

    // True once the worker has exited. Not from a cancelled task, whose sleeps would end at once.
    @discardableResult
    private func waitForExit(of worker: Int32, until deadline: ContinuousClock.Instant) async -> Bool {
        while launcher.isRunning(worker), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !launcher.isRunning(worker)
    }
}

extension VirtualMachineSupervisor: VirtualMachineService {
    public func status() async throws -> ServiceStatus {
        ServiceStatus(
            processIdentifier: identity.processIdentifier,
            startedAt: identity.startedAt,
            version: identity.version,
            runningNetworks: await networks.networks(),
            host: library.host,
            build: build,
            backsUpMachines: library.backsUpMachines,
            imageCache: library.imageCacheStatus(movingJob: imageCacheMove)
        )
    }

    // A machine from a spec file is refused past the framework's two macOS machines and past the edition's machines at
    // once: no line takes it (ADR-0104, ADR-0164). Only a library machine's start installs the app's Windows drivers,
    // after its snapshot (ADR-0114), and only a library machine has a security key, whose file its bundle's lock holds
    // (ADR-0199).
    public func start(_ spec: VirtualMachineSpec) async throws -> VirtualMachineStatus {
        if spec.windowsDriverPass != nil {
            throw ServiceError.invalidInput(
                "A spec file's machine installs no Windows drivers: a library machine's start does, after a snapshot.")
        }
        if spec.securityKey != nil {
            throw ServiceError.invalidInput(
                "A spec file's machine has no security key: turn it on for a library machine with vm set.")
        }
        if !isActive(spec.id),
            let refusal = await takePlace(for: spec.id, name: spec.name, isMacOS: spec.system == .macOS, canWait: false)
        {
            throw refusal
        }
        defer { releasePlace(of: spec.id) }
        // A resume takes the streams its run was saved with, whatever the spec file says now (ADR-0144 point 8).
        var savedSound: FrameworkSound?
        var spec = spec
        if spec.savedState == .suspension, let folder = spec.suspension {
            let saved = suspensions?.held(at: SuspensionFiles(url: folder))?.suspension
            savedSound = saved?.frameworkSound
            spec.discController = saved?.discController
        }
        return try await launch(spec, installation: nil, savedSound: savedSound)
    }

    static let awakeNeedsPro = "Keeping the Mac awake needs OSMates Pro, so the Mac may sleep while it runs."

    // An outdated osmatesd launches no worker of the new bundle (ADR-0093 point 5). `savedSound` is what the run whose
    // memory it restores played and recorded on Virtualization.framework (ADR-0144 point 8).
    private func launch(
        _ spec: VirtualMachineSpec, installation: MachineAssignment.Installation?, lock: URL? = nil,
        opensWindow: Bool = true, startNote: String? = nil, afterUpdate: AfterUpdate? = nil, savedFirst: String? = nil,
        savedSound: FrameworkSound? = nil, firmwareUpdate: JobID? = nil
    ) async throws -> VirtualMachineStatus {
        var spec = spec
        var startNote = startNote
        try await gate.allowLaunch()
        // A run keeps the Mac awake as its machine is set to while the edition has it; the setting stays (ADR-0164).
        if spec.keepsMacAwake == true, await !editions.entitlement().allows(.keepMacAwake, .keep) {
            spec.keepsMacAwake = nil
            startNote = [startNote, Self.awakeNeedsPro].compactMap(\.self).joined(separator: " ")
        }
        // Every run takes the organization's keys over the machine's settings, which stay as the person set them.
        if let note = ManagedPolicy.startNote(try await policy.managedPolicy().apply(to: &spec)) {
            startNote = [startNote, note].compactMap(\.self).joined(separator: " ")
        }
        do {
            try spec.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        try library.checkShares(spec.shares ?? [])
        if isActive(spec.id) {
            throw ServiceError.alreadyRunning(spec.id)
        }
        try refuseWhileBusy(spec.id, name: spec.name, except: firmwareUpdate)
        // A machine never runs in two workers: one still starting in the framework ends with its worker (ADR-0078).
        if let ending = records[spec.id]?.endingWorker, launcher.isRunning(ending) {
            guard await waitForExit(of: ending, until: .now + timing.endingWorkerWait) else {
                throw ServiceError.previousWorkerRunning(spec.name, worker: ending)
            }
            // A compaction, a revert or a delete may have begun meanwhile.
            if isActive(spec.id) {
                throw ServiceError.alreadyRunning(spec.id)
            }
            try refuseWhileBusy(spec.id, name: spec.name, except: firmwareUpdate)
        }
        // A cold start goes without Rosetta on a Mac that lacks it; saved memory holds its share, so a suspension stays
        // until the person starts it from its disk (ADR-0134).
        let rosettaAtStart = spec.rosetta == true ? rosettaAvailability() : nil
        if let rosettaAtStart, rosettaAtStart != .installed {
            if spec.savedState == .suspension {
                throw ServiceError.rosettaNeededBySavedMemory(machine: spec.name, availability: rosettaAtStart)
            }
            spec.rosetta = nil
            startNote = [startNote, rosettaAtStart.startNote].compactMap(\.self).joined(separator: " ")
        }
        spec.frameworkSound = frameworkSound(of: spec, installation: installation, saved: savedSound)
        // The run keeps the controller its discs and USB devices go on for its life, and a restore the saved run's
        // (ADR-0152, ADR-0191).
        if spec.boot.engine == .virtualization, spec.discController == nil,
            spec.discDrives?.isEmpty == false || spec.usbDevices?.isEmpty == false
        {
            guard spec.savedState == nil else {
                throw ServiceError.suspensionUnreadable(spec.name, reason: Self.noDiscController)
            }
            spec.discController = spec.hasFrameworkUSBController
        }
        let status = VirtualMachineStatus(id: spec.id, name: spec.name, state: .starting, display: spec.display)
        records[spec.id] = Record(
            spec: spec, status: status, lock: lock, installation: installation, opensWindow: opensWindow,
            startNote: startNote, savedFirst: savedFirst, afterUpdate: afterUpdate, rosettaAtStart: rosettaAtStart)
        append(.state(.starting, detail: nil), for: spec.id, name: spec.name)
        if let rosettaAtStart, rosettaAtStart != .installed {
            append(.rosettaUnavailable(rosettaAtStart), for: spec.id, name: spec.name)
        }
        do {
            let worker = try await launcher.launch(spec.id)
            if worker > 0 {
                records[spec.id]?.launched = worker
            }
        } catch {
            update(spec.id) { status in
                status.state = .failed
                status.detail = String(describing: error)
            }
            throw ServiceError.launchFailed(String(describing: error))
        }
        return records[spec.id]?.status ?? status
    }

    // A run's streams on Virtualization.framework, decided after the launch's last wait in the turn that makes its
    // record, so that a lease taken meanwhile counts and none taken after does; whatever a spec file says is replaced
    // (ADR-0144 point 3).
    private func frameworkSound(
        of spec: VirtualMachineSpec, installation: MachineAssignment.Installation?, saved: FrameworkSound?
    ) -> FrameworkSound? {
        guard spec.takesSound, spec.boot.engine == .virtualization else { return nil }
        if installation != nil { return .silent }
        if let saved { return saved }
        expireLeases()
        return FrameworkSound(spec.sound ?? .quiet, leased: leases.lease(of: spec.id) != nil)
    }

    // An ephemeral machine's stop is forced once it outlasts ADR-0049's old bound (ADR-0060). One with a workspace
    // takes its diff first, and the bound starts after it; a forced stop keeps it with its workspace (ADR-0082).
    public func stop(_ id: VirtualMachineID, force: Bool, workspace: WorkspaceAtStop, discardingMemory: Bool)
        async throws -> String?
    {
        cancelGuestRestart(id)
        if try await endForeign(id, .shutDown) {
            return nil
        }
        // A suspended macOS machine may wait in line; a stop that discards its memory still does once the wait ends.
        let endedWait = await endStartWait(of: id, because: .cancelled)
        if endedWait, !discardingMemory {
            return nil
        }
        let machine = await library.machine(id: id)
        if let machine, let refusal = await suspendedRefusal(of: machine) {
            guard discardingMemory else { throw refusal }
            try await discardSuspension(of: machine)
            return nil
        }
        if endedWait {
            return nil
        }
        if machine == nil, let place = suspensionPlace(ofEnded: id) {
            let name = records[id]?.status.name ?? id.description
            guard discardingMemory else { throw ServiceError.machineSuspended(name) }
            try discardSuspension(at: place, of: id, name: name)
            return nil
        }
        if let machine, machine.isEphemeral, machine.workspace != nil {
            switch (workspace, force) {
            case (.taken, _), (.discard, _):
                try? await forgetWorkspace(of: machine)
            case (.take, false):
                if let path = try await stopTakingDiff(of: machine) { return path }
            case (.take, true):
                keepReasons[id] = "it was turned off by a forced stop"
            }
        }
        if force {
            try await forceStop(id)
            return nil
        }
        let isEphemeral = machine?.isEphemeral == true
        do {
            try await requestStop(id)
        } catch let error as ServiceError {
            // A worker that does not take the stop is forced past the bound too, as stopDiscarding does.
            switch error {
            case .workerNotAnswering, .controlFailed:
                if isEphemeral { forceUnlessStoppedLater(id) }
            default:
                break
            }
            throw error
        }
        if isEphemeral { forceUnlessStoppedLater(id) }
        return nil
    }

    private func forceUnlessStoppedLater(_ id: VirtualMachineID) {
        Task { _ = try? await self.forceUnlessStopped(id) }
    }

    // In the machine's turn, so that a start reads the suspension either before the discard or after it.
    private func discardSuspension(of machine: MachineConfiguration) async throws {
        let turn = Turn(machine: machine.id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        try refuseWhileBusy(machine.id, name: machine.name)
        if isActive(machine.id) {
            throw ServiceError.alreadyRunning(machine.id)
        }
        try await refuseHeldElsewhere(machine)
        try await library.discardSuspension(of: machine)
        noteSuspensionDiscarded(machine.id, name: machine.name)
    }

    // A machine from a spec file is suspended in the place its spec names, which osmatesd knows while it keeps the
    // record (ADR-0064).
    private func suspensionPlace(ofEnded id: VirtualMachineID) -> SuspensionFiles? {
        guard !isActive(id), let folder = records[id]?.spec.suspension, let suspensions else { return nil }
        let place = SuspensionFiles(url: folder)
        return suspensions.held(at: place) == nil ? nil : place
    }

    private func discardSuspension(at place: SuspensionFiles, of id: VirtualMachineID, name: String) throws {
        do {
            try suspensions?.discard(place)
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
        noteSuspensionDiscarded(id, name: name)
    }

    private func noteSuspensionDiscarded(_ id: VirtualMachineID, name: String) {
        if records[id] != nil {
            update(id) { status in
                status.state = .stopped
                status.detail = nil
                status.suspension = nil
                status.failure = nil
            }
        } else {
            append(.state(.stopped, detail: nil), for: id, name: name)
        }
        append(.suspensionDiscarded, for: id, name: name)
    }

    // Nil when the stop goes on without a diff: no tools for it, or a hold of the host's, which keeps the machine
    // (ADR-0082). A stop joins a diff under way.
    private func stopTakingDiff(of machine: MachineConfiguration) async throws -> String? {
        reapExitedWorkers()
        guard let record = records[machine.id], !record.status.state.isFinal else {
            throw ServiceError.unknownMachine(machine.id)
        }
        guard record.status.workerProcessIdentifier != nil else { throw ServiceError.workerNotReady(machine.id) }
        guard let sync = workspaceSync else { return nil }
        if let path = takingDiffs[machine.id] { return path }
        let pause = record.status.state == .paused ? record.status.pauseReason : nil
        if let pause, pause != .person {
            keepReasons[machine.id] = "it was paused because \(pause.cause)"
            return nil
        }
        let path = sync.defaultOutput(for: machine)
        takingDiffs[machine.id] = path
        await keepFinalThumbnail(of: machine.id)
        update(machine.id) { status in
            status.state = .stopping
            status.detail = Self.takingTheDiff
        }
        Task { await self.finishStop(of: machine, diffTo: path, with: sync, resuming: pause == .person) }
        return path
    }

    private static let takingTheDiff = "taking the workspace's diff before it stops"

    // After a push or diff under way, within `workspaceDiffAtStop`, or the machine stops and is kept.
    private func finishStop(
        of machine: MachineConfiguration, diffTo path: String, with sync: WorkspaceSync, resuming: Bool
    ) async {
        let (wait, whole) = (timing.workspaceAgentWait, timing.workspaceDiffAtStop)
        do {
            let result = try await withDeadline(whole) { () -> WorkspaceDiffResult? in
                if resuming {
                    try await self.endPersonsPause(of: machine.id, within: wait)
                }
                while await self.isWorkingOnWorkspace(machine.id) {
                    try await Task.sleep(for: .milliseconds(250))
                }
                // A diff that ended meanwhile may have been a throwaway run's, which let the workspace go.
                guard try await self.library.machine(named: machine.name).workspace != nil else { return nil }
                do {
                    _ = try await withDeadline(wait) { try await self.guestInfo(of: machine.id) }
                } catch is DeadlineExceeded {
                    throw ServiceError.guestAgentUnavailable("its agent did not answer within \(wait.spoken)")
                }
                return try await sync.diff(of: machine, in: machine.id, output: path) { _ in }
            }
            if let result {
                noteDiff(result, of: machine, atStop: true)
                try await forgetWorkspace(of: machine)
            }
        } catch is DeadlineExceeded {
            keepReasons[machine.id] = "its workspace's diff took longer than \(whole.spoken)"
        } catch {
            keepReasons[machine.id] = "its workspace's diff could not be taken: \(error)"
        }
        takingDiffs[machine.id] = nil
        guard records[machine.id]?.status.state.isFinal == false else {
            return await removeIfEphemeral(machine.id)
        }
        update(machine.id) { $0.detail = nil }
        try? await requestStop(machine.id)
        _ = try? await forceUnlessStopped(machine.id)
    }

    // The person's pause ends before the diff, as it does before any stop (ADR-0048 point 15).
    private func endPersonsPause(of id: VirtualMachineID, within wait: Duration) async throws {
        guard let control = records[id]?.control else { throw ServiceError.workerNotReady(id) }
        do {
            try await answered(by: id, call: "the resume", within: wait) { try await control.resume() }
        } catch ServiceError.notPaused {
            // The person resumed it meanwhile.
        }
    }

    private func isWorkingOnWorkspace(_ id: VirtualMachineID) -> Bool {
        workspaceWork[id] != nil
    }

    private nonisolated var workspaceSync: WorkspaceSync? {
        workspaceTools.map { WorkspaceSync(service: self, library: library, tools: $0) }
    }

    private func forgetWorkspace(of machine: MachineConfiguration) async throws {
        if let workspaceSync {
            try await workspaceSync.forget(machine)
        } else {
            try await library.recordWorkspace(nil, of: machine)
        }
    }

    // Through the worker's session: a worker asked to quit asks first or follows the Quit setting (ADR-0091). One that
    // has not checked in has no machine, and quits.
    private func requestStop(_ id: VirtualMachineID) async throws {
        reapExitedWorkers()
        guard let record = records[id], !record.status.state.isFinal else { throw ServiceError.unknownMachine(id) }
        guard let worker = record.status.workerProcessIdentifier else { throw ServiceError.workerNotReady(id) }
        // A stopped machine shows the screen it had last.
        await keepFinalThumbnail(of: id)
        update(id) { $0.state = .stopping }
        guard let control = record.control else { return await launcher.terminate(worker) }
        try await answered(by: id, call: "the stop", within: timing.quickAnswer) { try await control.stop() }
    }

    // A revert keeps no thumbnail: the state it shows is discarded, and the restored machine gives the next.
    func forceStop(_ id: VirtualMachineID, keepingThumbnail: Bool = true) async throws {
        reapExitedWorkers()
        guard let record = records[id], !record.status.state.isFinal else { throw ServiceError.unknownMachine(id) }
        guard let worker = record.status.workerProcessIdentifier, let control = record.control else {
            throw ServiceError.workerNotReady(id)
        }
        if case .macOS(let boot) = record.spec.boot, boot.restoreImage != nil {
            throw ServiceError.controlFailed(
                "\(record.spec.name) is installing macOS; a stop that is not forced cancels the installation.")
        }
        if keepingThumbnail {
            await keepFinalThumbnail(of: id)
        }
        records[id]?.poweringOff = true
        update(id) { $0.state = .stopping }
        // Its own task: a cancelled caller would cut the power-off short and force-quit the worker.
        await Task {
            if await self.powerOff(control) != nil {
                await self.forceQuit(worker)
            }
        }.value
    }

    // The worker turns the machine off at once, the one path of a forced stop and of a creation's end (ADR-0060,
    // ADR-0063). Nil once it has, else what it did instead.
    private nonisolated func powerOff(_ control: any MachineControl) async -> String? {
        do {
            try await withDeadline(timing.powerOffTimeout, on: timing.answerClock) { try await control.powerOff() }
            return nil
        } catch is DeadlineExceeded {
            return "did not turn its machine off within \(timing.powerOffTimeout.spoken)."
        } catch {
            return "could not turn its machine off: \(error)"
        }
    }

    // SIGTERM, which the worker answers as a forced stop within its own bound; one that outlasts it is killed, as
    // launchd does (ADR-0060). False when the worker had exited already.
    @discardableResult
    private func forceQuit(_ worker: Int32) async -> Bool {
        guard await launcher.forceTerminate(worker) else { return false }
        if await !waitForExit(of: worker, until: .now + timing.forceQuitTimeout) {
            await launcher.kill(worker)
        }
        return true
    }

    // A machine already shutting down when a revert replaces its disk is waited for as any stop, and forced only past
    // ADR-0049's old bound. False when it still runs then.
    private func stopDiscarding(_ id: VirtualMachineID) async throws -> Bool {
        do {
            try await requestStop(id)
        } catch ServiceError.workerNotAnswering, ServiceError.controlFailed {
            // A worker that does not take the stop is forced past the bound, as one whose guest does not stop.
        }
        return try await forceUnlessStopped(id)
    }

    private func forceUnlessStopped(_ id: VirtualMachineID) async throws -> Bool {
        if try await waitUntilFinal(id, timeout: timing.stopTimeout) { return true }
        try Task.checkCancellation()
        try? await forceStop(id)
        return try await waitUntilFinal(id, timeout: timing.turnOffWait)
    }

    // The worker holds or lets go of the guest and reports the state; it refuses to resume a hold of the host's
    // (ADR-0048).
    public func pause(_ id: VirtualMachineID) async throws {
        try await startedMachine(id, allowingPaused: true).pause()
    }

    public func resume(_ id: VirtualMachineID) async throws {
        guard records[id]?.status.state == .paused else {
            _ = try runningMachine(id)
            throw ServiceError.notPaused(id)
        }
        try await startedMachine(id, allowingPaused: true).resume()
    }

    public func virtualMachines() async throws -> [VirtualMachineStatus] {
        await pruneForeign()
        let machines = try await libraryMachines()
        let library = Set(machines.map(\.id))
        var statuses = records.values.filter { !library.contains($0.status.id) }.map(\.status)
        for machine in machines {
            statuses.append(await status(of: machine))
        }
        expireLeases()
        for index in statuses.indices {
            statuses[index].control = leases.lease(of: statuses[index].id).map(ControlSummary.init)
        }
        return statuses.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // A machine of the library with its own record, else one from a spec file whose record is kept, by name or id: the
    // one that runs, else the one that ended last.
    // A library machine whose volume is not attached is refused, unless its worker still runs it (ADR-0159).
    private func lookUp(_ name: String) async throws -> (configuration: MachineConfiguration?, record: Record?) {
        if let configuration = try await libraryMachines().first(where: { Self.names($0.id, $0.name, name) }) {
            return (configuration, records[configuration.id])
        }
        let named = records.values.filter { Self.names($0.status.id, $0.status.name, name) }
        let record =
            named.first { !$0.status.state.isFinal } ?? named.max { $0.status.updatedAt < $1.status.updatedAt }
        if record.map({ $0.status.state.isFinal }) ?? true,
            let offline = await library.offlineMachines().first(where: {
                Self.names($0.configuration.id, $0.configuration.name, name)
            })
        {
            throw ServiceError.machineOffline(machine: offline.configuration.name, volume: offline.volume)
        }
        return (nil, record)
    }

    private static func names(_ id: VirtualMachineID, _ machineName: String, _ name: String) -> Bool {
        machineName == name || id.description.caseInsensitiveCompare(name) == .orderedSame
    }

    // A library machine that does not run is suspended while its bundle holds a suspension, which outlives osmatesd and
    // the Mac's restart; a resume that failed says why (ADR-0064).
    private func status(of machine: MachineConfiguration) async -> VirtualMachineStatus {
        if let record = records[machine.id], !record.status.state.isFinal {
            return record.status
        }
        if let status = foreignStatus(of: machine) {
            return status
        }
        if let waiting = waitingStatus(of: machine) {
            return waiting
        }
        let recorded = records[machine.id]?.status
        guard let held = await library.suspension(of: machine) else {
            guard var status = recorded else {
                return VirtualMachineStatus(
                    id: machine.id, name: machine.name, state: .stopped, display: machine.display)
            }
            if status.state == .suspended {
                status.state = .stopped
                status.detail = nil
                status.suspension = nil
            }
            return status
        }
        var status =
            recorded
            ?? VirtualMachineStatus(id: machine.id, name: machine.name, state: .suspended, display: machine.display)
        if status.state != .suspended {
            status.detail = status.state == .failed ? status.detail : nil
            status.state = .suspended
        }
        status.suspension = held.suspension
        if case .unreadable(let reason) = held {
            let refusal = ServiceError.suspensionUnreadable(machine.name, reason: reason)
            status.detail = refusal.description
            status.failure = refusal.explanation
        }
        return status
    }

    public func info(of name: String, includingSpace: Bool) async throws -> MachineInfo {
        await pruneForeign()
        let found: (configuration: MachineConfiguration?, record: Record?)
        do {
            found = try await lookUp(name)
        } catch ServiceError.machineOffline {
            return try await offlineInfo(of: name)
        }
        let (configuration, record) = found
        let listed: VirtualMachineStatus? =
            if let configuration { await status(of: configuration) } else { record?.status }
        guard let status = listed else { throw ServiceError.noSuchMachine(name) }
        var info = MachineInfo(status: status, configuration: configuration)
        if configuration == nil, let spec = record?.spec {
            info.engine = spec.engineFacts
        }
        expireLeases()
        info.control = leases.lease(of: status.id)
        info.status.control = info.control.map(ControlSummary.init)
        if let configuration {
            info.snapshots = try await library.snapshots(of: configuration)
            if !configuration.isEphemeral {
                info.guestRequests = await access?.guestAllowed(on: configuration.id) ?? false
            }
            info.disk = await library.diskUsage(of: configuration)
            info.disk?.layout = layouts[configuration.id]
            info.dataDisks = await library.dataDiskUsage(of: configuration)
            info.compaction = compacting[configuration.id]
            info.diskGrowth = growing[configuration.id]
            info.move = moving[configuration.id]
            info.firmwareUpdate = updatingFirmware[configuration.id]
            if configuration.operatingSystem == .windows, let offered = await library.offeredFirmware(),
                offered.version != configuration.firmware?.version
            {
                info.firmwareOffered = offered.version
            }
            let volume = await library.volume(of: configuration)
            info.volume = volume?.name
            info.bundle = library.bundle(of: configuration).url.path
            if includingSpace {
                info.space = await library.space(of: configuration)
            }
            if layouts[configuration.id] == nil, !isActive(configuration.id), !isBusy(configuration.id) {
                countLayout(of: configuration)
            }
        }
        if let record, record.status.state == .running || record.status.state == .paused, let control = record.control {
            let id = record.status.id
            let quick = timing.quickAnswer
            if record.spec.display != nil {
                info.display = try? await displayState(of: id, with: control)
            }
            if record.spec.basicDisplay == true {
                info.basicDisplay = .startedWithoutGPU
            } else if record.displayFellBack {
                info.basicDisplay = .fellBack
            }
            do {
                info.agent = try await answered(by: id, call: "the agent's status", within: quick) {
                    await control.agentStatus()
                }
            } catch {
                info.agent = GuestAgentStatus(problem: ServiceError.text(of: error))
            }
            info.shares = try? await answered(by: id, call: "the shares", within: quick) { try await control.shares() }
            if record.status.state == .running {
                info.activity = try? await answered(by: id, call: "the activity", within: quick) {
                    try await control.activity()
                }
            }
            info.memory = try? await answered(by: id, call: "the memory", within: quick) { try await control.memory() }
            do {
                info.clipboard = try await answered(by: id, call: "the clipboard's status", within: quick) {
                    try await control.clipboardStatus()
                }
            } catch {
                info.clipboard = Self.clipboard(record.spec.clipboard ?? .off, unavailable: String(describing: error))
            }
            info.forwards = try? await answered(by: id, call: "the forwards", within: quick) {
                try await control.forwards()
            }
            if record.spec.takesSound {
                let status = try? await answered(by: id, call: "the sound", within: quick) {
                    try await control.soundStatus()
                }
                info.sound =
                    status
                    ?? Self.sound(
                        record.spec.sound ?? .quiet, thisRun: record.spec.frameworkSound,
                        agentDrives: leases.lease(of: id).map { !$0.isPaused } ?? false)
            }
            if record.spec.takesCamera {
                let status = try? await answered(by: id, call: "the camera", within: quick) {
                    try await control.cameraStatus()
                }
                info.camera = status ?? CameraStatus(settings: record.spec.camera ?? .off)
            }
        } else if let configuration {
            info.clipboard = Self.clipboard(configuration.clipboard, unavailable: "The machine is not running.")
        }
        if info.sound == nil, let configuration, configuration.takesSound {
            info.sound = Self.sound(configuration.sound ?? .quiet, thisRun: info.status.suspension?.frameworkSound)
        }
        if info.camera == nil, let configuration, configuration.takesCamera {
            info.camera = CameraStatus(settings: configuration.camera ?? .off)
        }
        if info.forwards == nil {
            info.forwards = Self.stopped(configuration?.forwards ?? record?.spec.forwards)
        }
        if let shareWatch, let shares = configuration?.shares ?? record?.spec.shares, !shares.isEmpty {
            let holding = await shareWatch.repositoryShares(among: shares)
            info.repositoryShares = holding.isEmpty ? nil : holding
        }
        info.rosetta = rosettaStatus(of: configuration, record, suspension: info.status.suspension)
        info.egress = await egressStatus(of: configuration, record)
        if let configuration {
            info.credentials = await grantedCredentials(of: configuration)
            if configuration.daemonNetwork != nil, let records = try? loadNetworkRecords(),
                let machines = try? await library.machines()
            {
                info.fixedAddress = records.address(
                    of: configuration, library: machines, running: await networks.networks())
            }
        }
        // The running machine's drives as its worker has them, else the configuration's (ADR-0152).
        if let record, !record.status.state.isFinal {
            info.discDrives = record.spec.discDrives
        } else {
            info.discDrives = configuration.map(library.spec(for:))?.discDrives ?? record?.spec.discDrives
        }
        if let configuration {
            if info.agent?.identity != nil, configuration.firstAgentAnswer == nil {
                // An answer this osmatesd did not hear, as while it restarted, counts as the first. A setting change
                // calls this in its turn, so the record waits for the turn in a task of its own.
                agentWaitsEnded.remove(configuration.id)
                if recordingFirstAnswers.insert(configuration.id).inserted {
                    Task {
                        await recordFirstAnswer(of: configuration.id)
                        recordingFirstAnswers.remove(configuration.id)
                    }
                }
            } else {
                info.agentNeverAnswered = neverAnswered(configuration)
            }
        }
        return info
    }

    // A run's streams with today's settings, while its worker does not answer or as a suspension saved them, which
    // the resume takes (ADR-0144 points 8 and 9).
    private static func sound(_ settings: SoundSettings, thisRun: FrameworkSound?, agentDrives: Bool = false)
        -> SoundStatus
    {
        guard let thisRun else { return SoundStatus(settings: settings) }
        let microphone = thisRun.microphone(setting: settings.microphone, agentDrives: agentDrives, access: nil)
        return SoundStatus(settings: settings, thisRun: thisRun, microphone: microphone)
    }

    // A spec file's run asked for Rosetta whether or not it got it; the Mac's answer is the start's while it runs, and
    // a resume has the share its memory was saved with (ADR-0134).
    private func rosettaStatus(of configuration: MachineConfiguration?, _ record: Record?, suspension: Suspension?)
        -> RosettaStatus?
    {
        let running = record.flatMap { $0.status.state.isFinal ? nil : $0 }
        guard configuration?.takesRosetta ?? running?.spec.takesRosetta ?? false else { return nil }
        let on =
            configuration.map { $0.rosetta == true }
            ?? (running?.spec.rosetta == true || running?.rosettaAtStart != nil)
        guard let running else {
            return RosettaStatus(
                on: on, availability: rosettaAvailability(), saved: suspension.map { $0.rosetta == true })
        }
        return RosettaStatus(
            on: on, availability: running.rosettaAtStart ?? rosettaAvailability(),
            inThisRun: running.spec.rosetta == true, guest: running.rosettaGuest)
    }

    func isUpdatingMacOS(_ id: VirtualMachineID) -> Bool {
        updatingMacOS.contains(id)
    }

    func markUpdatingMacOS(_ id: VirtualMachineID, _ updating: Bool) {
        if updating {
            updatingMacOS.insert(id)
        } else {
            updatingMacOS.remove(id)
        }
    }

    // A silent agent is the install's restart, which a stop would cut short (ADR-0133).
    private func refuseWhileUpdatingMacOS(_ machine: MachineConfiguration) throws {
        if updatingMacOS.contains(machine.id) { throw ServiceError.macOSUpdate(machine: machine.name, .updating) }
    }

    // In the machine's settings turn, as a setting change writes config.json (ADR-0133).
    func recordMacOS(_ record: MacOSRecord, of id: VirtualMachineID) async throws {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        try await library.recordMacOS(record, of: id)
    }

    // config.json is read and written whole, as a setting change does in its turn.
    private func recordFirstAnswer(of id: VirtualMachineID) async {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        _ = try? await library.recordFirstAgentAnswer(of: id)
        endTurn(turn)
    }

    // A clone whose guest has no cloud-init takes its host name through its agent, in a task of its own; one that does
    // not take it is asked again at the agent's next answer (ADR-0156).
    private func nameGuest(of id: VirtualMachineID) async {
        guard let machine = await library.machine(id: id), let hostName = machine.guestHostName,
            namingGuests.insert(id).inserted
        else { return }
        Task {
            let command = GuestCommand(
                ["/usr/bin/hostnamectl", "set-hostname", hostName], timeout: Self.guestNamingLimit)
            if let result = try? await run(command, in: id, machine: machine.name), result.exitCode == 0 {
                let turn = Turn(machine: id, kind: .settings)
                await waitForTurn(turn)
                _ = try? await library.recordGuestHostName(hostName, of: id)
                endTurn(turn)
            }
            namingGuests.remove(id)
        }
    }

    static let guestNamingLimit = Duration.seconds(30)

    private struct ScreenTurn: Hashable {
        var machine: VirtualMachineID
        var account: String
    }

    // An agent sandbox's guest turns its idle timers and locks off, the machine's and each signed-in account's, once a
    // run. What failed is tried again at the agent's next answer, the account signed in then, and a setting Windows takes
    // at its next start only after that start (ADR-0082 point 12).
    private func keepScreenOn(of id: VirtualMachineID, account: String? = nil) async {
        let key = account ?? ""
        let turn = ScreenTurn(machine: id, account: key)
        guard let record = records[id], !record.status.state.isFinal, !record.keptScreens.contains(key),
            account != nil || !record.screenWaitsForRestart,
            let machine = await library.machine(id: id), machine.preset == .agentSandbox,
            keepingScreens.insert(turn).inserted
        else { return }
        let commands: [GuestCommand]
        do {
            commands =
                try account.map { try SandboxScreen.accountCommands(for: machine.operatingSystem, user: $0) }
                ?? SandboxScreen.machineCommands(for: machine.operatingSystem)
        } catch {
            keepingScreens.remove(turn)
            records[id]?.keptScreens.insert(key)
            append(.screenNotKeptOn(reason: String(describing: error)), for: id, name: machine.name)
            return
        }
        guard !commands.isEmpty else {
            keepingScreens.remove(turn)
            return
        }
        Task {
            var failure: String?
            var waitsForRestart = false
            for command in commands where failure == nil {
                do {
                    let result = try await run(command, in: id, machine: machine.name)
                    if result.exitCode != 0 || result.timedOut {
                        failure = SandboxScreen.failure(of: command, result)
                        waitsForRestart = account == nil && result.exitCode == SandboxScreen.restartCode
                    }
                } catch {
                    failure = "\(GuestFile.lastComponent(of: command.arguments.first ?? "")) did not run: \(error)"
                }
            }
            keepingScreens.remove(turn)
            guard let now = records[id], now.run == record.run, !now.status.state.isFinal else { return }
            if let failure {
                if waitsForRestart {
                    records[id]?.screenWaitsForRestart = true
                }
                append(.screenNotKeptOn(reason: failure), for: id, name: machine.name)
            } else {
                records[id]?.keptScreens.insert(key)
                append(.screenKeptOn(account: account), for: id, name: machine.name)
            }
        }
    }

    // A machine's next cold boot leaves its first-run tools out once its agent answered in this run (ADR-0093 point 13,
    // ADR-0117).
    private func recordAnswerInRun(of id: VirtualMachineID) async {
        guard let record = records[id], !record.agentAnswered, record.spec.guestTools != nil else { return }
        records[id]?.agentAnswered = true
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        _ = try? await library.recordAgentAnsweredInLastRun(true, of: id)
        endTurn(turn)
    }

    // A Linux machine, or an imported Windows machine, whose agent never answered, once a wait for it ended or it has
    // run a start's timeout without it in this osmatesd's run (ADR-0090, ADR-0117).
    private func neverAnswered(_ machine: MachineConfiguration) -> Bool {
        guard Self.isToldOfTheAgent(machine), machine.firstAgentAnswer == nil else { return false }
        if agentWaitsEnded.contains(machine.id) { return true }
        guard let record = records[machine.id], record.status.state == .running, record.control != nil else {
            return false
        }
        return SuspendingClock.now - record.launchedAt >= timing.agentHintDelay
    }

    // A readiness wait for the agent that ended without it: a Linux machine or an imported Windows machine whose agent
    // never answered is told how to install it.
    public func agentWaitEnded(_ id: VirtualMachineID, _ error: ServiceError) async -> ServiceError {
        // A machine that stopped or failed meanwhile keeps the error that says so.
        guard records[id]?.status.state == .running, let machine = await library.machine(id: id),
            Self.isToldOfTheAgent(machine), machine.firstAgentAnswer == nil
        else { return error }
        agentWaitsEnded.insert(id)
        // Linux installed by hand takes its agent from its OSMATES disc, as an imported machine does (ADR-0204).
        return .guestAgentNeverAnswered(
            machine: machine.name, system: machine.operatingSystem, imported: machine.takesAgentFromDisc)
    }

    // Its agent comes from its seed, its disc or the macOS share, which the person may need to run (ADR-0147 points 3
    // and 5).
    private static func isToldOfTheAgent(_ machine: MachineConfiguration) -> Bool {
        machine.operatingSystem == .linux || machine.imported != nil
    }

    private static func stopped(_ forwards: [PortForward]?) -> [ForwardStatus]? {
        forwards.map { $0.map { ForwardStatus(forward: $0, state: .stopped) } }
    }

    // MARK: - Forwards (ADR-0084)

    // A forward change binds in the worker, which probes a port in use for up to a second on each address.
    static let forwardChangeAnswer = Duration.seconds(11)

    // Removals first, then additions, checked whole against the machine's forwards before any goes in; each then goes
    // as a setting change, so that the worker binds first and only then is it recorded.
    public func changeForwards(of name: String, adding: [PortForward], removing: [PortForward.Key]) async throws
        -> [ForwardStatus]
    {
        let (found, foundRecord) = try await lookUp(name)
        guard let id = found?.id ?? foundRecord?.status.id else { throw ServiceError.noSuchMachine(name) }
        guard !isWorkedOn(id) else {
            throw ServiceError.creationExists(foundRecord?.status.name ?? name, interrupted: false)
        }
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        if !adding.isEmpty || !removing.isEmpty {
            // Read in the turn, so that a request queued behind another is checked against what that one left.
            let (configuration, record) = try await lookUp(name)
            guard let current = configuration.map(library.spec(for:)) ?? record?.spec else {
                throw ServiceError.noSuchMachine(name)
            }
            do throws(PortForwardError) {
                _ = try PortForward.changing(
                    current.forwards ?? [], adding: adding, removing: removing, of: current.name)
                for forward in adding {
                    if let other = runningForwarder(of: forward.key, besides: current.id) {
                        throw .forwardedByAnother(forward.key, machine: other)
                    }
                }
            } catch {
                throw ServiceError.invalidForward(error.description)
            }
            let changes = removing.map(MachineSettingChange.unforward) + adding.map(MachineSettingChange.forward)
            var made: [MachineSettingChange] = []
            for change in changes {
                do {
                    try await apply(change, of: name)
                } catch let error as ServiceError where !made.isEmpty {
                    let went = made.map(\.description).joined(separator: ", ")
                    throw ServiceError.forwardUnavailable("\(error) These went in before it: \(went).")
                }
                made.append(change)
            }
        }
        return try await forwardStatuses(of: name)
    }

    private func forwardStatuses(of name: String) async throws -> [ForwardStatus] {
        let (configuration, record) = try await lookUp(name)
        if let record, record.status.state == .running || record.status.state == .paused, let control = record.control {
            return try await answered(by: record.status.id, call: "the forwards", within: timing.quickAnswer) {
                try await control.forwards()
            }
        }
        return Self.stopped(configuration?.forwards ?? record?.spec.forwards) ?? []
    }

    // The running machine that forwards the Mac port, other than `machine`.
    private func runningForwarder(of key: PortForward.Key, besides machine: VirtualMachineID) -> String? {
        records.values.first { record in
            record.status.id != machine && !record.status.state.isFinal
                && (record.spec.forwards ?? []).contains { $0.key == key }
        }?.status.name
    }

    // ssh's stream through the guest agent to a running machine's guest: the agent's wait, its 3 s connect and 10 s
    // more.
    public func openGuestStream(of name: String, port: UInt16) async throws -> FileHandle {
        let (configuration, record) = try await lookUp(name)
        guard let id = configuration?.id ?? record?.status.id else { throw ServiceError.noSuchMachine(name) }
        let control = try await startedMachine(id)
        return try await answered(by: id, call: "the stream to the guest", within: Self.guestStreamAnswer) {
            try await control.openGuestStream(port: port)
        }
    }

    static let guestStreamAnswer = Duration.seconds(10 + 3 + 10)

    // MARK: - A device's views (ADR-0174 point 1)

    static let viewAnswer = Duration.seconds(10)

    // A view's device, and whether its start went to the trail: an end goes there only after one.
    private struct RemoteViewSlot {
        var device: DeviceReference
        var started = false
        var openedAt = ContinuousClock.now
    }

    // A running machine with a display and fewer than 2 views; the slot is taken before the worker is asked, so two
    // opens at once never make a third. The view's start and end are the device's in the trail.
    public func openRemoteView(of name: String, for device: DeviceReference) async throws -> (
        opened: RemoteViewOpened, socket: FileHandle
    ) {
        let (configuration, record) = try await lookUp(name)
        guard let id = configuration?.id ?? record?.status.id else { throw ServiceError.noSuchMachine(name) }
        let shown = record?.status.name ?? configuration?.name ?? name
        guard let record, record.status.state == .running || record.status.state == .paused else {
            throw ServiceError.remoteViewUnavailable(machine: shown, reason: .notRunning)
        }
        guard record.spec.display != nil else {
            throw ServiceError.remoteViewUnavailable(machine: shown, reason: .noDisplay)
        }
        guard (remoteViews[id]?.count ?? 0) < VirtualMachineRunner.maximumViews else {
            throw ServiceError.remoteViewUnavailable(machine: shown, reason: .tooManyViews)
        }
        let view = UUID()
        remoteViews[id, default: [:]][view] = RemoteViewSlot(device: device)
        do {
            let control = try runningMachine(id, allowingPaused: true)
            let socket = try await answered(by: id, call: "the view", within: Self.viewAnswer) {
                try await control.openView(view, viewer: device.name)
            }
            guard remoteViews[id]?[view] != nil else {
                throw ServiceError.remoteViewUnavailable(machine: shown, reason: .notRunning)
            }
            // Before the write, so that an end while it is written comes after it.
            remoteViews[id]?[view]?.started = true
            viewersSequence += 1
            await audit?.session(
                AuditActor(device: device), opened: true, detail: Self.viewDetail(view, of: id, name: shown))
            return (RemoteViewOpened(view: view), socket)
        } catch {
            remoteViews[id]?[view] = nil
            throw error
        }
    }

    public func remoteViewCount(of id: VirtualMachineID) -> Int {
        remoteViews[id]?.count ?? 0
    }

    public func viewers(after sequence: UInt64?, waiting wait: Duration) async throws -> RemoteViewers {
        guard wait >= .zero, wait <= Self.maximumEventWait else {
            throw ServiceError.invalidInput("A wait for views lasts at most \(Self.maximumEventWait).")
        }
        let deadline = ContinuousClock.now + wait
        while let after = sequence, after == viewersSequence, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let machines = remoteViews.compactMap { id, slots -> RemoteViewers.Viewed? in
            let open = slots.values.filter(\.started).sorted { $0.openedAt < $1.openedAt }
            return open.isEmpty ? nil : RemoteViewers.Viewed(machine: id, devices: open.map(\.device))
        }
        return RemoteViewers(
            machines: machines.sorted { $0.machine.description < $1.machine.description }, sequence: viewersSequence)
    }

    private func recordViewEnd(_ view: UUID, of id: VirtualMachineID, name: String, _ end: RemoteViewEnd) async {
        guard let slot = remoteViews[id]?.removeValue(forKey: view) else { return }
        if remoteViews[id]?.isEmpty == true {
            remoteViews[id] = nil
        }
        guard slot.started else { return }
        viewersSequence += 1
        var detail = Self.viewDetail(view, of: id, name: name)
        detail["end"] = AuditValue(end.rawValue)
        await audit?.session(AuditActor(device: slot.device), opened: false, detail: detail)
    }

    private func endViewsAtStop(of id: VirtualMachineID, name: String) async {
        for view in remoteViews[id].map({ Array($0.keys) }) ?? [] {
            await recordViewEnd(view, of: id, name: name, .machineStopped)
        }
    }

    private static func viewDetail(_ view: UUID, of id: VirtualMachineID, name: String) -> [String: AuditValue] {
        [
            "route": AuditValue(DeviceProtocol.Route.view.rawValue), "view": AuditValue(view.uuidString),
            "machineID": AuditValue(id.description), "machineName": AuditValue(name),
        ]
    }

    private static func clipboard(_ sharing: ClipboardSharing, unavailable reason: String) -> ClipboardStatus {
        ClipboardStatus(sharing: sharing, channel: sharing == .off ? .off : .unavailable(reason))
    }

    // MARK: - Settings that change while a machine runs (ADR-0045)

    // The worker applies the change first, so a change it refuses is not recorded either. A machine's changes go one
    // at a time, each checked against what the one before left.
    public func change(_ change: MachineSettingChange, of name: String) async throws -> MachineInfo {
        try await self.change(change, of: name, narrowingOnly: false)
    }

    public func restartMachine(named name: String) async throws -> VirtualMachineStatus {
        try await restart(named: name)
    }

    // A machine's policy now: the running machine's, else its configuration's.
    public func egressPolicy(of name: String) async throws -> EgressPolicy {
        let (configuration, record) = try await lookUp(name)
        if let record, !record.status.state.isFinal { return record.spec.egressPolicy }
        guard let configuration else { throw ServiceError.noSuchMachine(name) }
        return configuration.egressPolicy
    }

    // A policy that changed while machines run reaches them at once, in each machine's turn for settings: its worker
    // takes the clipboard off, the shares away and the network access narrowed. Configurations keep the person's
    // settings (ADR-0195). What a worker did not take, for osmatesd's log; its next start takes it.
    @discardableResult
    public func followManagedPolicy(_ managed: ManagedPolicy) async -> [String] {
        var failures: [String] = []
        for id in records.keys {
            let turn = Turn(machine: id, kind: .settings)
            await waitForTurn(turn)
            failures += await applyManagedPolicy(managed, to: id)
            endTurn(turn)
        }
        return failures
    }

    private func applyManagedPolicy(_ managed: ManagedPolicy, to id: VirtualMachineID) async -> [String] {
        guard let record = records[id], record.status.state == .running || record.status.state == .paused,
            let control = record.control
        else { return [] }
        var narrowed = record.spec
        guard !managed.apply(to: &narrowed).isEmpty else { return [] }
        var failures: [String] = []
        let name = record.status.name
        var changes: [MachineSettingChange] = []
        if narrowed.clipboard != record.spec.clipboard {
            changes.append(.clipboard(.off))
        }
        if narrowed.shares == nil {
            changes += (record.spec.shares ?? []).map { .unshare(name: $0.name) }
        }
        for change in changes {
            do {
                try await answered(by: id, call: "the organization's policy", within: timing.quickAnswer) {
                    try await control.apply(change)
                }
                if var spec = records[id]?.spec {
                    change.apply(to: &spec)
                    records[id]?.spec = spec
                }
            } catch {
                failures.append("\(name) did not take \(change): \(error)")
            }
        }
        if narrowed.egressPolicy != record.spec.egressPolicy {
            failures += await applyManagedEgress(narrowed.egress, to: id, control: control, name: name)
        }
        append(.settingsChanged, for: id, name: name)
        return failures
    }

    // As the person's change reaches a running machine, unrecorded; one that waits on a lost answer takes it at its
    // next start.
    private func applyManagedEgress(
        _ egress: EgressPolicy?, to id: VirtualMachineID, control: any MachineControl, name: String
    ) async -> [String] {
        guard let revision = records[id]?.egressRevision else {
            return ["\(name)'s network access is changing, so it takes the organization's at its next start"]
        }
        let policy = egress ?? .open
        // Until its answer comes, the change may or may not have reached the worker.
        records[id]?.egressRevision = nil
        do {
            let applied = try await answered(by: id, call: "the organization's policy", within: timing.quickAnswer) {
                try await control.applyEgress(policy, over: revision)
            }
            records[id]?.egressRevision = revision + 1
            records[id]?.spec.egress = egress
            append(
                .egressChanged(EgressChange(mode: policy.mode, restartNeeded: applied.restartNeeded)), for: id,
                name: name)
            return []
        } catch {
            return ["\(name) did not take the organization's network access: \(error)"]
        }
    }

    // `narrowingOnly`: an agent's edit, which may not let out anything the policy now does not. Grants come only
    // through the credential requests, whose placeholders osmatesd makes (ADR-0160).
    public func change(_ change: MachineSettingChange, of name: String, narrowingOnly: Bool) async throws
        -> MachineInfo
    {
        guard change.credential == nil else {
            throw ServiceError.invalidInput("A credential is granted, revoked and ended by its own requests.")
        }
        return try await changeInTurn(change, of: name, narrowingOnly: narrowingOnly)
    }

    // Turning on what the edition leaves out is refused; turning it off never is (ADR-0164 point 9).
    func changeInTurn(_ change: MachineSettingChange, of name: String, narrowingOnly: Bool = false) async throws
        -> MachineInfo
    {
        let (configuration, record) = try await lookUp(name)
        guard let id = configuration?.id ?? record?.status.id else {
            if let creation = try await library.creation(named: name) {
                throw ServiceError.creationExists(creation.name, interrupted: !isWorkedOn(creation.id))
            }
            throw ServiceError.noSuchMachine(name)
        }
        if let (feature, use) = change.editionUse {
            try await editions.require(feature, use)
        }
        // An install worker's machine joins the library from its staged configuration, which a change would miss.
        guard !isWorkedOn(id) else {
            throw ServiceError.creationExists(record?.status.name ?? name, interrupted: false)
        }
        if let configuration, !isActive(id) {
            try await refuseHeldElsewhere(configuration)
        }
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        // An agent's edit narrows the policy the worker applies, not one a lost answer left behind.
        if case .egress = change {
            try await settleUnknownEgress(of: id)
        }
        if narrowingOnly, case .egress(let edit) = change, !edit.narrows(try await egressPolicy(of: name)) {
            throw ServiceError.notPermitted(
                PermissionDenial(operation: "Widening a machine's network access", reason: .personOnly))
        }
        let applied = try await apply(change, of: name)
        // A share the guest can write now is read for a repository before the answer says so (ADR-0168).
        if let shareWatch, let added = try? await writableShare(after: change, of: name) {
            _ = await shareWatch.repositoryShares(among: [added], waiting: Self.repositoryRead, fresh: true)
        }
        var info = try await info(of: name)
        if let applied {
            info.egress?.applied = applied
        }
        return info
    }

    static let repositoryRead = Duration.seconds(2)

    // A Release build has neither switch (ADR-0193 point 11 and its amendment of 2026-11-14).
    private func developerSwitch(_ change: MachineSettingChange, of configuration: MachineConfiguration?) -> Bool {
        #if DEBUG
            configuration.map {
                DeveloperSecureBoot.isSwitch(change, for: $0) || DeveloperAcceleratedGraphics.isSwitch(change, for: $0)
            } ?? false
        #else
            false
        #endif
    }

    // What this Mac allows a switch (ADR-0193, amendment of 2026-11-15).
    private func checkDeveloperSwitch(_ change: MachineSettingChange, limits: ResourceLimits?) throws {
        #if DEBUG
            try DeveloperAcceleratedGraphics.check(change, limits: limits)
        #endif
    }

    private func writableShare(after change: MachineSettingChange, of name: String) async throws -> SharedFolder? {
        switch change {
        case .share(let share) where !share.readOnly:
            return share
        case .shareReadOnly(let shareName, false):
            let (configuration, record) = try await lookUp(name)
            return (configuration?.shares ?? record?.spec.shares)?.first {
                $0.name.lowercased() == shareName.lowercased()
            }
        default:
            return nil
        }
    }

    struct Turn: Hashable {
        enum Kind { case settings, manifests, networkRecords }

        var machine: VirtualMachineID?
        var kind: Kind

        // One for the library: a network change writes the record and then the configuration, and a start reads both
        // (ADR-0148 point 8, amended).
        static let networkRecords = Turn(machine: nil, kind: .networkRecords)
    }

    func waitForTurn(_ turn: Turn) async {
        if turns[turn] == nil {
            turns[turn] = []
        } else {
            await withCheckedContinuation { turns[turn, default: []].append($0) }
        }
    }

    func endTurn(_ turn: Turn) {
        if let next = turns[turn]?.first {
            turns[turn]?.removeFirst()
            next.resume()
        } else {
            turns[turn] = nil
        }
    }

    // How an egress change reached the machine; nil for every other change.
    @discardableResult
    private func apply(_ change: MachineSettingChange, of name: String) async throws -> EgressApplied? {
        let (configuration, record) = try await lookUp(name)
        guard configuration != nil || record?.status.state.isFinal == false else {
            throw ServiceError.noSuchMachine(name)
        }
        guard let current = configuration.map(library.spec(for:)) ?? record?.spec else {
            throw ServiceError.noSuchMachine(name)
        }
        // A growth writes the configuration too (ADR-0088).
        if let configuration, let job = growing[configuration.id] {
            throw ServiceError.diskBeingGrown(configuration.name, job: job)
        }
        if let configuration {
            try Self.refuseTemplate(configuration)
        }
        if let refused = configuration?.preset?.refusal(of: change, policy: current.egressPolicy) {
            throw ServiceError.agentSandbox(machine: current.name, refused: refused)
        }
        let managed = try await policy.managedPolicy()
        if let key = managed.refusal(of: change, current: current.egressPolicy) {
            throw ServiceError.managed(key, managed)
        }
        let isDeveloperSwitch = developerSwitch(change, of: configuration)
        let limits = configuration.map(library.resourceLimits(of:))
        do {
            if isDeveloperSwitch {
                try checkDeveloperSwitch(change, limits: limits)
            } else {
                try change.validate(for: current, limits: limits)
            }
        } catch let error as ClipboardError {
            throw ServiceError.clipboardNotOnThisGuest(error.description)
        } catch let error as SharedFolderError {
            throw ServiceError.invalidShare(error.description)
        } catch let error as ShortcutProfileError {
            throw ServiceError.shortcutsNotOnThisGuest(error.description)
        } catch let error as SoundError {
            throw ServiceError.soundNotOnThisMachine(error.description)
        } catch let error as CameraError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as RosettaError {
            throw ServiceError.rosettaNotOnThisMachine(error.description)
        } catch let error as AcceleratedGraphicsError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as DisplayError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as SecureBootError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as SecurityKeyError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as NestedVirtualizationError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as ResourceLimitsError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as ProcessorModelError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as PortForwardError {
            throw ServiceError.invalidForward(error.description)
        } catch let error as EgressRuleError {
            throw ServiceError.invalidEgressRule(rule: change.description, reason: error.description)
        } catch let error as CredentialError {
            throw ServiceError.invalidCredential(error.description)
        } catch let refusal as FixedAddressRefusal {
            throw ServiceError.fixedAddressRefused(refusal)
        } catch DiscDriveError.noSuchDrive(let drive) {
            throw ServiceError.noDiscDrive(machine: current.name, drive: drive, required: false)
        } catch DiscDriveError.required(let drive) {
            throw ServiceError.noDiscDrive(machine: current.name, drive: drive, required: true)
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        // A spec file's machine on Virtualization.framework has no config.json for its next start (ADR-0144 point 4).
        if configuration == nil, current.boot.engine == .virtualization {
            switch change {
            case .mute, .microphone: throw ServiceError.soundNotOnThisMachine(SoundError.takenFromSpecFile.description)
            default: break
            }
        }
        // Only a library machine holds grants, and a grant only a filtered run's policy allows (ADR-0160).
        if change.credential != nil {
            guard let configuration else {
                throw ServiceError.invalidInput(
                    "\(current.name) runs from a spec file; only machines in the library hold credentials.")
            }
            if case .grantCredential(let grant) = change {
                try await checkGrant(grant, on: configuration)
            }
            try await applyCredential(change, to: configuration, control: liveControl(of: configuration.id))
        }
        if case .egress(let edit) = change {
            return try await applyEgress(edit, current: current, configuration: configuration, record: record)
        }
        if case .disc(let disc) = change {
            try await applyDisc(disc, current: current, configuration: configuration, record: record)
            return nil
        }
        if case .share(let share) = change {
            try library.checkShares([share])
        }
        // A Mac port serves one machine at a time (ADR-0084).
        if case .forward(let forward) = change, let other = runningForwarder(of: forward.key, besides: current.id) {
            throw ServiceError.invalidForward(
                PortForwardError.forwardedByAnother(forward.key, machine: other).description)
        }
        // Hardware and the network only while the machine is stopped, so that memory snapshots stay consistent with
        // the hardware they record; the policy is only recorded (ADR-0079).
        switch change.timing {
        case .live: break
        case .whileStopped, .anyTime:
            guard let configuration else {
                throw ServiceError.invalidSpecification(
                    "A machine from a spec file changes only its clipboard, shares, shortcuts, forwards, its network "
                        + "access, an engine machine's mute, microphone and camera, and whether it keeps the Mac "
                        + "awake.")
            }
            // A network change writes the network's record, then the configuration, in one turn, which other network
            // changes and the starts that read the record wait for (ADR-0148 point 8, amended).
            let changesNetwork = if case .network = change { true } else { false }
            if changesNetwork {
                await waitForTurn(.networkRecords)
            }
            defer {
                if changesNetwork { endTurn(.networkRecords) }
            }
            if change.timing == .whileStopped {
                if isActive(configuration.id) {
                    throw ServiceError.settingNeedsStoppedMachine(configuration.name)
                }
                // Its saved memory holds the hardware it was saved with (ADR-0064).
                if let refusal = await suspendedRefusal(of: configuration) {
                    throw refusal
                }
                // A revert writes the hardware of a memory snapshot back.
                if reverting.contains(configuration.id) {
                    throw ServiceError.machineBeingReverted(configuration.name)
                }
            }
            // One name, one kind: the machine's next start would be refused by a network of that name with another
            // spec (ADR-0148). A fixed address is the network's record's, written before the configuration: a record
            // whose machine does not name its network keeps nothing.
            if case .network(let choice, let address) = change {
                let machines = try await library.machines()
                let running = await networks.networks()
                if let wanted = choice.network,
                    let taken = KnownNetwork.taking(
                        wanted, from: configuration.id, library: machines, running: running,
                        records: try loadNetworkRecords())
                {
                    throw ServiceError.networkNameTaken(taken.spec, machines: taken.machines)
                }
                try recordFixedAddress(
                    address, of: configuration, on: choice, library: machines, running: running)
            }
            #if DEBUG
                if isDeveloperSwitch, case .secureBoot(let on) = change {
                    try await library.setDeveloperSecureBoot(on, of: configuration)
                }
            #endif
            let recorded: MachineConfiguration
            do {
                recorded = try await library.record(change, for: configuration)
            } catch {
                if change.credential != nil {
                    await restoreCredentials(of: configuration, control: liveControl(of: configuration.id))
                }
                throw error
            }
            append(.settingsChanged, for: configuration.id, name: configuration.name)
            if let event = await credentialEvent(of: change, before: configuration) {
                append(.credential(event), for: configuration.id, name: configuration.name)
            }
            switch change {
            case .snapshotPolicy:
                await prune(recorded, kinds: SnapshotOrigin.Kind.allCases)
            // The window's agent line says whether the session is recorded.
            case .recording:
                if leases.lease(of: configuration.id) != nil {
                    await showControl(on: configuration.id)
                }
            default:
                break
            }
            return nil
        }
        // A paused machine's worker takes the change at once, and its guest sees it once it runs (ADR-0046).
        if let record, !record.status.state.isFinal {
            guard record.status.state == .running || record.status.state == .paused, let control = record.control
            else { throw ServiceError.workerNotReady(record.status.id) }
            switch change {
            // A bind that meets a port in use probes it, with a 1 s limit for each address (ADR-0084).
            case .forward, .unforward:
                try await answered(by: record.status.id, call: "the forward change", within: Self.forwardChangeAnswer) {
                    try await control.apply(change)
                }
            default:
                try await control.apply(change)
            }
            if var spec = records[record.status.id]?.spec {
                change.apply(to: &spec)
                records[record.status.id]?.spec = spec
            }
        }
        if let configuration {
            try await library.record(change, for: configuration)
        }
        if let id = configuration?.id ?? record?.status.id {
            append(.settingsChanged, for: id, name: configuration?.name ?? record?.status.name ?? name)
        }
        return nil
    }

    // A running machine's worker changes the disc, waiting for its guest, then osmatesd records it; a shut-down library
    // machine's is recorded after the path is checked, and its next start opens it. A suspended machine keeps the drive
    // its memory holds (ADR-0152).
    private func applyDisc(
        _ change: DiscChange, current: VirtualMachineSpec, configuration: MachineConfiguration?, record: Record?
    ) async throws {
        let name = configuration?.name ?? current.name
        if let disc = change.disc {
            try library.checkDisc(disc)
        }
        if let record, !record.status.state.isFinal {
            let id = record.status.id
            switch record.status.state {
            case .running, .paused: break
            case .starting: throw ServiceError.discNotNow(machine: name, .starting)
            default: throw ServiceError.discNotNow(machine: name, .stopping)
            }
            if record.installation != nil { throw ServiceError.discNotNow(machine: name, .creating) }
            guard let control = record.control else { throw ServiceError.workerNotReady(id) }
            do {
                try await answered(by: id, call: "the disc change", within: Self.discChangeAnswer) {
                    try await control.apply(.disc(change))
                }
            } catch {
                // A change that failed part way can have taken the old disc out.
                Task { await settleDiscs(of: id) }
                throw error
            }
            if var spec = records[id]?.spec {
                MachineSettingChange.disc(change).apply(to: &spec)
                records[id]?.spec = spec
            }
            if let configuration {
                try await library.record(.disc(change), for: configuration)
                // The worker's disc event came before the record.
                append(.settingsChanged, for: id, name: name)
            }
            return
        }
        guard let configuration else { throw ServiceError.discNotNow(machine: name, .fromSpecFile) }
        if await suspendedRefusal(of: configuration) != nil {
            throw ServiceError.discNotNow(machine: name, .suspended)
        }
        if reverting.contains(configuration.id) {
            throw ServiceError.machineBeingReverted(configuration.name)
        }
        let before = configuration.disc
        try await library.record(.disc(change), for: configuration)
        if let before, change.drive == 1 {
            append(
                .discEjected(drive: 1, name: DiscFile.name(of: before), by: .person), for: configuration.id, name: name)
        }
        if let disc = change.disc {
            append(.discInserted(drive: change.drive, name: DiscFile.name(of: disc)), for: configuration.id, name: name)
        }
    }

    // 15 seconds for the image to open and go in, 10 for the guest to eject the disc it holds, 5 to spare.
    static let discChangeAnswer = Duration.seconds(30)

    static let noDiscController = "it does not say whether its run had a USB controller for discs"

    // The worker applies the policy by its run's path, then osmatesd records it (ADR-0086 decision 13). A spec-file
    // machine on the direct path takes an allowlist only from its spec: it has no restart that would apply it.
    private func applyEgress(
        _ edit: EgressEdit, current: VirtualMachineSpec, configuration: MachineConfiguration?, record: Record?
    ) async throws -> EgressApplied {
        let policy = edit.applied(to: configuration?.egressPolicy ?? current.egressPolicy)
        var applied = EgressApplied.atNextStart
        var path: EgressPath?
        if let record, !record.status.state.isFinal {
            let id = record.status.id
            guard record.status.state == .running || record.status.state == .paused, let control = record.control
            else { throw ServiceError.workerNotReady(id) }
            if configuration == nil, policy.mode == .allowlist {
                let status = try await answered(by: id, call: "the network access", within: timing.quickAnswer) {
                    try await control.egressStatus()
                }
                if status.run != .filtered {
                    throw ServiceError.egressAllowlistNeedsSpec(machine: record.status.name)
                }
            }
            guard let revision = records[id]?.egressRevision else { throw ServiceError.egressChangedMeanwhile }
            // Until its answer comes, the change may or may not have reached the worker.
            records[id]?.egressRevision = nil
            applied = try await answered(by: id, call: "the network access change", within: timing.quickAnswer) {
                try await control.applyEgress(policy, over: revision)
            }
            records[id]?.egressRevision = revision + 1
            records[id]?.spec.egress = policy == .open ? nil : policy
            path = try? await answered(by: id, call: "the network access", within: timing.quickAnswer) {
                try await control.egressStatus()
            }.path
        }
        if let configuration {
            let recorded = try await library.record(.egress(.replace(policy)), for: configuration)
            // A host the policy no longer allows loses its route at once (ADR-0160).
            if !recorded.grants.isEmpty {
                await replanCredentials(of: recorded)
            }
        }
        if let id = configuration?.id ?? record?.status.id {
            let name = configuration?.name ?? record?.status.name ?? current.name
            append(.settingsChanged, for: id, name: name)
            append(
                .egressChanged(EgressChange(mode: policy.mode, path: path, restartNeeded: applied.restartNeeded)),
                for: id, name: name)
        }
        return applied
    }

    // A running machine's from its worker; a stopped one's from its configuration.
    private func egressStatus(of configuration: MachineConfiguration?, _ record: Record?) async -> EgressStatus? {
        if let record, record.status.state == .running || record.status.state == .paused, let control = record.control,
            let status = try? await answered(
                by: record.status.id, call: "the network access", within: timing.quickAnswer,
                {
                    try await control.egressStatus()
                })
        {
            return status
        }
        guard let policy = configuration?.egressPolicy ?? record.map({ $0.spec.egressPolicy }) else { return nil }
        let engine = configuration?.engine ?? record?.spec.boot.engine
        return EgressStatus(policy: policy, pathFollowsPolicy: engine == .virtualization)
    }

    public func screenshot(of id: VirtualMachineID, display: Int) async throws -> Screenshot {
        let control = try await machineShowingItsScreen(id, display: display)
        return try await answered(by: id, call: "the screenshot", within: timing.screenshotAnswer) {
            try await control.screenshot(display: display, maxPixelSize: nil)
        }
    }

    public func displayState(of id: VirtualMachineID, display: Int) async throws -> DisplayState {
        try await displayState(of: id, with: machineShowingItsScreen(id, display: display), display: display)
    }

    private func displayState(of id: VirtualMachineID, with control: any MachineControl, display: Int = 0)
        async throws -> DisplayState
    {
        try await answered(by: id, call: "the display's state", within: timing.quickAnswer) {
            try await control.displayState(display: display)
        }
    }

    // Displays count from 0; the running machine's spec says how many it has (ADR-0188).
    private func checkDisplay(_ display: Int, of id: VirtualMachineID) throws {
        guard display != 0, let spec = records[id]?.spec else { return }
        do {
            try spec.checkDisplay(display)
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
    }

    // MARK: - Answers from workers (ADR-0071)

    // A worker that does not answer within `bound` is reported with its log; its call is left to end by itself. The
    // bound stands still while the guest is held.
    func answered<Result: Sendable>(
        by id: VirtualMachineID, call: String, within bound: Duration, isInput: Bool = false,
        _ operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        do {
            return try await withDeadline(
                bound, on: timing.answerClock, standingStill: { [weak self] in await self?.heldTime(of: id) ?? .zero },
                operation: operation)
        } catch is DeadlineExceeded {
            throw notAnswering(id, call: call, after: bound, isInput: isInput)
        } catch let error as ServiceError {
            // The agent's channel names no machine; its actions need the one this is, and its words the system that
            // osmatesd's record gives (ADR-0104, ADR-0146).
            guard let record = records[id] else { throw error }
            throw error.naming(record.status.name, system: record.spec.guestSystem)
        }
    }

    private func notAnswering(_ id: VirtualMachineID, call: String, after bound: Duration, isInput: Bool)
        -> ServiceError
    {
        let record = records[id]
        return .workerNotAnswering(
            machine: record?.status.name ?? id.description, call: call, after: bound,
            worker: record?.status.workerProcessIdentifier ?? record?.launched, isInput: isInput)
    }

    public func heldTime(of id: VirtualMachineID) -> Duration {
        records[id]?.heldTime(at: .now) ?? .zero
    }

    // A snapshot of a running machine holds its guest while the machine's state stays running.
    private func holdForSnapshot(_ id: VirtualMachineID, _ isHeld: Bool) {
        guard var record = records[id] else { return }
        record.isSnapshotting = isHeld
        record.noteHold(at: .now)
        records[id] = record
    }

    // Input waits for the input queued ahead of it in the worker, so its bound counts theirs. While a call is past its
    // bound and unanswered, the next is not sent.
    private func answeredInput<Value: Sendable>(
        by id: VirtualMachineID, call: String, own: Duration,
        _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        if let since = stuckInput[id]?.values.min() {
            let record = records[id]
            throw ServiceError.inputNotSent(
                machine: record?.status.name ?? id.description, earlierUnansweredFor: .now - since,
                worker: record?.status.workerProcessIdentifier ?? record?.launched)
        }
        let ahead = inputAhead[id]?.values.reduce(Duration.zero, +) ?? .zero
        // The worker's own short turns, the person's input in the window and placing the pointer.
        let bound = own + ahead + .seconds(10) * timing.answerScale
        let token = UUID()
        let sent = ContinuousClock.now
        inputAhead[id, default: [:]][token] = own
        do {
            return try await answered(by: id, call: call, within: bound, isInput: true) {
                let result = await Result { try await operation() }
                await self.inputAnswered(token, by: id)
                return try result.get()
            }
        } catch {
            if case ServiceError.workerNotAnswering = error, inputAhead[id]?[token] != nil {
                stuckInput[id, default: [:]][token] = sent
            }
            throw error
        }
    }

    private func inputAnswered(_ token: UUID, by id: VirtualMachineID) {
        inputAhead[id]?[token] = nil
        stuckInput[id]?[token] = nil
        if inputAhead[id]?.isEmpty == true { inputAhead[id] = nil }
        if stuckInput[id]?.isEmpty == true { stuckInput[id] = nil }
    }

    // A paused machine shows its screen, and so does one whose stop waits for Windows, as Windows' update screen says
    // how far it is (ADR-0060).
    private func machineShowingItsScreen(_ id: VirtualMachineID, display: Int = 0) async throws -> any MachineControl {
        reapExitedWorkers()
        if let record = records[id], record.status.state == .stopping, record.status.shutdownWait != nil,
            let control = record.control
        {
            guard record.spec.display != nil else { throw ServiceError.displayUnavailable(id) }
            try checkDisplay(display, of: id)
            return control
        }
        let control = try await controllableMachine(id, allowingPaused: true)
        try checkDisplay(display, of: id)
        return control
    }

    public func waitForDisplay(
        of id: VirtualMachineID, display: Int, until condition: DisplayCondition, timeout: Duration
    ) async throws -> DisplayWait {
        guard timeout >= .zero, timeout <= Self.maximumDisplayWait else {
            throw ServiceError.invalidInput("A wait for the display lasts at most \(Self.maximumDisplayWait).")
        }
        let control = try await controllableMachine(id)
        try checkDisplay(display, of: id)
        return try await waitForDisplay(of: id, with: control, until: condition, timeout: timeout, display: display)
    }

    private func waitForDisplay(
        of id: VirtualMachineID, with control: any MachineControl, until condition: DisplayCondition,
        timeout: Duration, display: Int = 0
    ) async throws -> DisplayWait {
        try await answered(by: id, call: "the wait for the display", within: timeout + timing.quickAnswer) {
            try await control.waitForDisplay(condition, timeout: timeout, display: display)
        }
    }

    static let maximumDisplayWait = Duration.seconds(300)

    public func perform(_ actions: [InputAction], on id: VirtualMachineID, frame: FrameID?) async throws {
        try await perform(actions, on: id, by: .osmatesd, origin: .person, frame: frame)
    }

    // The worker checks the points against what the display shows when the actions run (ADR-0044), and a frame's epoch
    // (ADR-0108). A client's or agent's session's machine is noted before the actions go: of a list that fails part
    // way, any may have (ADR-0074). An agent's input stops in the worker once the person uses the window (ADR-0077
    // point 9).
    public func perform(
        _ actions: [InputAction], on id: VirtualMachineID, by caller: InputCaller, origin: InputOrigin,
        frame: FrameID?
    ) async throws {
        let control = try await controllableMachine(id)
        do {
            for action in actions {
                // Only the worker maps text to keystrokes (ADR-0115).
                if case .keystrokes = action { throw InputError.invalidKeystrokes }
                try action.validate()
            }
            try InputAction.validateTyping(actions)
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
        // A Linux or macOS guest's text is printable ASCII, Return and Tab; the worker maps a Windows or macOS guest's
        // on its layout (ADR-0115, ADR-0125).
        if records[id]?.spec.guestSystem != .windows {
            for case .type(let text) in actions {
                if let character = text.first(where: { !USKeyboardLayout.canType(String($0)) }) {
                    throw ServiceError.notTypeable(.character(String(character), layout: nil))
                }
            }
        }
        switch caller {
        case .client, .agent:
            if actions.contains(where: \.leavesInputDown) {
                leftDown[caller, default: []].insert(id)
            }
        case .window, .view, .osmatesd:
            break
        }
        try await perform(actions, on: id, with: control, by: caller, origin: origin, frame: frame)
    }

    // The worker's pause error pauses the lease as its report of the person's touch does, whichever comes first, so
    // that the session's next change is refused (ADR-0085).
    private func perform(
        _ actions: [InputAction], on id: VirtualMachineID, with control: any MachineControl, by caller: InputCaller,
        origin: InputOrigin, frame: FrameID?
    ) async throws {
        do {
            // A Linux guest's worker asks for its layout too, which refuses or moves the paste key (ADR-0165).
            let mapped = records[id]?.spec.guestSystem != nil
            try await answeredInput(
                by: id, call: "the input",
                own: InputAction.answerBound(actions, typesOnGuestLayout: mapped) * timing.answerScale
            ) {
                try await control.perform(actions, by: caller, origin: origin, frame: frame)
            }
        } catch ServiceError.controlPausedByPerson(let machine, let since, let interrupted) where origin == .agent {
            await pauseControl(of: id, at: since)
            throw ServiceError.controlPausedByPerson(machine: machine, since: since, interruptedInput: interrupted)
        }
    }

    // The library offers Show Window while a machine stops too, with or without a wait for Windows.
    public func showWindow(of id: VirtualMachineID) async throws {
        reapExitedWorkers()
        let control: any MachineControl
        if let record = records[id], record.status.state == .stopping, let stopping = record.control {
            guard record.spec.display != nil else { throw ServiceError.displayUnavailable(id) }
            control = stopping
        } else {
            control = try await controllableMachine(id, allowingPaused: true)
        }
        try await answered(by: id, call: "the request to show its window", within: timing.quickAnswer) {
            try await control.showWindow()
        }
    }

    // MARK: - Display (ADR-0044)

    public func resizeDisplay(of name: String, width: Int, height: Int, scale: Int?) async throws
        -> DisplayResizeResult
    {
        reapExitedWorkers()
        let configuration = try? await library.machine(named: name)
        let active =
            configuration.flatMap { records[$0.id] }.flatMap { $0.status.state.isFinal ? nil : $0 }
            ?? records.values.first {
                !$0.status.state.isFinal
                    && ($0.status.name == name || $0.status.id.description.caseInsensitiveCompare(name) == .orderedSame)
            }
        guard let spec = active?.spec ?? configuration.map(library.spec(for:)) else {
            throw ServiceError.noSuchMachine(name)
        }
        guard let current = spec.display else { throw ServiceError.displayUnavailable(spec.id) }
        // A Mac display keeps the scale and density its window gave it (ADR-0048).
        if spec.system == .macOS, let scale, scale != current.scale {
            throw ServiceError.invalidInput(
                "\(spec.name) is a macOS machine, whose window sets its scale; resize it without a scale.")
        }
        let display = DisplaySpec(
            width: width, height: height, scale: scale ?? current.scale,
            pixelsPerInch: spec.guestSystem == .macOS ? current.macPixelsPerInch : nil)
        do {
            try display.validate(engine: spec.boot.engine, system: spec.guestSystem)
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
        guard let active else {
            guard let configuration else { throw ServiceError.noSuchMachine(name) }
            if let job = growing[configuration.id] {
                throw ServiceError.diskBeingGrown(configuration.name, job: job)
            }
            try Self.refuseTemplate(configuration)
            if let refusal = await suspendedRefusal(of: configuration) {
                throw refusal
            }
            try await library.setDisplay(display, of: configuration)
            // A stopped machine's record says what it starts with.
            records[configuration.id]?.spec.display = display
            records[configuration.id]?.status.display = display
            append(.settingsChanged, for: configuration.id, name: configuration.name)
            return DisplayResizeResult(display: display, outcome: .pending(reason: .machineStopped))
        }
        let id = active.spec.id
        let control = try await startedMachine(id)
        let result = try await control.resizeDisplay(display)
        // The machine keeps a display it shows or waits to show; its status keeps the size shown until the guest shows
        // another.
        switch result.outcome {
        case .failed: return result
        case .shown: records[id]?.status.display = display
        case .pending: records[id]?.status.display?.scale = display.scale
        }
        records[id]?.spec.display = display
        if let configuration {
            try await library.setDisplay(display, of: configuration)
            append(.settingsChanged, for: configuration.id, name: configuration.name)
        }
        return result
    }

    // The worker reports a display the guest shows that the machine's rule takes; the machine keeps it.
    private func displayShows(_ shown: DisplaySpec, on id: VirtualMachineID) async {
        guard let record = records[id], record.spec.display != nil else { return }
        let current = record.spec.display
        guard (try? shown.validate(engine: record.spec.boot.engine, system: record.spec.guestSystem)) != nil else {
            return
        }
        records[id]?.status.display = shown
        guard shown != current else { return }
        records[id]?.spec.display = shown
        guard let configuration = try? await library.machines().first(where: { $0.id == id }),
            (try? await library.setDisplay(shown, of: configuration)) != nil
        else { return }
        append(.settingsChanged, for: id, name: configuration.name)
    }

    public func guest(_ request: GuestRequest, in id: VirtualMachineID) async throws -> GuestReply {
        do {
            try request.validate()
        } catch {
            throw ServiceError.invalidGuestRequest(String(describing: error))
        }
        if case .releaseProcess(let process) = request {
            records[id]?.followedPrograms.remove(process)
        }
        reapExitedWorkers()
        // A program's follower hears why it can follow no more.
        if request.isRepeatable, let record = records[id], record.status.state.isFinal {
            throw ServiceError.guestProcessLost(
                "\(record.status.name) is \(record.status.state.rawValue)"
                    + (record.status.detail.map { ": \($0)" } ?? "."))
        }
        let control = try await startedMachine(id, allowingPaused: request.continuesAProcess)
        let sent = await withCredentials(request, in: id)
        let reply: GuestReply
        do {
            reply = try await guest(sent, in: id, with: control)
        } catch {
            switch error {
            // The worker reports a program its agent no longer holds as lost, and its follower stops there.
            case ServiceError.noSuchGuestProcess, ServiceError.guestProcessLost:
                if let process = Self.followedProcess(of: request) {
                    records[id]?.followedPrograms.remove(process)
                }
            default:
                break
            }
            throw error
        }
        switch (request, reply) {
        case (.startProcess(_, let process, _), .process(let started)) where started.process == process:
            records[id]?.followedPrograms.insert(process)
            credentialEnvironments[GuestProcessID(machine: id, process: process)] = nil
        case (.waitForProcess(let process, _), .processState(let state)) where !state.isRunning:
            records[id]?.followedPrograms.remove(process)
        default:
            break
        }
        return reply
    }

    private static func followedProcess(of request: GuestRequest) -> String? {
        switch request {
        case .writeInput(let process, _, _, _, _), .readOutput(let process, _, _, _, _),
            .waitForProcess(let process, _), .signalProcess(let process, _), .releaseProcess(let process):
            process
        default:
            nil
        }
    }

    private func guest(_ request: GuestRequest, in id: VirtualMachineID, with control: any MachineControl)
        async throws -> GuestReply
    {
        var bound = request.answerBound * timing.answerScale
        // An element action runs after the input queued ahead of it, and after the agent's pointer went to the element.
        if case .elementAction = request {
            bound += (inputAhead[id]?.values.reduce(Duration.zero, +) ?? .zero) + InputAction.approachLimit
        }
        do {
            return try await answered(by: id, call: "the guest request", within: bound) {
                try await control.guest(request)
            }
        } catch ServiceError.controlPausedByPerson(let machine, let since, let interrupted) {
            await pauseControl(of: id, at: since)
            throw ServiceError.controlPausedByPerson(machine: machine, since: since, interruptedInput: interrupted)
        }
    }

    // While the machine starts, a silence; a stopped machine's agent never answers.
    public func waitForGuestAgent(of id: VirtualMachineID, upTo wait: Duration) async throws -> GuestAgentWait {
        let wait = min(max(wait, .zero), VirtualMachineRunner.longestAgentWait)
        let deadline = SuspendingClock.now + wait
        reapExitedWorkers()
        if let refusal = foreignRefusal(id) { throw refusal }
        while let record = records[id], record.status.state == .starting || record.control == nil,
            !record.status.state.isFinal
        {
            guard SuspendingClock.now < deadline else {
                // A machine still starting is the host's work, not the guest's stillness.
                let since = SuspendingClock.now - record.launchedAt
                return GuestAgentWait(
                    agent: nil,
                    silence: GuestSilence(agentSilentFor: since, quietFor: .zero, answeredSinceStart: false))
            }
            try await Task.sleep(for: .milliseconds(100))
            reapExitedWorkers()
        }
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        guard !record.status.state.isFinal, let control = record.control else {
            throw ServiceError.guestAgentUnavailable(
                "\(record.status.name) is \(record.status.state.rawValue)"
                    + (record.status.detail.map { ": \($0)" } ?? "."))
        }
        let left = max(.zero, deadline - SuspendingClock.now)
        return try await answered(by: id, call: "the wait for the guest agent", within: left + timing.quickAnswer) {
            try await control.waitForAgent(upTo: left)
        }
    }

    // MARK: - Signing in (ADR-0034)

    public func signIn(_ name: String, assumingLocked: Bool) async throws -> Verification {
        try await signIn(name, assumingLocked: assumingLocked, origin: .person)
    }

    // An agent's presses stop at the person's input in the window, as its other input does (ADR-0077 point 9).
    public func signIn(_ name: String, assumingLocked: Bool, origin: InputOrigin) async throws -> Verification {
        let machine = try await library.machine(named: name)
        guard machine.operatingSystem != .linux else {
            throw ServiceError.invalidInput(
                "Linux machines from the library have no password to sign in with. A desktop machine signs in by "
                    + "itself when it starts.")
        }
        guard machine.operatingSystem != .freeBSD else {
            throw ServiceError.invalidInput("FreeBSD machines from the library have no password to sign in with.")
        }
        guard let password = try await library.password(of: machine) else {
            throw ServiceError.noPassword(machine: machine.name)
        }
        let control = try await controllableMachine(machine.id)
        let before = try? await session(of: control, in: machine.id)
        // A password typed at an unlocked screen goes to whatever has the keyboard, so nothing is typed on a guess.
        let account = machine.account.user
        switch before?.isSignedIn {
        case true?:
            return Self.alreadySignedIn(before?.user, account: account)
        case nil where before != nil && !assumingLocked:
            return Verification(
                .unverified,
                "Nothing was typed: \(Self.who(before?.user, account: account)) is signed in, and the guest cannot "
                    + "tell whether its screen is locked. If it shows the lock screen, say that it is locked.")
        default:
            break
        }
        if let before, Self.showsNoLoginScreen(before) {
            return Verification(.unverified, Self.noLoginScreen)
        }
        let id = machine.id
        var unseen = ""
        if machine.operatingSystem == .windows, before != nil {
            // The agent says where Windows' keys go, so no frame is waited for.
            if let ended = try await untilThePasswordBoxHasTheKeyboard(of: machine, with: control, origin: origin) {
                return ended
            }
            // The box keeps what a lost key left in it, so the password replaces it.
            try await type(
                password, after: [.press(Keystroke(.a, modifiers: [.control]))], to: machine, with: control,
                origin: origin)
        } else {
            // A key lifts the lock screen's curtain and wakes a sleeping display; Control types nothing. Keys that come
            // while the login screen still draws itself, or while the curtain lifts, are lost. The screen's frames
            // tell when it stands still. A still interval is shorter than a caret's blink. A display macOS draws
            // nothing of gives no frames, so fixed waits stand in (ADR-0037, ADR-0071).
            let shown = try await displayState(of: id, with: control)
            if shown.undrawn == nil {
                let quiet = DisplayCondition.stable(quiet: timing.signInQuiet)
                _ = try await waitForDisplay(of: id, with: control, until: quiet, timeout: timing.signInSettle)
                let lifting = try await displayState(of: id, with: control).frame
                try await perform(
                    [.press(Keystroke(.control))], on: id, with: control, by: .osmatesd, origin: origin, frame: nil)
                _ = try await waitForDisplay(
                    of: id, with: control, until: .changed(since: lifting), timeout: timing.signInSettle)
                _ = try await waitForDisplay(of: id, with: control, until: quiet, timeout: timing.signInSettle)
            } else {
                try await Task.sleep(for: timing.signInUndrawnBefore)
                try await perform(
                    [.press(Keystroke(.control))], on: id, with: control, by: .osmatesd, origin: origin, frame: nil)
                try await Task.sleep(for: timing.signInUndrawnAfter)
                unseen = " The password was typed while OSMates could not see the screen."
            }
            try await type(password, after: [], to: machine, with: control, origin: origin)
        }
        guard let before else {
            return Verification(
                .unverified, "The password was typed; the guest agent cannot tell who is signed in.\(unseen)")
        }
        let deadline = SuspendingClock.now + timing.signInVerification
        while SuspendingClock.now < deadline {
            if let state = try? await session(of: control, in: id), state.user != nil, !state.showsLoginScreen {
                let user = Self.who(state.user, account: account)
                switch state.isLocked {
                case false?:
                    return Verification(.verified, "The guest agent reports \(user) signed in.")
                case nil where before.isSignedIn == false:
                    return Verification(.verified, "The guest agent reports \(user) signed in at the login screen.")
                case nil:
                    return Verification(
                        .unverified, "The password was typed; the guest cannot tell whether its screen unlocked.")
                case true?:
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        return Verification(
            .failed, "The guest agent still reports no one signed in; the password may be wrong.\(unseen)")
    }

    // A Control sent to the black screen is lost, so each round presses it again (ADR-0145).
    private func untilThePasswordBoxHasTheKeyboard(
        of machine: MachineConfiguration, with control: any MachineControl, origin: InputOrigin
    ) async throws -> Verification? {
        let id = machine.id
        let deadline = SuspendingClock.now + timing.signInFocus
        var focus = LoginFocus.nothing
        repeat {
            let round = SuspendingClock.now
            try await perform(
                [.press(Keystroke(.control))], on: id, with: control, by: .osmatesd, origin: origin, frame: nil)
            let left = max(.zero, deadline - SuspendingClock.now)
            focus = try await loginFocus(of: id, with: control, waiting: min(timing.signInFocusRound, left))
            if focus == .passwordBox { return nil }
            if let state = try? await session(of: control, in: id) {
                if state.isSignedIn == true { return Self.alreadySignedIn(state.user, account: machine.account.user) }
                if Self.showsNoLoginScreen(state) { return Verification(.unverified, Self.noLoginScreen) }
            }
            // A guest that answers before the wait ends does not set the pace of the presses.
            let next = min(round + timing.signInFocusRound, deadline)
            if SuspendingClock.now < next { try await Task.sleep(until: next, clock: .suspending) }
        } while SuspendingClock.now < deadline
        let seconds = Milliseconds(timing.signInFocus).wholeSeconds
        let bound = seconds == 1 ? "1 second" : "\(seconds) seconds"
        if focus == .otherControl {
            return Verification(
                .unverified,
                "Nothing was typed: another control of Windows' login screen kept the keyboard for \(bound), as the "
                    + "message that a password is incorrect does; dismiss it, then sign in again.")
        }
        return Verification(
            .unverified,
            "Nothing was typed: Windows' login screen did not give its password box the keyboard within \(bound); "
                + "try again.")
    }

    private func loginFocus(of id: VirtualMachineID, with control: any MachineControl, waiting wait: Duration)
        async throws -> LoginFocus
    {
        guard case .loginFocus(let focus) = try await guest(.loginFocus(wait: wait), in: id, with: control) else {
            throw ServiceError.controlFailed("The worker sent an unexpected reply to a login focus request.")
        }
        return focus
    }

    // The worker types it on the guest's layout after `keys`, or refuses the whole request before a key (ADR-0115).
    private func type(
        _ password: String, after keys: [InputAction], to machine: MachineConfiguration,
        with control: any MachineControl, origin: InputOrigin
    ) async throws {
        do {
            try await perform(
                keys + [.type(password), .press(Keystroke(.return))], on: machine.id, with: control, by: .osmatesd,
                origin: origin, frame: nil)
        } catch ServiceError.notTypeable(let refusal, _) {
            if case .character(_, let layout) = refusal {
                throw ServiceError.notTypeable(.password(layout: layout), signingInTo: machine.name)
            }
            throw ServiceError.notTypeable(refusal, signingInTo: machine.name)
        }
    }

    private static func alreadySignedIn(_ user: String?, account: String) -> Verification {
        let who = who(user, account: account)
        let subject = who == account ? who : who.prefix(1).uppercased() + who.dropFirst()
        return Verification(.verified, "\(subject) is already signed in.")
    }

    private static let noLoginScreen = "Nothing was typed: the guest shows no login screen yet; try again soon."

    private static func showsNoLoginScreen(_ state: GuestSessionState) -> Bool {
        state.isGraphical && state.user == nil && !state.showsLoginScreen
    }

    // Evidence is OSMates' words: it names the machine's account when the guest reports that one, and otherwise sends
    // the reader to the machine's info, which marks what the guest says (ADR-0102), naming no tool (ADR-0104).
    static func who(_ user: String?, account: String) -> String {
        // An imported machine has no account name until its agent reports one (ADR-0117).
        guard !account.isEmpty else { return "an account (the machine's info names it)" }
        guard let user, user.caseInsensitiveCompare(account) != .orderedSame else { return account }
        return "another account (the machine's info names it)"
    }

    private func session(of control: any MachineControl, in id: VirtualMachineID) async throws -> GuestSessionState {
        guard case .session(let state) = try await guest(.sessionState, in: id, with: control) else {
            throw ServiceError.controlFailed("The worker sent an unexpected reply to a session request.")
        }
        return state
    }

    public func setPassword(_ password: String, of name: String) async throws {
        try await library.setPassword(password, of: library.machine(named: name))
    }

    // MARK: - SSH (ADR-0056)

    // A running library machine, its key authorized for the account and its guest's host keys pinned at the first
    // request and checked at every later one, with the names and files ssh needs. Nothing connects to the guest here.
    public func sshEndpoint(of name: String, user: String?, renewHostKey: Bool) async throws -> SSHEndpoint {
        let (configuration, record) = try await lookUp(name)
        guard let machine = configuration else {
            guard record != nil else { throw ServiceError.noSuchMachine(name) }
            throw ServiceError.sshUnavailable(
                "\(name) was started from a spec file; ssh reaches the library's machines only.")
        }
        if user == nil, machine.account.user.isEmpty {
            throw ServiceError.invalidInput("\(machine.name) has no account name yet: name the user to connect as.")
        }
        let user = user ?? machine.account.user
        guard Self.isAccountName(user) else {
            throw ServiceError.invalidInput("\"\(GuestText.printable(user))\" is not an account name.")
        }
        // Its account takes the person's keys at its first boot; OSMates' key and the host key pin need the agent.
        guard machine.operatingSystem.hasGuestAgent else {
            throw ServiceError.sshUnavailable(Self.sshWithoutAgent(machine))
        }
        try refuseWhileBusy(machine.id, name: machine.name)
        switch records[machine.id]?.status.state {
        case .starting?, .running?, .paused?:
            break
        default:
            throw ServiceError.sshUnavailable(
                "\(machine.name) is not running; ssh reaches it once it is started.")
        }
        let id = machine.id
        _ = try await startedMachine(id)
        let started = SuspendingClock.now
        let hasNetwork = records[id]?.spec.network != nil
        var info: GuestInfo
        do {
            info = try await readyGuest(id, timeout: timing.sshAddressWait).info
            // A verdict can come before the address, as a guest's agent can start before DHCP answers. A machine
            // without a network device has none to wait for, and one that gets none goes through the guest agent
            // (ADR-0084).
            while hasNetwork, SSHRoute.ipv4(info.addresses).isEmpty,
                SuspendingClock.now < started + timing.sshAddressWait
            {
                try await Task.sleep(for: .milliseconds(500))
                info = try await guestInfo(of: id)
            }
        } catch ServiceError.guestAgentUnavailable(let reason) {
            throw ServiceError.sshUnavailable(
                "OSMates sets up ssh to \(machine.name) through its guest agent, which does not answer: \(reason)")
        }
        let addresses = SSHRoute.ipv4(info.addresses)
        let key = try await library.sshKey(of: machine)
        let access = SSHAccess(
            machine: machine.name, system: machine.operatingSystem, timing: timing.sshAccess,
            guest: { request in try await self.guest(request, in: id) },
            run: { command in try await self.run(command, in: id, machine: machine.name) })
        let home = try await access.authorize("\(key.line) osmates \(machine.name)", as: user)
        // A renewal replaces the pin whatever it holds, even one that cannot be read.
        let pinned = renewHostKey ? nil : try await library.pinnedHostKeys(of: machine)
        let keys = try await access.hostKeys(toPin: pinned == nil)
        switch SSHHostKeyPin.check(pinned: pinned, read: keys) {
        case .unpinned:
            try await library.pin(keys, for: machine)
        case .matches:
            break
        case .changed:
            throw ServiceError.sshHostKeyChanged(machine.name)
        }
        let names = try await library.writeSSHConfiguration()
        return SSHEndpoint(
            name: machine.name, hostName: names[id]?.hostName ?? SSHHostNames.qualified(machine.name),
            system: machine.operatingSystem, home: home, addresses: addresses,
            configuration: library.sshConfiguration)
    }

    static func sshWithoutAgent(_ machine: MachineConfiguration) -> String {
        "\(machine.name) runs FreeBSD, which has no OSMates guest agent to set up OSMates' ssh. Its account "
            + "\(machine.account.user) takes the keys it was made with: run ssh \(machine.account.user)@<address>, "
            + "with the address after \"bound to\" in its console log."
    }

    // ssh's %r, or --user: the guest's account database says whether the account exists.
    private static func isAccountName(_ user: String) -> Bool {
        !user.isEmpty && user.utf8.count <= 256
            && !user.unicodeScalars.contains {
                $0.properties.generalCategory == .control || $0.properties.isWhitespace
            }
    }

    // MARK: - Creations (ADR-0047)

    public func templates() async throws -> [MachineTemplate] {
        library.templates
    }

    public func latestRestoreImage() async throws -> RestoreImage {
        try await library.latestRestoreImage()
    }

    public func inspectInstallationFile(_ file: HandedFile, for template: String) async throws
        -> InstallationFileInfo
    {
        try await library.inspect(file, for: template)
    }

    public func inspectDiskImage(_ file: HandedFile) async throws -> DiskImageInfo {
        try await library.inspectDiskImage(file)
    }

    public func offeredChecksum(for url: URL) async throws -> URL? {
        try await library.offeredChecksum(for: url)
    }

    public func surveyImport(_ source: HandedSource) async throws -> ImportSurvey {
        defer { source.closeAll() }
        return try await library.surveyImport(try checked(source))
    }

    public func writePreparationDisc(into file: FileHandle) async throws {
        defer { try? file.close() }
        try await library.writePreparationDisc(into: file)
    }

    private func checked(_ source: HandedSource) throws -> HandedSource {
        do {
            return try source.checked()
        } catch {
            throw ServiceError.importRefused(error)
        }
    }

    // On the volume a creation would go on, by its UUID or name; nil is the startup volume (ADR-0159).
    public func storageEstimate(
        template: String, diskSize: UInt64, file: InstallationFileInfo?, imageURL: URL?, image: DiskImageInfo?,
        volume: String?
    ) async throws -> StorageEstimate {
        try await library.estimate(
            template: template, diskSize: diskSize, file: file, imageURL: imageURL, image: image, volume: volume)
    }

    // Creations with their state, which `library()` lists, as clients see them.
    public func creations() async throws -> [CreationStatus] {
        try await library.creations().map(status(of:)).map { status in
            var status = status
            status.creation = status.creation.forClients
            return status
        }
    }

    private func status(of creation: MachineCreation) -> CreationStatus {
        var status = recordedStatus(of: creation)
        if case .inProgress = status.state {
            status.pauseReason = installationPause(of: creation.id)
        }
        return status
    }

    // An installation whose machine waits for room on the host's volume says so, and goes on with it (ADR-0046).
    private func installationPause(of id: VirtualMachineID) -> String? {
        guard let status = records[id]?.status, status.state == .paused else { return nil }
        return status.detail
    }

    private func recordedStatus(of creation: MachineCreation) -> CreationStatus {
        if let active = activeCreations[creation.id] {
            return CreationStatus(creation: active.record, state: .inProgress(step: active.step, job: active.job))
        }
        if deleting.contains(creation.id) {
            return CreationStatus(creation: creation, state: .inProgress(step: .stopping, job: nil))
        }
        if let job = claimedResumes[creation.id] {
            return CreationStatus(creation: creation, state: .inProgress(step: .preparing, job: job))
        }
        if let failure = creation.failure {
            return CreationStatus(creation: creation, state: .interrupted(.failed(failure)))
        }
        if pendingInstalls.contains(creation.id) {
            return CreationStatus(creation: creation, state: .inProgress(step: workerStep(of: creation), job: nil))
        }
        let interruption: CreationInterruption
        if let known = interruptions[creation.id] {
            interruption = known
        } else if creation.needsInstallationFile {
            interruption = .installationFileNeeded(creation.installationFile?.name ?? creation.name)
        } else {
            switch creation.phase {
            case .install: interruption = .installerStopped
            case .setUp, .xcode: interruption = .setUpStopped
            case .download, .copy:
                interruption = .failed(Explanation(problem: "osmatesd stopped while it worked on it."))
            }
        }
        return CreationStatus(creation: creation, state: .interrupted(interruption))
    }

    private func workerStep(of creation: MachineCreation) -> CreationStep {
        if creation.phase == .setUp { return .startingMacOS }
        if creation.phase == .xcode { return .copyingXcode }
        if installsMacOS(creation) { return .installingMacOS(fraction: 0) }
        if sealsTemplate(creation) { return .settingUpTemplate }
        guard let template = try? library.template(named: creation.request.image),
            template.isDesktop || template.installer != nil
        else {
            return .installingWindows
        }
        return Self.firstDesktopStep(of: template)
    }

    private func installsMacOS(_ creation: MachineCreation) -> Bool {
        (try? library.template(named: creation.request.image))?.source == .restoreImage
    }

    private func setsUpXcode(_ creation: MachineCreation) -> Bool {
        (try? library.template(named: creation.request.image))?.setsUpXcode == true
    }

    private func installsDesktop(_ creation: MachineCreation) -> Bool {
        (try? library.template(named: creation.request.image))?.isDesktop == true
    }

    // An installer whose installed system ends its first boot through its agent (ADR-0173).
    private func installerFinishingThroughItsAgent(_ id: VirtualMachineID) -> LinuxInstaller? {
        guard let creation = activeCreations[id]?.record,
            let installer = (try? library.template(named: creation.request.image))?.installer,
            installer.finishesThroughItsAgent
        else { return nil }
        return installer
    }

    // An installer tells nothing until the desktop's set-up starts, so the step names it without a fraction (ADR-0156).
    private static func firstDesktopStep(of template: MachineTemplate) -> CreationStep {
        template.installer.map { .installingLinux(installer: $0) } ?? .installingDesktop(fraction: nil)
    }

    // The library's machines with the names ssh reaches them by, machines from spec files, and creations, with a
    // worker that installs a system shown as its creation.
    // A machine whose space cannot be read is listed without it (ADR-0124 point 4).
    public func library(includingSpace: Bool) async throws -> LibraryListing {
        await pruneForeign()
        let creations = try await creations()
        let creating = Set(creations.map(\.id))
        let configurations = try await libraryMachines()
        let offline = await library.offlineMachines()
        let known = Set(configurations.map(\.id) + offline.map(\.configuration.id))
        let ssh = await library.sshNames(of: configurations)
        var machines: [ListedMachine] = []
        for configuration in configurations {
            let volume = await library.volume(of: configuration)
            machines.append(
                ListedMachine(
                    status: await status(of: configuration), configuration: configuration,
                    compaction: compacting[configuration.id], ssh: ssh[configuration.id],
                    space: includingSpace ? await library.space(of: configuration) : nil,
                    volume: volume?.isStartup == false ? volume?.name : nil,
                    volumeID: volume?.isStartup == false ? volume?.id : nil,
                    bundle: library.bundle(of: configuration).url.path, move: moving[configuration.id]))
        }
        for machine in offline where !creating.contains(machine.configuration.id) {
            machines.append(
                ListedMachine(
                    status: offlineStatus(of: machine), configuration: machine.configuration, volume: machine.volume,
                    volumeID: machine.volumeID))
        }
        machines += records.values.filter { !known.contains($0.status.id) && !creating.contains($0.status.id) }
            .map { ListedMachine(status: $0.status) }
        machines.sort { $0.status.name.localizedStandardCompare($1.status.name) == .orderedAscending }
        expireLeases()
        for index in machines.indices {
            machines[index].status.control = leases.lease(of: machines[index].status.id).map(ControlSummary.init)
        }
        return LibraryListing(
            machines: machines, creations: creations,
            networks: KnownNetwork.list(
                library: configurations, running: await networks.networks(),
                records: (try? loadNetworkRecords()) ?? NetworkRecords()),
            volumes: await library.volumes())
    }

    // Runs a new creation to its machine; only jobs call it, JobQueue's and a run's or a clone's that makes the template
    // for agents, so that a creation is always a job. `progress` hears each of its steps.
    public func createMachine(
        _ request: MachineRequest, media: HandedSource? = nil, job: JobID? = nil, progress: CreationProgress? = nil
    ) async throws -> MachineConfiguration {
        // Every creation ends in a process or a file of the bundle (ADR-0093 point 5).
        try await gate.allowLaunch()
        if imageCacheMove != nil {
            media?.closeAll()
            throw ServiceError.imageCacheRefused(.moving)
        }
        // Making a template needs the edition; agent-linux is OSMates' own, which every edition makes (ADR-0179).
        let setsUpXcode = (try? library.template(named: request.image))?.setsUpXcode == true
        if setsUpXcode {
            do {
                try await editions.require(.templates, .add)
            } catch {
                media?.closeAll()
                throw error
            }
        }
        // A new machine records network access within the organization's from its first start (ADR-0195).
        var request = request
        do {
            let managed = try await policy.managedPolicy()
            if let key = managed.refusal(of: request, sharesXcode: setsUpXcode) {
                throw ServiceError.managed(key, managed)
            }
            // A creation or an import is never one of the organization's images (ADR-0197).
            if let key = managed.refusal(ofMachineFrom: nil) {
                throw ServiceError.managed(key, managed)
            }
            request.egress = managed.egress(forNew: request.egress)
        } catch {
            media?.closeAll()
            throw error
        }
        let starting = UUID()
        creationsStarting[starting] = request.name
        let creation: MachineCreation
        do {
            creation = try await namingCreations { try await library.beginCreation(request, source: media) }
        } catch {
            creationsStarting[starting] = nil
            media?.closeAll()
            throw error
        }
        // Its task is a creation the image cache's move sees from here on.
        creationsStarting[starting] = nil
        return try await run(creation, media: media, job: job, progress: progress)
    }

    func isWorkedOn(_ id: VirtualMachineID) -> Bool {
        activeCreations[id] != nil || pendingInstalls.contains(id) || claimedResumes[id] != nil
            || endingInstalls.contains(id)
    }

    // The library knows a name is a creation's; whether that creation runs or waits for Resume or Delete is known here.
    private func namingCreations<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
        do {
            return try await operation()
        } catch ServiceError.creationExists(let name, _) {
            let creation = try? await library.creation(named: name)
            throw ServiceError.creationExists(name, interrupted: !(creation.map { isWorkedOn($0.id) } ?? false))
        }
    }

    // Runs a recorded creation again: a download goes on from its partial file, an installation starts over, and a
    // copy that was cut takes the file again. A file that was refused stays refused until another comes (ADR-0104).
    public func resumeCreation(
        named name: String, media: HandedSource? = nil, job: JobID? = nil, progress: CreationProgress? = nil
    ) async throws -> MachineConfiguration {
        guard let creation = try await library.creation(named: name) else { throw ServiceError.noSuchMachine(name) }
        if deleting.contains(creation.id) {
            throw ServiceError.machineBeingDeleted(creation.name)
        }
        try await gate.allowLaunch()
        guard !isWorkedOn(creation.id) else {
            throw ServiceError.creationExists(creation.name, interrupted: false)
        }
        if imageCacheMove != nil {
            throw ServiceError.imageCacheRefused(.moving)
        }
        let managed = try await policy.managedPolicy()
        if let key = managed.refusal(ofMachineFrom: nil) {
            throw ServiceError.managed(key, managed)
        }
        // Claimed before the first wait, so that a second resume finds it taken.
        claimedResumes[creation.id] = job
        var resumed = creation
        do {
            if media == nil, let refusal = creation.fileRefusal {
                throw ServiceFailure(explanation: refusal)
            }
            if creation.needsInstallationFile, media == nil {
                throw ServiceError.installationFileNeeded(
                    file: creation.installationFile?.name ?? creation.name, creation: creation.name,
                    kind: library.installationFileKind(of: creation))
            }
            try await library.checkSpace(for: creation)
            resumed.failure = nil
            try await library.update(resumed)
        } catch {
            claimedResumes[creation.id] = nil
            throw error
        }
        interruptions[creation.id] = nil
        return try await run(resumed, media: media, job: job, resuming: true, progress: progress)
    }

    // The creation's work runs in a task of its own, which a cancelled job and a deleted creation both cancel. Every
    // step its reporter sends is applied in order, none dropped.
    private func run(
        _ creation: MachineCreation, media: HandedSource?, job: JobID?, resuming: Bool = false,
        progress: CreationProgress? = nil
    ) async throws -> MachineConfiguration {
        let (steps, reporter) = AsyncStream.makeStream(of: CreationStep.self, bufferingPolicy: .unbounded)
        let task = Task {
            try await self.perform(creation, media: media, resuming: resuming) { reporter.yield($0) }
        }
        activeCreations[creation.id] = ActiveCreation(
            record: creation, step: .preparing, job: job, task: task, progress: progress)
        publishProgress(of: creation.id)
        claimedResumes[creation.id] = nil
        reporters[creation.id] = reporter
        append(.creationStarted, for: creation.id, name: creation.name)
        let following = Task {
            for await step in steps {
                self.setStep(step, of: creation.id)
            }
        }
        stepFollowers[creation.id] = following
        defer {
            reporter.finish()
            following.cancel()
            reporters[creation.id] = nil
            stepFollowers[creation.id] = nil
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // Hears each step and each pause of the creation a job runs, on the supervisor, in order.
    public typealias CreationProgress = @Sendable (JobProgress) -> Void

    // A step its reporter sent before the creation began to stop comes too late.
    private func setStep(_ step: CreationStep, of id: VirtualMachineID) {
        guard activeCreations[id]?.step != .stopping else { return }
        activeCreations[id]?.step = step
        publishProgress(of: id)
    }

    private func publishProgress(of id: VirtualMachineID) {
        guard let active = activeCreations[id], let progress = active.progress else { return }
        let current = JobProgress(active.step, pauseReason: installationPause(of: id))
        guard current != active.published else { return }
        activeCreations[id]?.published = current
        progress(current)
    }

    // The steps the creation reported before it ended, applied before it leaves the list, so that its job's last
    // progress is its last step.
    private func settleSteps(of id: VirtualMachineID) async {
        reporters.removeValue(forKey: id)?.finish()
        await stepFollowers.removeValue(forKey: id)?.value
    }

    private func setRecord(_ record: MachineCreation) {
        activeCreations[record.id]?.record = record
    }

    private func perform(
        _ creation: MachineCreation, media: HandedSource?, resuming: Bool, progress: @escaping ImageProgress
    ) async throws -> MachineConfiguration {
        let id = creation.id
        do {
            let machine = try await make(creation, media: media, resuming: resuming, progress: progress)
            await settleSteps(of: id)
            activeCreations[id] = nil
            append(.created, for: id, name: machine.name, configuration: machine)
            return machine
        } catch {
            try await end(creation, after: error)
        }
    }

    // The worker goes first, so that neither a discard nor Resume meets it (ADR-0063). One the update stops records no
    // failure, so the next osmatesd goes on with it (ADR-0093 point 7).
    private func end(_ creation: MachineCreation, after error: any Error) async throws -> Never {
        let id = creation.id
        if records[id] != nil {
            setStep(.stopping, of: id)
        }
        await endInstallWorker(of: id, name: creation.name)
        records[id] = nil
        if pausedForUpdate.remove(id) != nil || error.isUpdatePending {
            let reason = (error as? ServiceError).map(\.description) ?? Self.pausedForUpdateReason
            let failure = ServiceError.updatePending(reason)
            activeCreations[id] = nil
            interrupt(creation, .failed(Explanation(code: failure.caseName, problem: reason, kind: .temporary)))
            throw failure
        }
        let isCancelled = error is CancellationError || Task.isCancelled
        if isCancelled {
            await library.discardCreation(id, removingPartial: deletedCreations.remove(id) != nil)
            thumbnails[id] = nil
            activeCreations[id] = nil
            append(.deleted, for: id, name: creation.name)
            throw CancellationError()
        }
        // A resume could only be refused again, so the creation goes and its name is free; the image stays cached
        // (ADR-0167).
        if case .secureBootNeedsSignedLoader? = error as? ServiceError {
            await library.discardCreation(id, removingPartial: false)
            thumbnails[id] = nil
            activeCreations[id] = nil
            append(.deleted, for: id, name: creation.name)
            throw error
        }
        await fail(creation, error)
        activeCreations[id] = nil
        throw error
    }

    // The record keeps the failure, so that the creation stays interrupted after osmatesd restarts. A handed file that
    // cannot install its system goes, and the creation waits for another (ADR-0104).
    private func fail(_ creation: MachineCreation, _ error: any Error) async {
        let explanation = Explanation(error)
        var failed = (try? await library.creations().first { $0.id == creation.id }) ?? creation
        let refusesTheFile =
            switch error as? ServiceError {
            case .installationMediaRefused?, .restoreImageRefused?: failed.installationFile != nil
            default: false
            }
        if refusesTheFile {
            await library.refuseInstallationFile(failed, explanation: explanation)
        } else {
            failed.failure = explanation
            try? await library.update(failed)
        }
        interrupt(creation, .failed(explanation))
    }

    private func make(
        _ creation: MachineCreation, media source: HandedSource?, resuming: Bool, progress: @escaping ImageProgress
    ) async throws -> MachineConfiguration {
        var creation = creation
        let template = try library.template(named: creation.request.image)
        // Another app's machine is read from the handed files until its disk is written (ADR-0117).
        if template.source == .otherApp {
            defer { source?.closeAll() }
            return try await library.finishImport(creation, source: source, progress: progress)
        }
        if let source, source.file == nil {
            source.closeAll()
            throw ServiceError.invalidSpecification("\(template.title) is made from one file.")
        }
        let media = source?.file
        if resuming, creation.phase == .install {
            await endInstallWorker(of: creation.id, name: creation.name)
            try await library.restage(creation)
        }
        // A disk image is read from the handed file until it is in the image cache (ADR-0090).
        if template.source == .diskImage {
            defer { try? media?.handle.close() }
            return try await library.finishLinuxCreation(creation, media: media, progress: progress)
        }
        if let media {
            // The descriptor goes once the file is staged, so that the volume it is on can be ejected.
            defer { try? media.handle.close() }
            if template.source != .cloudImage, !creation.mediaStaged {
                creation = try await library.receiveInstallationFile(media, for: creation, progress: progress)
                setRecord(creation)
            }
        }
        switch template.system {
        case .linux:
            // The person installs it in its window; the creation boots nothing (ADR-0204).
            if template.needsDisc {
                progress(.finishing)
                return try await library.finishLinuxISOCreation(creation)
            }
            if template.becomesTemplate {
                // A worker without a window boots the staged machine once: cloud-init sets it up, the seal empties what
                // each machine made from it takes of its own, and the guest turns itself off (ADR-0162).
                let (staged, _, setUp) = try await library.stageLinuxSetUp(creation, progress: progress)
                setRecord(staged)
                try await sealTemplate(with: setUp, progress: progress)
                return try await library.commitStagedTemplate(staged.id)
            }
            guard template.isDesktop || template.installer != nil else {
                return try await library.finishLinuxCreation(creation, progress: progress)
            }
            // A worker without a window boots the staged machine once; the set-up installs the desktop and turns the
            // machine off, or an installer installs the system, whose first boot ends through its agent (ADR-0136,
            // ADR-0156, ADR-0173).
            let (staged, machine, install) =
                template.installer == nil
                ? try await library.stageLinuxSetUp(creation, progress: progress)
                : try await library.stageLinuxInstall(creation, progress: progress)
            setRecord(staged)
            if let installer = template.installer, installer.finishesThroughItsAgent {
                try await installThroughAgent(with: install, installer: installer, progress: progress)
            } else {
                try await installDesktop(
                    with: install, showing: Self.firstDesktopStep(of: template), within: desktopLimit(of: template),
                    progress: progress)
            }
            try await library.commitStaged(machine)
            return machine
        case .macOS:
            if resuming, creation.phase == .xcode {
                // macOS is installed and set up: only the Xcode boot runs again (ADR-0179).
                await endInstallWorker(of: creation.id, name: creation.name)
                return try await finishXcodeTemplate(creation, progress: progress)
            }
            if resuming, creation.phase == .setUp {
                // macOS is installed: only the set-up boot runs again (ADR-0080).
                await endInstallWorker(of: creation.id, name: creation.name)
                let machine = try await library.stagedMachine(of: creation)
                guard let setUp = try await library.setUpSpec(for: creation, machine: machine) else {
                    throw ServiceError.installationFailed("\(host: creation.name)'s restore image provides no account.")
                }
                try await self.setUp(creation, with: setUp, progress: progress)
                if template.setsUpXcode {
                    return try await finishXcodeTemplate(creation, progress: progress)
                }
                let set = (try? await library.stagedMachine(of: creation)) ?? machine
                try await library.commitStaged(set)
                return set
            }
            // A worker installs macOS into the staged bundle and stops; from macOS 27 on, the set-up boot follows.
            let (staged, machine, install) = try await library.stageMacOS(creation, progress: progress)
            setRecord(staged)
            let setUp = try await library.setUpSpec(for: staged, machine: machine)
            try await self.install(
                "macOS", with: install, showing: .installingMacOS(fraction: 0),
                then: setUp == nil ? .finishing : .startingMacOS, progress: progress)
            var set = machine
            if let setUp {
                try await self.setUp(staged, with: setUp, progress: progress)
                if template.setsUpXcode {
                    return try await finishXcodeTemplate(staged, progress: progress)
                }
                // With what the guest did not set (ADR-0125).
                set = (try? await library.stagedMachine(of: staged)) ?? machine
            }
            try await library.commitStaged(set)
            return set
        case .windows:
            // Setup runs in the staged machine and shuts it down at the end, once every step of the first logon passed.
            let (staged, machine, install) = try await library.stageWindows(creation)
            setRecord(staged)
            defer { endFirstLogonReads(of: install.id) }
            try await self.install(
                "Windows", with: install, showing: .installingWindows, then: .finishing, progress: progress,
                afterStart: { try await self.waitForSetup(of: install, creation: staged) },
                failure: {
                    self.setupFailure(of: install, creation: staged) ?? self.firstLogonFailure(of: install.id)
                }, late: { self.firstLogonLate(of: install.id) })
            try await library.commitStaged(machine)
            return machine
        case .freeBSD:
            // The creation boots nothing: nuageinit sets the guest up at its first start (ADR-0207).
            return try await library.finishFreeBSDCreation(creation, progress: progress)
        }
    }

    // Goes on once the machine stopped by itself and the worker has exited, showing `next` meanwhile. `installed`
    // judges a stop the guest made by itself, or a guest still running `stopGrace` after it `finished`.
    private func install(
        _ system: String, with spec: VirtualMachineSpec, showing running: CreationStep, then next: CreationStep,
        opensWindow: Bool = true, within limit: Duration? = nil, progress: (CreationStep) -> Void,
        afterStart: () async throws -> Void = {}, failure: () -> ServiceError? = { nil },
        late: () -> String? = { nil }, finished: () -> Bool = { false }, stopGrace: Duration = .zero,
        installed: () throws -> Void = {}
    ) async throws {
        try await takePlace(for: spec, progress: progress)
        defer { releasePlace(of: spec.id) }
        try await runAgainOnceRefused(spec, progress: progress) {
            progress(running)
            // Each run empties the console log (ADR-0073).
            desktopReads[spec.id] = nil
            sealReads[spec.id] = nil
            _ = try await launch(
                spec, installation: MachineAssignment.Installation(), lock: library.workerLock(of: spec.id),
                opensWindow: opensWindow)
            try await afterStart()
            try await waitUntilInstalled(
                spec.id, system: system, within: limit, failure: failure, late: late, finished: finished,
                stopGrace: stopGrace, installed: installed)
        }
        try await endWorker(of: spec.id, name: spec.name, showing: next, progress: progress)
    }

    // The guest shows only a text console, and the creator's bar is the set-up's surface (ADR-0136).
    private func installDesktop(
        with spec: VirtualMachineSpec, showing first: CreationStep, within limit: Duration,
        progress: (CreationStep) -> Void
    ) async throws {
        defer { desktopReads[spec.id] = nil }
        try await install(
            "The desktop", with: spec, showing: first, then: .finishing, opensWindow: false, within: limit,
            progress: progress,
            failure: { self.desktopSetUpFailure(of: spec, progress: progress) },
            finished: { self.desktopSaidInstalled(spec.id) }, stopGrace: timing.desktopStopGrace,
            installed: { try self.desktopSetUpOutcome(of: spec, progress: progress) })
    }

    // The guest's own stop after its agent's `installed` ends the creation, not the installer's reboot (ADR-0173).
    private func installThroughAgent(
        with spec: VirtualMachineSpec, installer: LinuxInstaller, progress: (CreationStep) -> Void
    ) async throws {
        defer {
            desktopReads[spec.id] = nil
            endingFirstBoots.remove(spec.id)
        }
        try await install(
            installer.title, with: spec, showing: .installingLinux(installer: installer), then: .finishing,
            opensWindow: false, within: installerLimit(of: installer), progress: progress,
            failure: { self.installerFailure(of: spec, installer: installer) },
            installed: { try self.installerOutcome(of: spec, installer: installer) })
    }

    // The console at most once a second, as a desktop's set-up's: a failed line fails the creation with the guest's
    // words.
    private func installerFailure(of spec: VirtualMachineSpec, installer: LinuxInstaller) -> ServiceError? {
        guard desktopReadIsDue(spec.id) else { return nil }
        return desktopReport(of: spec).failure.map { Self.installerFailed(installer, $0) }
    }

    // The live system has no agent, so the first answer is the installed system's: it ends that boot once.
    private func installedSystemAnswered(_ id: VirtualMachineID) {
        guard records[id]?.installation != nil, let spec = records[id]?.spec,
            let script = installerFinishingThroughItsAgent(id)?.finishScript, endingFirstBoots.insert(id).inserted
        else { return }
        // After the steps the creation's task sent, which its reporter keeps in order.
        if let reporter = reporters[id] {
            reporter.yield(.finishing)
        } else {
            setStep(.finishing, of: id)
        }
        Task { await self.endFirstBoot(of: spec, running: script) }
    }

    // Tried again while the guest runs, as when its agent restarted; the console says why the script failed.
    private func endFirstBoot(of spec: VirtualMachineSpec, running script: String) async {
        let command = GuestCommand(
            ["/bin/sh", "-c", script], timeout: min(timing.installerSetUpTimeout, GuestCommand.maximumTimeout))
        while records[spec.id]?.status.state == .running, endingFirstBoots.contains(spec.id) {
            if (try? await run(command, in: spec.id, machine: spec.name)) != nil { return }
            try? await Task.sleep(for: Self.firstBootEndRetry)
        }
    }

    static let firstBootEndRetry = Duration.seconds(5)

    // Read to its end after the guest's own stop, which counts only after `installed`.
    private func installerOutcome(of spec: VirtualMachineSpec, installer: LinuxInstaller) throws {
        let report = desktopReport(of: spec, ending: true)
        if let failure = report.failure { throw Self.installerFailed(installer, failure) }
        guard report.installed else {
            throw ServiceError.installationFailed(
                "\(host: installer.title) stopped before its installation finished; the console log says how far.")
        }
    }

    private static func installerFailed(_ installer: LinuxInstaller, _ words: String) -> ServiceError {
        .installationFailed(
            "\(host: installer.title)'s installation said \(guest: words); the console log has what it printed.")
    }

    private func desktopLimit(of template: MachineTemplate?) -> Duration {
        template?.installer.map(installerLimit) ?? timing.desktopSetUpTimeout
    }

    // An installer that takes its packages from the distribution's mirrors has a desktop's limit (ADR-0204).
    private func installerLimit(of installer: LinuxInstaller) -> Duration {
        installer.downloadsPackages ? timing.desktopSetUpTimeout : timing.installerSetUpTimeout
    }

    // The console at most once a second: a new progress line shows, and a failed line fails the creation with the
    // guest's words (ADR-0136).
    private func desktopSetUpFailure(of spec: VirtualMachineSpec, progress: (CreationStep) -> Void) -> ServiceError? {
        guard desktopReadIsDue(spec.id) else { return nil }
        let report = desktopReport(of: spec)
        if let failure = report.failure { return Self.desktopSetUpFailed(failure) }
        show(report, of: spec.id, progress: progress)
        return nil
    }

    // Read to its end after the guest's own stop, which counts only after `installed`. The last progress lines can land
    // with `installed` between two reads, so the last one shows here.
    private func desktopSetUpOutcome(of spec: VirtualMachineSpec, progress: (CreationStep) -> Void) throws {
        let report = desktopReport(of: spec, ending: true)
        if let failure = report.failure { throw Self.desktopSetUpFailed(failure) }
        guard report.installed else {
            throw ServiceError.installationFailed(
                "The desktop's set-up stopped before it finished; the console log has what it printed.")
        }
        show(report, of: spec.id, progress: progress)
    }

    // As of the last read, which comes at most once a second.
    private func desktopSaidInstalled(_ id: VirtualMachineID) -> Bool {
        desktopReads[id]?.console.report.installed == true
    }

    private func show(_ report: DesktopSetUpReport, of id: VirtualMachineID, progress: (CreationStep) -> Void) {
        guard let shown = report.progress, shown != desktopReads[id]?.shown else { return }
        desktopReads[id]?.shown = shown
        progress(.installingDesktop(fraction: Double(shown) / 100))
    }

    private static func desktopSetUpFailed(_ words: String) -> ServiceError {
        .installationFailed("The desktop's set-up said \(guest: words); the console log has what it printed.")
    }

    private func desktopReadIsDue(_ id: VirtualMachineID) -> Bool {
        guard let at = desktopReads[id]?.at else { return true }
        return ContinuousClock.now - at >= Self.desktopReadInterval
    }

    // What the console says so far, read on from where the last read ended. `ending` reads after the guest's stop,
    // when a last line without its line break counts too.
    private func desktopReport(of spec: VirtualMachineSpec, ending: Bool = false) -> DesktopSetUpReport {
        var read = desktopReads[spec.id] ?? DesktopRead()
        read.at = ContinuousClock.now
        readConsole(of: spec, into: &read.console)
        if ending {
            read.console.end()
        }
        desktopReads[spec.id] = read
        return read.console.report
    }

    private struct DesktopRead {
        var at: ContinuousClock.Instant?
        // The progress the creation shows.
        var shown: Int?
        var console = ConsoleReading<DesktopSetUpReport>()
    }

    // Every byte the guest added since the last read, a piece at a time; the worker keeps a run's log within 64 MiB
    // (ADR-0073).
    private func readConsole<Report>(of spec: VirtualMachineSpec, into reading: inout ConsoleReading<Report>) {
        while true {
            let piece = library.console(of: spec, from: reading.offset, limit: Self.consolePiece)
            reading.read(piece)
            guard piece.bytes.count == Self.consolePiece else { return }
        }
    }

    private func sealTemplate(with spec: VirtualMachineSpec, progress: (CreationStep) -> Void) async throws {
        defer { sealReads[spec.id] = nil }
        try await install(
            "The template", with: spec, showing: .settingUpTemplate, then: .finishing, opensWindow: false,
            within: timing.templateSetUpTimeout, progress: progress,
            failure: { self.templateSealFailure(of: spec) }, installed: { try self.templateSealOutcome(of: spec) })
    }

    // A failed line fails the set-up with the guest's words at once; the guest turns itself off after it anyway.
    private func templateSealFailure(of spec: VirtualMachineSpec) -> ServiceError? {
        templateSealReport(of: spec).failure.map(Self.templateSealFailed)
    }

    private func templateSealOutcome(of spec: VirtualMachineSpec) throws {
        let report = templateSealReport(of: spec, ending: true)
        if let failure = report.failure { throw Self.templateSealFailed(failure) }
        guard report.sealed else {
            throw ServiceError.installationFailed(
                "The template's set-up stopped before it finished; the console log has what it printed.")
        }
    }

    private func templateSealReport(of spec: VirtualMachineSpec, ending: Bool = false) -> TemplateSealReport {
        var reading = sealReads[spec.id] ?? ConsoleReading()
        readConsole(of: spec, into: &reading)
        if ending {
            reading.end()
        }
        sealReads[spec.id] = reading
        return reading.report
    }

    private static func templateSealFailed(_ words: String) -> ServiceError {
        .installationFailed("The template's set-up said \(guest: words); the console log has what it printed.")
    }

    // A Linux catalog template whose set-up boot seals it (ADR-0162).
    private func sealsTemplate(_ creation: MachineCreation) -> Bool {
        let template = try? library.template(named: creation.request.image)
        return template?.becomesTemplate == true && template?.system == .linux
    }

    static let consolePiece = 64 << 10
    static let desktopReadInterval = Duration.seconds(1)

    // The boot after a macOS installation that makes the account and installs the guest agent (ADR-0080).
    private func setUp(
        _ creation: MachineCreation, with spec: VirtualMachineSpec, progress: (CreationStep) -> Void
    ) async throws {
        setRecord(try await library.beginSetUp(creation))
        try await takePlace(for: spec, progress: progress)
        defer { releasePlace(of: spec.id) }
        try await runAgainOnceRefused(spec, progress: progress) {
            progress(.startingMacOS)
            _ = try await launch(
                spec, installation: MachineAssignment.Installation(setUpStep: .startingMacOS),
                lock: library.workerLock(of: spec.id))
            try await waitUntilSetUp(spec.id)
        }
        try await endWorker(of: spec.id, name: spec.name, showing: .finishing, progress: progress)
    }

    // The boot after the set-up, without a window: Xcode, as the Mac has it now, copied in through a read-only share
    // for this boot alone, its first launch, the iOS Simulator and the screen kept on, then osmatesd's stop through
    // the agent. The machine joins the library as a template (ADR-0179).
    private func finishXcodeTemplate(_ creation: MachineCreation, progress: (CreationStep) -> Void) async throws
        -> MachineConfiguration
    {
        let creation = try await library.beginXcodeSetUp(creation)
        setRecord(creation)
        let machine = try await library.stagedMachine(of: creation)
        let xcode = try await library.xcodeApp(of: creation)
        let spec = await library.xcodeSetUpSpec(for: creation, machine: machine, xcode: xcode)
        xcodeBoots.insert(spec.id)
        defer {
            xcodeBoots.remove(spec.id)
            xcodeStops.remove(spec.id)
        }
        try await install(
            "Xcode", with: spec, showing: .copyingXcode, then: .finishing, opensWindow: false,
            within: timing.xcodeStopWait, progress: progress,
            afterStart: { try await self.setUpXcode(in: spec, user: machine.account.user, progress: progress) },
            installed: {
                guard self.xcodeStops.contains(spec.id) else {
                    throw ServiceError.installationFailed("macOS stopped before Xcode was set up.")
                }
            })
        try await library.recordXcode(xcode, of: creation.id)
        return try await library.commitStagedTemplate(creation.id)
    }

    private func setUpXcode(in spec: VirtualMachineSpec, user: String, progress: (CreationStep) -> Void)
        async throws
    {
        let source = try await xcodeShareInGuest(of: spec)
        try await waitForSignIn(of: user, in: spec)
        for step in try XcodeSetUp.steps(user: user, source: source) {
            progress(step.shown)
            let result: GuestCommandResult
            do {
                result = try await run(step.command, in: spec.id, machine: spec.name)
            } catch let cancelled as CancellationError {
                throw cancelled
            } catch {
                throw xcodeBootEnded(spec)
                    ?? ServiceError.installationFailed(
                        "\(host: step.name) did not run: \(host: String(describing: error))")
            }
            guard result.exitCode == 0, !result.timedOut else {
                throw ServiceError.installationFailed(
                    "\(host: step.name) failed: \(guest: SandboxScreen.failure(of: step.command, result))")
            }
        }
        xcodeStops.insert(spec.id)
        guard let control = records[spec.id]?.control else {
            throw xcodeBootEnded(spec) ?? ServiceError.installationFailed("macOS stopped before Xcode was set up.")
        }
        try await control.stop()
    }

    // The worker mounts the shares once the agent answers; the guest's path is the agent's.
    private func xcodeShareInGuest(of spec: VirtualMachineSpec) async throws -> String {
        try await pollXcodeBoot(spec, failing: "The guest did not mount Xcode's share") {
            guard let shares = try? await self.records[spec.id]?.control?.shares() else { return nil }
            return shares.first { $0.share.name == XcodeSetUp.shareName && $0.problem == nil }?.guestPath
        }
    }

    // Provisioning's automatic login signs the account in at each boot (ADR-0080); the account's steps need it.
    private func waitForSignIn(of user: String, in spec: VirtualMachineSpec) async throws {
        _ = try await pollXcodeBoot(spec, failing: "macOS did not sign \(user) in by itself") { () -> Bool? in
            guard case .session(let session)? = try? await self.guest(.sessionState, in: spec.id) else { return nil }
            return session.user == user && !session.showsLoginScreen ? true : nil
        }
    }

    private func pollXcodeBoot<Value>(
        _ spec: VirtualMachineSpec, failing reason: String, _ look: () async -> Value?
    ) async throws -> Value {
        let deadline = SuspendingClock.now + timing.xcodeBootWait
        while true {
            try Task.checkCancellation()
            if let ended = xcodeBootEnded(spec) { throw ended }
            if let value = await look() { return value }
            guard SuspendingClock.now < deadline else {
                throw ServiceError.installationFailed("\(host: reason) within \(host: timing.xcodeBootWait.spoken).")
            }
            try await Task.sleep(for: timing.xcodePoll)
        }
    }

    // Why the boot can't go on: a stop someone else asked, or a machine that stopped or failed by itself.
    private func xcodeBootEnded(_ spec: VirtualMachineSpec) -> ServiceError? {
        reapExitedWorkers()
        if let stopped = stopOnRequest(of: spec.id) { return .installationFailed(HostText(host: stopped)) }
        guard let record = records[spec.id] else {
            return .installationFailed("macOS stopped before Xcode was set up.")
        }
        guard record.status.state.isFinal else { return nil }
        return record.startError
            ?? .installationFailed(HostText(host: record.status.detail ?? "macOS stopped before Xcode was set up."))
    }

    // A worker the framework refused while one of osmatesd's macOS machines held a place ends, and its run waits at
    // the front of the line again (ADR-0104 point 10).
    private func runAgainOnceRefused(
        _ spec: VirtualMachineSpec, progress: (CreationStep) -> Void, _ run: () async throws -> Void
    ) async throws {
        defer { handedOn[spec.id] = nil }
        while true {
            do {
                return try await run()
            } catch is PlaceRefused {
                try await endWorker(of: spec.id, name: spec.name, showing: .waitingForMacOS, progress: progress)
                try await takePlace(for: spec, again: true, progress: progress)
            }
        }
    }

    private struct PlaceRefused: Error {}

    // The staged bundle joins the library only once its worker has exited.
    private func endWorker(
        of id: VirtualMachineID, name: String, showing next: CreationStep, progress: (CreationStep) -> Void
    ) async throws {
        progress(next)
        await endInstallWorker(of: id, name: name)
        records[id] = nil
        // A job cancelled while the worker exited discards the creation, as `vm create` says.
        try Task.checkCancellation()
    }

    // A start failure osmatesd worded from the worker's report, as a refused restore image, fails it as is (ADR-0104).
    // A guest still running `stopGrace` after it `finished` is judged as one that stopped, and the worker's end turns
    // it off.
    private func waitUntilInstalled(
        _ id: VirtualMachineID, system: String, within limit: Duration? = nil, failure: () -> ServiceError? = { nil },
        late: () -> String? = { nil }, finished: () -> Bool = { false }, stopGrace: Duration = .zero,
        installed: () throws -> Void = {}
    ) async throws {
        let stoppedItself = try await waitUntilStopped(
            id, within: limit ?? timing.installTimeout, late: late() ?? "\(system) was not installed in time.",
            failure: failure, finished: finished, grace: stopGrace
        ) { status in
            guard status.state == .stopped else {
                throw records[id]?.startError
                    ?? ServiceError.installationFailed(HostText(host: status.detail ?? "\(system) was not installed."))
            }
        }
        if !stoppedItself {
            update(id) { $0.detail = Self.stillRunning(after: stopGrace) }
        }
        try installed()
    }

    private static func stillRunning(after grace: Duration) -> String {
        "The guest did not turn itself off within \(grace.spoken) of saying it was installed, so osmatesd turns it off."
    }

    // The set-up's own stop counts once its worker reported the last step before it (ADR-0080). A start failure
    // osmatesd worded, as the framework's limit or a full volume, fails it as is (ADR-0104).
    private func waitUntilSetUp(_ id: VirtualMachineID) async throws {
        try await waitUntilStopped(id, within: timing.setUpTimeout, late: "macOS was not set up in time.") { status in
            guard status.state == .stopped else {
                throw records[id]?.startError
                    ?? ServiceError.installationFailed(
                        HostText(host: "macOS could not be set up: \(status.detail ?? "its machine failed.")"))
            }
            guard records[id]?.installation?.setUpStep == .finishing else {
                throw ServiceError.installationFailed("macOS stopped before its set-up finished.")
            }
        }
    }

    // Throws once cancelled, once its machine stopped other than by itself, and once `failure` says why. False when
    // the machine still runs `grace` after `finished` first said the guest is done; `limit` no longer counts then.
    @discardableResult
    private func waitUntilStopped(
        _ id: VirtualMachineID, within limit: Duration, late: @autoclosure () -> String,
        failure: () -> ServiceError? = { nil }, finished: () -> Bool = { false }, grace: Duration = .zero,
        outcome: (VirtualMachineStatus) throws -> Void
    ) async throws -> Bool {
        var running = Duration.zero
        var checked = SuspendingClock.now
        var finishedAt: Duration?
        while true {
            reapExitedWorkers()
            if let stopped = stopOnRequest(of: id) {
                throw ServiceError.installationFailed(HostText(host: stopped))
            }
            if let failure = failure() {
                throw failure
            }
            if records[id]?.waitsForPlace == true {
                throw PlaceRefused()
            }
            let status = records[id]?.status
            if let status, status.state.isFinal {
                try outcome(status)
                return true
            }
            let now = SuspendingClock.now
            if status?.state != .paused {
                running += now - checked
            }
            checked = now
            if finishedAt == nil, finished() {
                finishedAt = running
            }
            if let finishedAt {
                if running - finishedAt >= grace { return false }
            } else {
                guard running < limit else { throw ServiceError.installationFailed(HostText(host: late())) }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    // Why an installation failed once someone stopped its machine, whatever the machine reported then.
    private func stopOnRequest(of id: VirtualMachineID) -> String? {
        guard let record = records[id], record.status.state.isFinal, record.stopRequested else { return nil }
        if xcodeBoots.contains(id) {
            return xcodeStops.contains(id) ? nil : "macOS was stopped before Xcode was set up."
        }
        if record.installation?.setsUpMacOS == true {
            return "macOS was stopped before its set-up finished."
        }
        if let creation = activeCreations[record.spec.id]?.record, sealsTemplate(creation) {
            return "The template's set-up was stopped before it finished."
        }
        if let installer = installerFinishingThroughItsAgent(record.spec.id) {
            return "\(installer.title) was stopped before its installation finished."
        }
        return switch record.spec.system {
        case .windows?: "Windows was stopped before Setup finished."
        case .linux?: "The desktop's set-up was stopped before it finished."
        case .freeBSD?: "FreeBSD was stopped before its creation finished."
        case .macOS?, nil: "macOS was stopped before its installation finished."
        }
    }

    // A creation's worker that rejoined a restarted daemon goes on; an installed macOS then gets its set-up (ADR-0080).
    private func adoptInstall(_ creation: MachineCreation) {
        pendingInstalls.remove(creation.id)
        interruptions[creation.id] = nil
        let task = Task { try await self.finishAdoptedInstall(creation) }
        activeCreations[creation.id] = ActiveCreation(record: creation, step: workerStep(of: creation), task: task)
    }

    private func finishAdoptedInstall(_ creation: MachineCreation) async throws -> MachineConfiguration {
        let id = creation.id
        let progress: (CreationStep) -> Void = { self.setStep($0, of: id) }
        do {
            if creation.phase == .xcode {
                // Its steps were osmatesd's, which ended with it: the boot runs again from its start (ADR-0179).
                await endInstallWorker(of: id, name: creation.name)
                records[id] = nil
                return joinedLibrary(try await finishXcodeTemplate(creation, progress: progress))
            } else if creation.phase == .setUp {
                try await waitUntilSetUp(id)
                try await endWorker(of: id, name: creation.name, showing: .finishing, progress: progress)
                if setsUpXcode(creation) {
                    return joinedLibrary(try await finishXcodeTemplate(creation, progress: progress))
                }
            } else if installsMacOS(creation) {
                let setUp = try await library.setUpSpec(
                    for: creation, machine: library.stagedMachine(of: creation))
                try await waitUntilInstalled(id, system: "macOS")
                try await endWorker(
                    of: id, name: creation.name, showing: setUp == nil ? .finishing : .startingMacOS,
                    progress: progress)
                if let setUp {
                    try await self.setUp(creation, with: setUp, progress: progress)
                    if setsUpXcode(creation) {
                        return joinedLibrary(try await finishXcodeTemplate(creation, progress: progress))
                    }
                }
            } else if sealsTemplate(creation) {
                guard let spec = records[id]?.spec else {
                    throw ServiceError.installationFailed("The template's set-up stopped before it finished.")
                }
                // The same checks and limit as a set-up started here, counted again from the adoption (ADR-0162).
                defer { sealReads[id] = nil }
                try await waitUntilInstalled(
                    id, system: "The template", within: timing.templateSetUpTimeout,
                    failure: { self.templateSealFailure(of: spec) },
                    installed: { try self.templateSealOutcome(of: spec) })
                try await endWorker(of: id, name: creation.name, showing: .finishing, progress: progress)
                let template = try await library.commitStagedTemplate(creation.id)
                activeCreations[creation.id] = nil
                append(.created, for: creation.id, name: template.name, configuration: template)
                return template
            } else if let installer = installerFinishingThroughItsAgent(id) {
                guard let spec = records[id]?.spec else {
                    throw ServiceError.installationFailed(
                        "\(host: installer.title) stopped before its installation finished.")
                }
                defer {
                    desktopReads[id] = nil
                    endingFirstBoots.remove(id)
                }
                // An agent that answered before the restart is not announced again.
                if await records[id]?.control?.agentStatus().identity != nil {
                    installedSystemAnswered(id)
                }
                try await waitUntilInstalled(
                    id, system: installer.title, within: installerLimit(of: installer),
                    failure: { self.installerFailure(of: spec, installer: installer) },
                    installed: { try self.installerOutcome(of: spec, installer: installer) })
                try await endWorker(of: id, name: creation.name, showing: .finishing, progress: progress)
            } else if installsDesktop(creation) {
                guard let spec = records[id]?.spec else {
                    throw ServiceError.installationFailed("The desktop's set-up stopped before it finished.")
                }
                // The same checks, limit and grace as a set-up started here, counted again from the adoption
                // (ADR-0136).
                defer { desktopReads[id] = nil }
                let limit = desktopLimit(of: try? library.template(named: creation.request.image))
                try await waitUntilInstalled(
                    id, system: "The desktop", within: limit,
                    failure: { self.desktopSetUpFailure(of: spec, progress: progress) },
                    finished: { self.desktopSaidInstalled(id) }, stopGrace: timing.desktopStopGrace,
                    installed: { try self.desktopSetUpOutcome(of: spec, progress: progress) })
                try await endWorker(of: id, name: creation.name, showing: .finishing, progress: progress)
            } else {
                defer { endFirstLogonReads(of: id) }
                // An agent that answered before the restart is not announced again.
                if await records[id]?.control?.agentStatus().identity != nil {
                    readsTheFirstLogon(of: id)
                }
                try await waitUntilInstalled(
                    id, system: "Windows", failure: { self.firstLogonFailure(of: id) },
                    late: { self.firstLogonLate(of: id) })
                try await endWorker(of: id, name: creation.name, showing: .finishing, progress: progress)
            }
            return joinedLibrary(try await library.commitCreation(creation.id))
        } catch {
            try await end(creation, after: error)
        }
    }

    // An adopted creation's machine joins the library as one this osmatesd made does.
    private func joinedLibrary(_ machine: MachineConfiguration) -> MachineConfiguration {
        activeCreations[machine.id] = nil
        append(.created, for: machine.id, name: machine.name, configuration: machine)
        return machine
    }

    // The firmware boots Windows Setup from the answer disc once, and says on its console when it starts it or why it
    // could not; nothing is sent to the machine (ADR-0051).
    private func waitForSetup(of spec: VirtualMachineSpec, creation: MachineCreation) async throws {
        let deadline = SuspendingClock.now + timing.setupBootTimeout
        while WindowsInstallation.setupStart(in: library.console(of: spec, last: Self.maximumLog)) != .started {
            reapExitedWorkers()
            if let stopped = stopOnRequest(of: spec.id) {
                throw ServiceError.installationFailed(HostText(host: stopped))
            }
            if let failure = setupFailure(of: spec, creation: creation) {
                throw failure
            }
            // A worker that ended says why, as one that exited before it checked in does.
            if let status = records[spec.id]?.status, status.state.isFinal, let detail = status.detail {
                throw ServiceError.installationFailed(HostText(host: detail))
            }
            guard SuspendingClock.now < deadline, records[spec.id]?.status.state.isFinal == false else {
                throw ServiceError.installationFailed("The firmware did not start Windows Setup.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // Why the firmware could not start Windows Setup, once its console says so; a loader that fails after it started
    // returns to the firmware, which says that too. The file is the wrong one, as an ISO for x64 PCs is (ADR-0104).
    private func setupFailure(of spec: VirtualMachineSpec, creation: MachineCreation) -> ServiceError? {
        guard
            case .failed(let status) = WindowsInstallation.setupStart(
                in: library.console(of: spec, last: Self.maximumLog))
        else {
            return nil
        }
        return .installationMediaRefused(
            creation: creation.name, file: creation.installationFile?.name ?? "the installation file",
            .setupDidNotStart(status))
    }

    // Each step of the first logon that fails names itself in a record, which holds back Setup's shutdown; the agent
    // the first logon installs reads it as long as the machine runs (ADR-0072).
    private func readsTheFirstLogon(of id: VirtualMachineID) {
        guard let record = records[id], record.installation != nil, record.spec.system == .windows,
            firstLogonReads[id] == nil
        else { return }
        let (spec, interval, reads) = (record.spec, timing.firstLogonRead, UUID())
        firstLogonReads[id] = reads
        Task {
            while firstLogonReads[id] == reads, failedFirstLogons[id] == nil,
                records[id].map({ !$0.status.state.isFinal }) == true
            {
                if let result = try? await run(WindowsFirstLogon.readsTheRecord, in: id, machine: spec.name),
                    let step = WindowsFirstLogon.failedStep(in: result.standardOutput)
                {
                    // Not for a creation that ended while the read was out.
                    if firstLogonReads[id] == reads { failedFirstLogons[id] = step }
                    return
                }
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func firstLogonFailure(of id: VirtualMachineID) -> ServiceError? {
        failedFirstLogons[id].map {
            .installationFailed(HostText(host: "Windows' first logon could not \($0.task), so Setup did not finish."))
        }
    }

    // A first logon whose agent did not install has no record to read, so its creation fails at the limit.
    private func firstLogonLate(of id: VirtualMachineID) -> String? {
        firstLogonReads[id] == nil
            ? "Windows was not installed in time: the guest agent its first logon installs never answered." : nil
    }

    private func endFirstLogonReads(of id: VirtualMachineID) {
        firstLogonReads[id] = nil
        failedFirstLogons[id] = nil
    }

    static let pausedForUpdateReason = "osmatesd stopped it for OSMates' update; the next osmatesd goes on with it."

    // MARK: - A creation's worker (ADR-0063)

    private func endInstallWorker(of id: VirtualMachineID, name: String) async {
        endingInstalls.insert(id)
        defer { endingInstalls.remove(id) }
        records[id]?.isEnding = true
        // In a task of its own: a cancelled creation's task would end every sleep at once.
        await Task { await self.endWorkers(of: id, name: name) }.value
    }

    private func endWorkers(of id: VirtualMachineID, name: String) async {
        var ended: Int32?
        if let record = records[id], let worker = record.launched ?? record.status.workerProcessIdentifier,
            launcher.isRunning(worker)
        {
            ended = worker
            await end(worker, of: record, name: name)
        }
        if let holder = await library.installWorker(of: id), holder != ended, launcher.isRunning(holder) {
            await forceQuit(
                holder, of: id, name: name,
                because: "osmatesd force-quit a worker that still held \(name)'s staged files.")
        }
    }

    // A worker without a session cannot be asked, and one that does not turn its machine off is not waited for.
    private func end(_ worker: Int32, of record: Record, name: String) async {
        let id = record.spec.id
        let forced = "osmatesd force-quit the worker, which"
        guard let control = record.control else {
            return await forceQuit(worker, of: id, name: name, because: "\(forced) had not checked in.")
        }
        if !record.status.state.isFinal, let failure = await powerOff(control) {
            return await forceQuit(worker, of: id, name: name, because: "\(forced) \(failure)")
        }
        let stopped = records[id]?.stoppedAt ?? .now
        guard await !waitForExit(of: worker, until: stopped + timing.workerExit) else { return }
        let limit = timing.workerExit.spoken
        await forceQuit(
            worker, of: id, name: name, because: "\(forced) had not exited \(limit) after its machine stopped.")
    }

    // Only a force-quit that acted is recorded: a worker that exited meanwhile ended by itself.
    private func forceQuit(_ worker: Int32, of id: VirtualMachineID, name: String, because reason: String) async {
        guard await forceQuit(worker) else { return }
        if records[id] != nil {
            update(id) { status in
                status.state = .stopped
                status.detail = reason
            }
        } else {
            append(.state(.stopped, detail: reason), for: id, name: name)
        }
    }

    // Only an agent's session is bound to; its gate turns that into the session's process (ADR-0143).
    public func cloneMachine(_ request: CloneRequest) async throws -> MachineDetails {
        guard !request.boundToSession else {
            throw ServiceError.invalidInput(
                "Only an agent's session binds a clone to itself; name the owner's process.")
        }
        return MachineDetails(try await cloneMachine(request, ownedByRun: false))
    }

    // A throwaway run's clone is owned by this osmatesd, whose end is the run's end; nothing watches it here, as the
    // run ends it (ADR-0124 point 9). No client can ask for that.
    func cloneMachine(_ request: CloneRequest, ownedByRun: Bool) async throws -> MachineConfiguration {
        var request = request.applyingPreset
        let source: MachineConfiguration
        if let name = request.source {
            source = try await library.machine(named: name)
        } else {
            source = try await agentTemplate()
            request.source = source.name
        }
        // What the request names that the organization forbids (ADR-0195), and a source that is not one of its images
        // (ADR-0197).
        let managed = try await policy.managedPolicy()
        if let key = managed.refusal(of: request) ?? managed.refusal(ofMachineFrom: source) {
            throw ServiceError.managed(key, managed)
        }
        // A clone's first start is from its disk, so a sandbox's filter has its policy from the first frame
        // (ADR-0086 decision 1).
        if let preset = request.preset {
            if preset == .agentSandbox {
                try await editions.require(.agentSandbox, .add)
            }
            do {
                request.egress = try preset.egress(from: source.egressPolicy, requested: request.egress)
            } catch {
                throw ServiceError.agentSandbox(machine: request.name, refused: error)
            }
        }
        // A clone is a new machine: its network access, the source's or a preset's, within the organization's from its
        // first start (ADR-0195).
        let inherited = request.egress ?? source.egressPolicy
        if managed.refusal(of: inherited) != nil {
            request.egress = managed.narrowed(inherited)
        }
        try refuseWhileBusy(source.id, name: source.name)
        try await refuseHeldElsewhere(source)
        var owner: MachineOwner?
        if ownedByRun {
            owner =
                processes.owner(identity.processIdentifier)
                ?? MachineOwner(processIdentifier: identity.processIdentifier, startedAt: identity.startedAt)
        } else if let process = request.ownerProcess {
            guard let found = processes.owner(process) else {
                throw ServiceError.invalidSpecification("Process \(process), the clone's owner, is not running.")
            }
            owner = found
        }
        try await library.checkRoom(.clone, for: source)
        try refuseWhileBusy(source.id, name: source.name)
        let clone: MachineConfiguration
        if let name = request.snapshot {
            let snapshot = try await library.snapshot(named: name, of: source)
            clone = try await namingCreations {
                try await library.clone(
                    source, files: library.snapshotFiles(snapshot, of: source), snapshot: snapshot,
                    as: request.name, isEphemeral: request.isEphemeral, owner: owner, ownedByRun: ownedByRun,
                    clipboard: request.clipboard,
                    shares: request.shares, creator: request.creator,
                    preset: request.preset, recording: request.recording, muted: request.muted,
                    egress: request.egress, keepsDisc: request.keepsDisc != false,
                    keepsIdentifier: request.keepsIdentifier, sharesSourceAccess: request.sharesSourceAccess)
            }
        } else if isActive(source.id) {
            // A running machine's disks are cloned as for a snapshot: once its agent, if it answers, has written the
            // guest's cached data to them, and while its vCPUs are paused.
            let control = try runningMachine(source.id)
            let staged = UUID()
            let files = library.stagedClone(of: source, staged)
            do {
                clone = try await namingCreations {
                    try await library.clone(
                        source, files: files, snapshot: nil, as: request.name, isEphemeral: request.isEphemeral,
                        owner: owner, ownedByRun: ownedByRun, clipboard: request.clipboard, shares: request.shares,
                        creator: request.creator,
                        preset: request.preset, recording: request.recording, muted: request.muted,
                        egress: request.egress, keepsDisc: request.keepsDisc != false,
                        keepsIdentifier: request.keepsIdentifier, sharesSourceAccess: request.sharesSourceAccess,
                        staging: { _ = try await control.snapshot(into: files.url, includingMemory: false) })
                }
            } catch {
                await library.discardStagedClone(of: source, staged)
                throw error
            }
            await library.discardStagedClone(of: source, staged)
        } else {
            clone = try await namingCreations {
                try await library.clone(
                    source, files: nil, snapshot: nil, as: request.name, isEphemeral: request.isEphemeral,
                    owner: owner, ownedByRun: ownedByRun, clipboard: request.clipboard, shares: request.shares,
                    creator: request.creator,
                    preset: request.preset, recording: request.recording, muted: request.muted,
                    egress: request.egress, keepsDisc: request.keepsDisc != false,
                    keepsIdentifier: request.keepsIdentifier, sharesSourceAccess: request.sharesSourceAccess)
            }
        }
        if let owner, !ownedByRun {
            watch(owner, of: clone.id)
        }
        countLayout(of: clone)
        append(.created, for: clone.id, name: clone.name, configuration: clone)
        return clone
    }

    // Without its network for this run only: the configuration keeps it (ADR-0078). A change of its hardware is
    // recorded before the start reads it, or finds the machine running. A machine started from a spec file is not
    // checked for room: tests run those on small volumes of their own (ADR-0073).
    // A machine an update marked resumes or starts as any other; memory the update saved that does not load is discarded
    // and the machine starts from its disk (ADR-0093 point 10). The mark goes once the launch is made.
    // A machine's first start on another version of OSMates saves it first, once the start's own refusals are made, and
    // the build is recorded after (ADR-0094).
    // A macOS machine past the framework's two, and any machine past the machines the edition runs at once, is refused
    // once those refusals are made, before anything is saved, or waits in line; one the line hands a place to runs its
    // whole start again (ADR-0104, ADR-0164). An update's bring-back takes back the place the update took away.
    // A macOS machine whose hardware model this Mac does not run is refused after the already-running refusal, before
    // the hold of another build, the update gate, the room check, the snapshot of ADR-0094, a place and the line
    // (ADR-0132). One with the machine identifier of a macOS machine that holds a place is refused as it would take
    // its own, and never waits in line (ADR-0176).
    public func startMachine(named name: String, options: StartOptions) async throws -> VirtualMachineStatus {
        try await startMachine(named: name, options: options, handedOn: false)
    }

    // A firmware update's boots: without a window, a driver pass or ADR-0094's snapshot, which the update's own
    // snapshot holds the state of, and refused when the machine cannot run now rather than queued (ADR-0172).
    func startForFirmwareUpdate(_ machine: MachineConfiguration, job: JobID) async throws -> VirtualMachineStatus {
        try await startMachine(
            named: machine.id.description, options: StartOptions(opensWindow: false), handedOn: false,
            firmwareUpdate: job)
    }

    private func startMachine(
        named name: String, options: StartOptions, handedOn: Bool, firmwareUpdate: JobID? = nil
    ) async throws -> VirtualMachineStatus {
        let id = try await library.machine(named: name).id
        cancelGuestRestart(id)
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        var machine = try await library.machine(named: name)
        if !handedOn, firmwareUpdate == nil, let waiting = waitingStatus(of: machine) {
            return waiting
        }
        try refuseWhileBusy(machine.id, name: machine.name, except: firmwareUpdate)
        try Self.refuseTemplate(machine)
        try library.checkLimits(of: machine)
        if isActive(machine.id) {
            throw ServiceError.alreadyRunning(machine.id)
        }
        try Self.refuse(options, of: machine)
        try await library.checkHardware(of: machine)
        try await refuseHeldElsewhere(machine)
        // A run of this osmatesd's: no worker of an earlier one rejoins it.
        ownerGone.remove(machine.id)
        try await gate.allowLaunch()
        try await library.checkRoom(.start, for: machine)
        try refuseWhileBusy(machine.id, name: machine.name, except: firmwareUpdate)
        let marked = await library.afterUpdate(of: machine)
        var plan = try await startPlan(machine, options: options, marked: marked)
        let isMacOS = machine.operatingSystem == .macOS
        if handedOn {
            let foreignMacOS = isMacOS ? await foreignPlaces(.macOS, besides: machine.id) : [:]
            if isMacOS, let running = identifierHolder(of: machine.id, foreign: foreignMacOS) {
                throw ServiceError.machineIdentifierInUse(machine: machine.name, running: running)
            }
            reservedPlaces[machine.id] = Place(name: machine.name, isMacOS: isMacOS)
        } else if let refusal = await takePlace(
            for: machine.id, name: machine.name, isMacOS: isMacOS, canWait: firmwareUpdate == nil,
            pastEdition: marked != nil)
        {
            guard options.queue, firmwareUpdate == nil, Self.waitsInLine(refusal) else { throw refusal }
            return enqueueStart(machine, options: options, waitingFor: refusal)
        }
        defer { releasePlace(of: machine.id) }
        let savedFirst = firmwareUpdate == nil ? try await saveBeforeFirstStart(machine, resuming: plan) : nil
        if savedFirst != nil {
            // A revert takes no turn, so one may have ended during the snapshot, with other disks and no suspension.
            try refuseWhileBusy(machine.id, name: machine.name)
            machine = try await library.machine(named: name)
            plan = try await startPlan(machine, options: options, marked: marked)
        }
        var drivers =
            firmwareUpdate == nil
            ? try await saveBeforeDrivers(machine, plan, options: options, savedFirst: savedFirst?.snapshot) : nil
        if let taken = drivers, taken.snapshot.id != savedFirst?.snapshot.id {
            try refuseWhileBusy(machine.id, name: machine.name)
            machine = try await library.machine(named: name)
            plan = try await startPlan(machine, options: options, marked: marked)
            // A revert that ended during the snapshot may have brought the set: the snapshot stays, the pass goes.
            if !driversDue(machine, plan, options: options) {
                drivers = nil
            }
        }
        // One not recorded saves the machine again at its next start.
        try? await library.recordBuild(of: machine.id)
        let status = try await start(
            machine, plan, options: options, marked: marked, savedFirst: savedFirst?.sentence,
            drivers: drivers.map(Self.pass), firmwareUpdate: firmwareUpdate)
        if marked != nil {
            await library.removeAfterUpdate(of: machine)
        }
        return status
    }

    private enum StartPlan {
        case resume(Suspension)
        // Memory the update saved whose record this build cannot read (ADR-0093 point 10).
        case discardUpdatesMemory(reason: String)
        case boot
    }

    // What the start does with a suspension, with its refusals, before anything changes: memory the person saved that
    // cannot be read, and a run without the network the machine was suspended with.
    private func startPlan(_ machine: MachineConfiguration, options: StartOptions, marked: AfterUpdate?) async throws
        -> StartPlan
    {
        switch await library.suspension(of: machine) {
        case nil:
            return .boot
        case .saved(let suspension) where machine.engine == .virtualization && suspension.discController == nil:
            if marked?.action == .resume {
                return .discardUpdatesMemory(reason: Self.noDiscController)
            }
            throw ServiceError.suspensionUnreadable(machine.name, reason: Self.noDiscController)
        case .saved(let suspension):
            if options.withoutNetwork, !suspension.withoutNetwork, machine.network != nil {
                throw ServiceError.invalidInput(
                    "\(machine.name) is suspended with its network, and resumes with it unless its saved memory is "
                        + "discarded first.")
            }
            if options.basicDisplay {
                throw ServiceError.invalidInput(
                    "\(machine.name) is suspended with its virtio GPU, and resumes with it unless its saved memory is "
                        + "discarded first.")
            }
            if options.installsDrivers {
                throw ServiceError.invalidInput(
                    "\(machine.name) is suspended; its drivers install when it boots, after its saved memory is "
                        + "discarded.")
            }
            return .resume(suspension)
        case .unreadable(let reason) where marked?.action == .resume:
            return .discardUpdatesMemory(reason: reason)
        case .unreadable(let reason):
            throw ServiceError.suspensionUnreadable(machine.name, reason: reason)
        }
    }

    // Disk-only, as the session's: memory only when the policy saves it and the start resumes a suspension, whose
    // memory is cloned. A snapshot that fails refuses the start, and the build stays unrecorded (ADR-0094).
    private func saveBeforeFirstStart(_ machine: MachineConfiguration, resuming plan: StartPlan) async throws
        -> (snapshot: SnapshotRecord, sentence: String)?
    {
        guard let build, let earlier = machine.buildBefore(build) else { return nil }
        var includingMemory = false
        if case .resume = plan {
            includingMemory = machine.snapshotPolicy.includesMemory
        }
        let snapshot: SnapshotRecord
        do {
            snapshot = try await takeSnapshot(
                of: machine, origin: .beforeUpdate(from: earlier, to: build), includingMemory: includingMemory)
        } catch {
            let refusal =
                "\(machine.name) did not start: OSMates \(build.version) saves a machine before its first start on "
                + "another version, and could not: "
                + ((error as? ServiceError)?.description ?? String(describing: error))
            append(.automaticSnapshotFailed(reason: refusal), for: machine.id, name: machine.name)
            throw ServiceError.snapshotFailed(refusal)
        }
        return (snapshot, "Saved as snapshot \"\(snapshot.name)\" first.")
    }

    // The basic display and the drivers are a Windows machine's on the engine; a throwaway clone may run on the basic
    // display, and installs nothing (ADR-0114).
    private static func refuse(_ options: StartOptions, of machine: MachineConfiguration) throws {
        guard options.basicDisplay || options.installsDrivers else { return }
        if options.basicDisplay, options.installsDrivers {
            throw ServiceError.invalidInput("A start on the basic display installs no drivers.")
        }
        guard machine.engine == .hypervisor, machine.operatingSystem == .windows else {
            let runs = "\(machine.name) runs on \(machine.engine.spoken)"
            let refusal =
                switch (options.basicDisplay, machine.engine) {
                case (true, .virtualization): "\(runs), which has no basic display to start on."
                case (true, .hypervisor): "\(runs); only a Windows machine there has a basic display to start on."
                case (false, _): "\(runs); only a Windows machine on OSMates' engine gets the app's Windows drivers."
                }
            throw ServiceError.invalidInput(refusal)
        }
        if options.installsDrivers, machine.isEphemeral {
            throw ServiceError.invalidInput(
                "\(machine.name) is a throwaway clone, which installs no drivers: it is deleted when it stops.")
        }
    }

    // A library Windows machine on the engine that boots its disk with its virtio GPU, whose record names another set or
    // none and that a revert did not take the set from, or whose start asks (ADR-0114).
    private func driversDue(_ machine: MachineConfiguration, _ plan: StartPlan, options: StartOptions) -> Bool {
        guard machine.engine == .hypervisor, machine.operatingSystem == .windows, !machine.isEphemeral else {
            return false
        }
        if case .resume = plan { return false }
        return WindowsDriverSet.current.isDue(
            record: machine.windowsDrivers, undone: machine.windowsDriversUndone, forced: options.installsDrivers,
            basicDisplay: options.basicDisplay)
    }

    // After ADR-0094's snapshot, which serves when the start took one. A snapshot that fails leaves an automatic start
    // without the drivers, and refuses one that asked for them (ADR-0114).
    private func saveBeforeDrivers(
        _ machine: MachineConfiguration, _ plan: StartPlan, options: StartOptions, savedFirst: SnapshotRecord?
    ) async throws -> (snapshot: SnapshotRecord, set: WindowsDriverSet)? {
        guard driversDue(machine, plan, options: options) else { return nil }
        let set = WindowsDriverSet.current
        if let savedFirst {
            return (savedFirst, set)
        }
        do {
            let snapshot = try await takeSnapshot(
                of: machine, origin: .beforeDrivers(set: set.name, at: .now), includingMemory: false)
            return (snapshot, set)
        } catch {
            let reason = (error as? ServiceError)?.description ?? String(describing: error)
            let failure =
                "OSMates saves \(machine.name) before it installs Windows drivers \(set.name), and could not: \(reason)"
            append(.automaticSnapshotFailed(reason: failure), for: machine.id, name: machine.name)
            guard !options.installsDrivers else {
                throw ServiceError.snapshotFailed("\(machine.name) did not start: \(failure)")
            }
            append(
                .windowsDriversNotInstalled(reason: "the snapshot before them failed: \(reason)", retries: true),
                for: machine.id, name: machine.name)
            return nil
        }
    }

    private static func pass(_ drivers: (snapshot: SnapshotRecord, set: WindowsDriverSet)) -> WindowsDriverPass {
        WindowsDriverPass(
            set: drivers.set.id, name: drivers.set.name, snapshot: drivers.snapshot.id,
            snapshotName: drivers.snapshot.name)
    }

    // A suspended machine resumes as it was saved: its seed stays, and its network, tools share, Rosetta and sound as the
    // save had them (ADR-0064, ADR-0093 point 13, ADR-0134, ADR-0144 point 8).
    private func start(
        _ machine: MachineConfiguration, _ plan: StartPlan, options: StartOptions, marked: AfterUpdate?,
        savedFirst: String?, drivers: WindowsDriverPass?, firmwareUpdate: JobID? = nil
    ) async throws -> VirtualMachineStatus {
        switch plan {
        case .boot:
            return try await coldStart(
                machine, options: options, marked: marked, savedFirst: savedFirst, drivers: drivers,
                firmwareUpdate: firmwareUpdate)
        case .discardUpdatesMemory(let reason):
            try await library.discardSuspension(of: machine)
            noteSuspensionDiscarded(machine.id, name: machine.name)
            let note =
                "Its memory, saved by OSMates \(marked?.version ?? "") for the update, cannot be read by "
                + "OSMates \(build?.version ?? identity.version): \(reason.hasSuffix(".") ? reason : reason + ".") "
                + "The machine started from its disk instead."
            return try await coldStart(
                machine, options: options, startNote: note, marked: marked, savedFirst: savedFirst, drivers: drivers)
        case .resume(let suspension):
            var spec = try await library.startSpec(for: machine)
            spec.savedState = .suspension
            if suspension.withoutNetwork {
                spec.network = nil
            }
            if spec.guestTools != nil {
                spec.setGuestTools(suspension.guestTools ?? true)
                await resetAnswerInRun(of: machine)
            }
            spec.rosetta = suspension.rosetta
            spec.discController = suspension.discController
            return try await launch(
                spec, installation: nil, lock: library.machineLock(of: machine.id), opensWindow: options.opensWindow,
                startNote: "Resumed from memory saved \(suspension.savedAt.formatted(.iso8601)).", afterUpdate: marked,
                savedFirst: savedFirst, savedSound: suspension.frameworkSound)
        }
    }

    // A boot from the disk is a new run: a Linux machine's seed gets the current agent, and a macOS machine the tools
    // share only after a run whose agent never answered (ADR-0093 point 13). A Windows machine may run on its basic
    // display, and its worker installs the driver set a start's snapshot came before (ADR-0114).
    private func coldStart(
        _ machine: MachineConfiguration, options: StartOptions, startNote: String? = nil, marked: AfterUpdate? = nil,
        savedFirst: String? = nil, drivers: WindowsDriverPass? = nil, firmwareUpdate: JobID? = nil
    ) async throws -> VirtualMachineStatus {
        try await refreshSeed(of: machine)
        var spec = try await library.startSpec(for: machine)
        if options.withoutNetwork {
            spec.network = nil
        }
        if options.basicDisplay {
            spec.basicDisplay = true
        }
        spec.windowsDriverPass = drivers
        await resetAnswerInRun(of: machine)
        return try await launch(
            spec, installation: nil, lock: library.machineLock(of: machine.id), opensWindow: options.opensWindow,
            startNote: startNote, afterUpdate: marked, savedFirst: savedFirst, firmwareUpdate: firmwareUpdate)
    }

    // An imported machine's account, and a clone's made before its first sign-in, is the first user its agent reports
    // signed in, once, when it is a user name of its system's (ADR-0117, ADR-0147 point 3).
    private func fillAccount(of id: VirtualMachineID, with user: String) async {
        guard let machine = await library.machine(id: id), machine.account.user.isEmpty,
            machine.operatingSystem.acceptsImportedAccount(user)
        else { return }
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        _ = try? await library.recordAccountUser(user, of: id)
        endTurn(turn)
    }

    // Every launch of a machine that carries first-run tools begins a run, which its agent's answer then marks
    // (ADR-0093 point 13, ADR-0117).
    private func resetAnswerInRun(of machine: MachineConfiguration) async {
        guard machine.carriesGuestTools, machine.agentAnsweredInLastRun != false else { return }
        _ = try? await library.recordAgentAnsweredInLastRun(false, of: machine.id)
    }

    // The worker saves the machine and turns it off; its report of the suspension comes before the worker ends
    // (ADR-0064). A throwaway clone has no place for it, and neither has an installation.
    public func suspendMachine(named name: String) async throws -> VirtualMachineStatus {
        let (configuration, record) = try await lookUp(name)
        guard let id = configuration?.id ?? record?.status.id else { throw ServiceError.noSuchMachine(name) }
        cancelGuestRestart(id)
        let machineName = configuration?.name ?? record?.status.name ?? name
        if let configuration, try await endForeign(id, .suspend) {
            return await status(of: configuration)
        }
        if let configuration {
            try refuseWhileBusy(id, name: machineName)
            if configuration.isEphemeral {
                throw ServiceError.cannotSuspend(machineName, reason: "a temporary machine ends when it stops")
            }
            if await isSuspended(configuration) {
                return await status(of: configuration)
            }
            try await library.checkRoom(.memory, for: configuration)
        }
        let control = try await startedMachine(id, allowingPaused: true)
        guard records[id]?.installation == nil, records[id]?.spec.suspension != nil else {
            throw ServiceError.cannotSuspend(machineName, reason: "it has no place to save its memory")
        }
        await keepFinalThumbnail(of: id)
        _ = try await control.suspend()
        _ = try await waitUntilFinal(id, timeout: Self.suspendReportWait)
        if let configuration {
            return await status(of: configuration)
        }
        return records[id]?.status ?? VirtualMachineStatus(id: id, name: machineName, state: .suspended)
    }

    static let suspendReportWait = Duration.seconds(10)

    private func refreshSeed(of machine: MachineConfiguration) async throws {
        if isActive(machine.id) {
            throw ServiceError.alreadyRunning(machine.id)
        }
        try await library.refreshSeed(of: machine)
    }

    public func setMachineBackups(included: Bool) async throws {
        try await library.setMachineBackups(included: included)
    }

    public func deleteMachine(named name: String) async throws {
        if let creation = try await library.creation(named: name) {
            return try await delete(creation)
        }
        let machine = try await library.machine(named: name)
        cancelGuestRestart(machine.id)
        try await remove(machine)
    }

    // A creation that joined the library before the delete reached it goes as a machine.
    private func delete(_ creation: MachineCreation) async throws {
        let id = creation.id
        if let task = activeCreations[id]?.task {
            deletedCreations.insert(id)
            defer { deletedCreations.remove(id) }
            task.cancel()
            if let machine = try? await task.value {
                return try await remove(machine)
            }
            guard try await library.creation(named: creation.name)?.id == id else { return }
        }
        // Marked before the first wait, so that a rejoin or a resume meanwhile finds it going.
        guard !deleting.contains(id) else { throw ServiceError.machineBeingDeleted(creation.name) }
        deleting.insert(id)
        await endInstallWorker(of: id, name: creation.name)
        records[id] = nil
        activeCreations[id] = nil
        interruptions[id] = nil
        pendingInstalls.remove(id)
        thumbnails[id] = nil
        agentWaitsEnded.remove(id)
        let discarded = await library.discardCreation(id, removingPartial: true)
        deleting.remove(id)
        guard discarded else {
            if let machine = try await library.machines().first(where: { $0.id == id }) {
                try await remove(machine)
            }
            return
        }
        append(.deleted, for: id, name: creation.name)
    }

    // MARK: - Snapshots (ADR-0013, ADR-0079)

    // The person's, from the app or the command line.
    public func createSnapshot(of name: String, named snapshotName: String?, includingMemory: Bool) async throws
        -> SnapshotRecord
    {
        try await createSnapshot(of: name, named: snapshotName, includingMemory: includingMemory, origin: .manual)
    }

    // An agent's, which retention keeps by the policy's Keep, and which needs the room a program's in the guest does.
    public func createSnapshot(of name: String, named snapshotName: String?, includingMemory: Bool, by client: String)
        async throws -> SnapshotRecord
    {
        try await createSnapshot(
            of: name, named: snapshotName, includingMemory: includingMemory, origin: .agent(client: client))
    }

    // The person's, by `osmates code`, which retention keeps by the policy's Keep (ADR-0163).
    public func snapshotCodeSession(of name: String, agent: CodingAgent) async throws -> SnapshotRecord {
        let machine = try await library.machine(named: name)
        // Memory is saved only of a running machine, or cloned from a suspended one's.
        var memory = machine.snapshotPolicy.includesMemory
        if memory, !isActive(machine.id) {
            memory = await isSuspended(machine)
        }
        return try await takeSnapshot(
            of: machine, origin: .codeSession(agent: agent, at: .now), includingMemory: memory)
    }

    private func createSnapshot(
        of name: String, named snapshotName: String?, includingMemory: Bool, origin: SnapshotOrigin
    ) async throws -> SnapshotRecord {
        let machine = try await library.machine(named: name)
        if let snapshotName {
            try await library.checkFreeName(snapshotName, of: machine)
        }
        return try await takeSnapshot(
            of: machine, origin: origin, named: snapshotName, includingMemory: includingMemory)
    }

    public func takeSnapshot(
        of machine: MachineConfiguration, origin: SnapshotOrigin, named snapshotName: String? = nil,
        includingMemory: Bool
    ) async throws -> SnapshotRecord {
        try await takeSnapshot(
            of: machine, origin: origin, named: snapshotName, includingMemory: includingMemory, excepting: nil)
    }

    // `firmware`, when given, is the record of the firmware.fd the snapshot holds, which the caller checked against
    // the file's digest; else config.json's stands for it.
    func takeSnapshot(
        of machine: MachineConfiguration, origin: SnapshotOrigin, named snapshotName: String? = nil,
        includingMemory: Bool, excepting job: JobID?, firmware: FirmwareRecord?? = nil
    ) async throws -> SnapshotRecord {
        try refuseWhileBusy(machine.id, name: machine.name, except: job)
        try Self.refuseTemplate(machine)
        if !isActive(machine.id) {
            try await refuseHeldElsewhere(machine)
        }
        // A suspended machine's memory is cloned, which takes no room until either copy changes (ADR-0064).
        let isSuspended = await isSuspended(machine)
        let savesMemory = includingMemory && !isSuspended
        try await library.checkRoom(savesMemory ? .memory : .snapshot, for: machine)
        if origin.kind == .agent,
            let refusal = try await library.snapshotRoom(for: machine, memory: savesMemory).refusal(
                of: machine.name, by: .agent)
        {
            throw ServiceError.snapshotFailed(refusal)
        }
        try refuseWhileBusy(machine.id, name: machine.name, except: job)
        return try await snapshot(
            of: machine, origin: origin, named: snapshotName, includingMemory: includingMemory, firmware: firmware)
    }

    // Every snapshot records the hardware it was taken with and keeps the screen as best it can: a running machine's
    // display right before, else the machine's newest screen, which the store clones. A running machine's hardware is
    // its run's, which a change recorded meanwhile does not alter. Retention that follows an automatic snapshot leaves
    // it in place if it fails (ADR-0079).
    private func snapshot(
        of machine: MachineConfiguration, origin: SnapshotOrigin, named snapshotName: String?, includingMemory: Bool,
        firmware: FirmwareRecord?? = nil
    ) async throws -> SnapshotRecord {
        let current = try await library.machines().first { $0.id == machine.id } ?? machine
        var hardware = current.hardware
        if isActive(machine.id), let spec = records[machine.id]?.spec {
            hardware.cpuCount = spec.cpuCount
            hardware.memorySize = spec.memorySize
            hardware.display = spec.display
            hardware.nestedVirtualization = spec.nestedVirtualization
            if case .firmware(let boot) = spec.boot {
                hardware.processor = boot.processor
            }
        }
        var snapshot = try await library.newSnapshot(
            named: snapshotName, origin: origin, hardware: hardware, includingMemory: includingMemory,
            partitionGrowth: current.partitionGrowth, windowsDrivers: current.windowsDrivers)
        // The build in the firmware.fd the snapshot holds (ADR-0172).
        snapshot.firmware = firmware ?? current.firmware
        var screen: Data?
        if isActive(machine.id) {
            // The worker takes a person's pause into the snapshot and refuses the host's hold (ADR-0048).
            let control = try runningMachine(machine.id, allowingPaused: true)
            if records[machine.id]?.spec.display != nil {
                screen = try? await control.screenshot(maxPixelSize: nil).png
            }
            holdForSnapshot(machine.id, true)
            defer { holdForSnapshot(machine.id, false) }
            // Memory of a run without the network device is restored without it (ADR-0078), and with the tools share,
            // Rosetta and sound the run had (ADR-0093, ADR-0134, ADR-0144).
            snapshot.withoutNetwork =
                includingMemory && records[machine.id]?.spec.network == nil && machine.network != nil
            snapshot.guestTools = includingMemory ? records[machine.id]?.spec.guestTools : nil
            snapshot.rosetta = includingMemory ? records[machine.id]?.spec.rosetta : nil
            snapshot.frameworkSound = includingMemory ? records[machine.id]?.spec.frameworkSound : nil
            snapshot.discController = includingMemory ? records[machine.id]?.spec.discController : nil
            do {
                let taken = try await control.snapshot(
                    into: library.stagedSnapshot(snapshot, of: machine), includingMemory: includingMemory)
                // The memory's path, which its revert resumes on, as the worker had it at the save (ADR-0086
                // decision 3).
                if includingMemory {
                    guard let path = taken.networkPath else {
                        throw ServiceError.snapshotFailed("the worker did not say which network path the memory has")
                    }
                    snapshot.networkPath = path
                    // The disc the saved drive holds, as the worker had it at the save, which a revert puts back
                    // (ADR-0152).
                    snapshot.disc = taken.disc
                }
                snapshot.isCrashConsistent = !taken.isWhole
            } catch {
                await library.discardStagedSnapshot(snapshot, of: machine)
                throw (error as? ServiceError) ?? ServiceError.snapshotFailed(String(describing: error))
            }
        } else {
            // A suspended machine's snapshot without memory has the disks the suspend left, flushed or not (ADR-0064).
            let held = await library.suspension(of: machine)
            if includingMemory, case .unreadable(let reason) = held {
                throw ServiceError.suspensionUnreadable(machine.name, reason: reason)
            }
            guard !includingMemory || held != nil else {
                throw ServiceError.invalidSpecification(
                    "Memory can be saved only while the machine runs, or from its suspension.")
            }
            if let held {
                if includingMemory, let suspension = held.suspension {
                    snapshot.hostBuild = suspension.hostBuild
                    snapshot.withoutNetwork = suspension.withoutNetwork && machine.network != nil
                    snapshot.guestTools = suspension.guestTools
                    snapshot.rosetta = suspension.rosetta
                    snapshot.frameworkSound = suspension.frameworkSound
                    snapshot.networkPath = suspension.networkPath
                    snapshot.disc = machine.disc
                    snapshot.discController = suspension.discController
                } else {
                    // A record that cannot be read does not say whether the agent flushed the disks.
                    snapshot.isCrashConsistent = held.suspension?.flushed != true
                }
            }
            try await library.stageSnapshot(snapshot, of: machine, withSuspendedMemory: includingMemory)
        }
        try await library.commitSnapshot(snapshot, screen: screen, of: machine)
        append(.snapshotsChanged, for: machine.id, name: machine.name)
        // A manual snapshot is the request's, which the trail records, and so is one a program in the guest, an agent
        // or `osmates code` asked for.
        if snapshot.origin.isAutomatic {
            if ![.guest, .agent, .codeSession].contains(snapshot.origin.kind) {
                audit?.note(.snapshot(machine: AuditMachine(id: machine.id, name: machine.name), snapshot: snapshot))
            }
            await prune(machine, kinds: [snapshot.origin.kind])
        }
        return snapshot
    }

    private func prune(_ machine: MachineConfiguration, kinds: [SnapshotOrigin.Kind]) async {
        let (pruned, failure) = await library.prune(machine, kinds: kinds)
        if !pruned.isEmpty {
            append(.snapshotsChanged, for: machine.id, name: machine.name)
            audit?.note(.snapshotsPruned(machine: AuditMachine(id: machine.id, name: machine.name), snapshots: pruned))
        }
        if let failure {
            append(.retentionFailed(reason: failure), for: machine.id, name: machine.name)
        }
    }

    public func snapshots(of name: String, includingReclaimableBytes: Bool) async throws -> [SnapshotDetails] {
        try await library.snapshotDetails(
            of: library.machine(named: name), includingReclaimableBytes: includingReclaimableBytes)
    }

    // Without what deleting each frees, which takes a file system call per file.
    public func snapshotRecords(of name: String) async throws -> [SnapshotRecord] {
        try await library.snapshots(of: library.machine(named: name))
    }

    public func revert(_ name: String, to snapshotName: String) async throws -> RevertResult {
        let machine = try await library.machine(named: name)
        try refuseWhileBusy(machine.id, name: machine.name)
        return try await revert(machine, to: try await library.snapshot(named: snapshotName, of: machine))
    }

    // An ephemeral machine that stopped meanwhile was left for the revert to start again; one it leaves stopped, failed
    // or shut down, goes now (ADR-0033). One that was stopped before the revert stays.
    private func revert(
        _ machine: MachineConfiguration, to target: SnapshotRecord, undoing session: AgentSessionMark? = nil,
        answering: GuestAnswering? = nil
    ) async throws -> RevertResult {
        cancelGuestRestart(machine.id)
        try refuseWhileBusy(machine.id, name: machine.name)
        try Self.refuseTemplate(machine)
        try refuseDuringWorkspaceWork(machine)
        try await refuseHeldElsewhere(machine)
        // A revert that boots is a launch, refused before it changes anything (ADR-0093 point 5, ADR-0132).
        if target.includesMemory || isActive(machine.id) {
            try await library.checkHardware(of: machine)
            try await gate.allowLaunch()
        }
        let wasActive = isActive(machine.id)
        // A running machine keeps its place through the revert; a stopped one that boots takes one (ADR-0104, ADR-0164).
        if wasActive {
            keptPlaces.insert(machine.id)
        } else if target.includesMemory,
            let refusal = await takePlace(
                for: machine.id, name: machine.name, isMacOS: machine.operatingSystem == .macOS, canWait: false)
        {
            throw refusal
        }
        defer { releasePlace(of: machine.id) }
        let result: Result<RevertResult, any Error>
        do {
            result = .success(try await revertAndRestart(machine, to: target, undoing: session, answering: answering))
        } catch {
            result = .failure(error)
        }
        if wasActive, !isActive(machine.id) {
            await removeIfEphemeral(machine.id)
        }
        return try result.get()
    }

    // Saves the machine first, as its policy says, then puts the snapshot back (ADR-0079). The machine counts as being
    // reverted from the start, and the snapshot it goes to stays until the end. Undo Agent Session ends `undoing`
    // once the machine is saved, so that a save that fails leaves the session as it was. A machine that was running
    // starts again with its run's window and network choice; memory takes the network it was saved with (ADR-0078).
    // A program's revert in the guest gets its answer once the machine is saved, before it goes; the guest hears of
    // every revert, whoever asked (ADR-0131).
    private func revertAndRestart(
        _ machine: MachineConfiguration, to target: SnapshotRecord, undoing session: AgentSessionMark?,
        answering: GuestAnswering?
    ) async throws -> RevertResult {
        reverting.insert(machine.id)
        // A machine that became a template since the revert's checks keeps its disk (ADR-0161).
        let isTemplate = await library.machine(id: machine.id)?.isTemplate == true
        if isTemplate || templating.contains(machine.id) {
            reverting.remove(machine.id)
            throw ServiceError.machineIsTemplate(machine.name)
        }
        await library.beginRevert(to: target)
        let saved: (before: SnapshotRecord?, notBecause: String?)
        let reverted: MachineConfiguration
        let run: StartOptions?
        let memoryLeftOut: (notice: String, note: String)?
        do {
            saved = try await saveBeforeRevert(
                machine, to: target, undoing: session?.clientName, forGuest: answering != nil)
            await answering?(saved.before != nil)
            if let session {
                await endSession(on: machine.id, because: .undone)
                if session.isLive {
                    await markSessionEnded(session.session, on: [machine.id])
                }
            }
            // Memory with Rosetta's share does not restore without it, nor memory that records the Mac's microphone
            // under an agent's lease or for a program once the microphone is off: the reverted disk starts instead, as
            // when memory does not load (ADR-0134, ADR-0144 point 8), and the revert's notice says so (ADR-0131 point
            // 11).
            memoryLeftOut = memoryNotRestored(of: target, on: machine, forGuest: answering != nil)
            if target.includesMemory, memoryLeftOut == nil, target.frameworkSound?.records == true {
                recordingRestores.insert(machine.id)
            }
            (reverted, run) = try await revertFiles(of: machine, to: target, bootedBecause: memoryLeftOut?.notice)
        } catch {
            reverting.remove(machine.id)
            recordingRestores.remove(machine.id)
            await library.endRevert(to: target)
            throw error
        }
        defer { recordingRestores.remove(machine.id) }
        reverting.remove(machine.id)
        await library.endRevert(to: target)
        append(.snapshotsChanged, for: machine.id, name: machine.name)
        // The guest goes back to before its workspace was copied in (ADR-0082).
        if let workspace = reverted.workspace, workspace.snapshotsBefore.contains(target.id) {
            try? await forgetWorkspace(of: reverted)
            append(
                .workspaceForgotten(reason: "reverted to snapshot \(target.name), taken before the push"),
                for: machine.id, name: machine.name)
        }
        if target.includesMemory || run != nil {
            // After the files, so that the room the old ones give back counts; a refusal leaves the machine reverted
            // and stopped (ADR-0073).
            try await library.checkRoom(.start, for: reverted)
            try refuseWhileBusy(machine.id, name: machine.name)
        }
        var spec = library.spec(for: reverted)
        let status: VirtualMachineStatus
        let lock = library.machineLock(of: machine.id)
        if let memoryLeftOut {
            status = try await coldStart(
                reverted, options: run ?? StartOptions(),
                startNote: "Started from \(target.name)'s disk: \(memoryLeftOut.note).")
        } else if target.includesMemory {
            spec.savedState = .snapshot(library.savedState(of: target, of: machine))
            if target.withoutNetwork {
                spec.network = nil
            }
            // Its memory was saved with the first-run tools the run had (ADR-0093 point 13, ADR-0117).
            if spec.guestTools != nil {
                spec.setGuestTools(target.guestTools ?? true)
                await resetAnswerInRun(of: reverted)
            }
            spec.rosetta = target.rosetta
            spec.discController = target.discController
            spec.savedNetworkPath = target.networkPath
            status = try await launch(
                spec, installation: nil, lock: lock, opensWindow: run?.opensWindow ?? true,
                savedSound: target.frameworkSound)
        } else if let run {
            status = try await coldStart(reverted, options: run)
        } else {
            status = VirtualMachineStatus(
                id: machine.id, name: machine.name, state: .stopped, display: reverted.display)
        }
        return RevertResult(status: status, savedBefore: saved.before, notSavedBecause: saved.notBecause)
    }

    // The revert's notice to the guest, and the start's note. Memory that records the Mac's microphone does not come
    // back under an agent's lease, nor through a program in the guest once the person turned the microphone off.
    private func memoryNotRestored(of target: SnapshotRecord, on machine: MachineConfiguration, forGuest: Bool) -> (
        notice: String, note: String
    )? {
        guard target.includesMemory else { return nil }
        let recording = target.frameworkSound?.records == true
        let reason: String
        if machine.engine == .virtualization, target.discController == nil {
            reason = Self.noDiscController
        } else if target.rosetta == true, rosettaAvailability() != .installed {
            reason = "has Rosetta, which this Mac doesn't have now"
        } else if recording, currentLease(of: machine.id) != nil {
            reason = "records the Mac's microphone, which no run does while an agent's session holds the machine"
        } else if recording, forGuest, machine.sound?.microphone != true {
            reason = "records the Mac's microphone, which is off now, and a program's revert does not turn it back on"
        } else {
            return nil
        }
        return ("it " + reason, "its memory " + reason)
    }

    // A machine that is starting is waited for, one that shuts down is stopped first, and one the host holds is
    // reverted unsaved, with an event (ADR-0046). Memory the machine refuses leaves its disks to be saved, with an event
    // too, as a scheduled snapshot does (ADR-0079 point 13).
    private func saveBeforeRevert(
        _ machine: MachineConfiguration, to target: SnapshotRecord, undoing: String?, forGuest: Bool = false
    ) async throws -> (before: SnapshotRecord?, notBecause: String?) {
        if records[machine.id]?.status.state == .starting {
            _ = try? await startedMachine(machine.id, allowingPaused: true)
        }
        let status = isActive(machine.id) ? records[machine.id]?.status : nil
        let isSuspended = await isSuspended(machine)
        let state = status?.state ?? (isSuspended ? .suspended : .stopped)
        let saved = machine.savedBeforeRevert(state: state, pauseReason: status?.pauseReason)
        switch saved {
        case .notAsked:
            return (
                nil,
                machine.isEphemeral
                    ? "\(machine.name) is temporary, so nothing is saved before a revert."
                    : "\(machine.name)'s snapshot policy saves nothing before a revert."
            )
        case .nothing(let reason):
            let refusal = "OSMates can't save \(machine.name) first, because \(reason.cause)."
            append(.automaticSnapshotFailed(reason: refusal), for: machine.id, name: machine.name)
            return (nil, refusal)
        case .disk, .wholeMachine:
            do {
                if status?.state == .stopping {
                    guard try await stopDiscarding(machine.id) else {
                        throw ServiceError.controlFailed("\(machine.name) did not stop.")
                    }
                }
                let savesMemory = saved == .wholeMachine && state != .suspended
                try await library.checkRoom(savesMemory ? .memory : .snapshot, for: machine)
                // A program's revert saves under its own kind, with the room a snapshot it asks for needs (ADR-0131).
                if forGuest,
                    let refusal = try await library.snapshotRoom(for: machine, memory: savesMemory).refusal(
                        of: machine.name, by: .programs)
                {
                    throw ServiceError.snapshotFailed(refusal)
                }
                let origin =
                    forGuest
                    ? SnapshotOrigin.beforeGuestRevert(target: target.name)
                    : SnapshotOrigin.beforeRevert(target: target.name, undoing: undoing)
                do {
                    let before = try await snapshot(
                        of: machine, origin: origin, named: nil, includingMemory: saved == .wholeMachine)
                    return (before, nil)
                } catch ServiceError.memoryNotSaved(_, let reason) {
                    let before = try await snapshot(of: machine, origin: origin, named: nil, includingMemory: false)
                    append(.automaticSnapshotWithoutMemory(reason: reason), for: machine.id, name: machine.name)
                    return (before, "\(machine.name)'s memory was not saved first, because \(reason).")
                }
            } catch {
                throw ServiceError.snapshotFailed(
                    "\(machine.name) was not reverted, because its current state could not be saved first: "
                        + ((error as? ServiceError)?.description ?? String(describing: error)))
            }
        }
    }

    // A compaction that read the old disk would swap it back over the reverted one. The running state is discarded, so
    // the machine is turned off without its guest's shutdown; one that was shutting down is waited for and stays
    // stopped (ADR-0064 point 20). `run` is the choice of the run it turned off, nil when it leaves the machine stopped.
    private func revertFiles(of machine: MachineConfiguration, to snapshot: SnapshotRecord, bootedBecause: String?)
        async throws -> (machine: MachineConfiguration, run: StartOptions?)
    {
        let wasRunning = isActive(machine.id) && records[machine.id]?.status.state != .stopping
        let run = wasRunning ? records[machine.id].map { choice(of: $0, for: machine) } : nil
        if wasRunning {
            try await turnOffForRevert(machine)
        } else if isActive(machine.id) {
            guard try await stopDiscarding(machine.id) else {
                throw ServiceError.controlFailed("\(machine.name) did not stop.")
            }
        }
        let wasSuspended = await isSuspended(machine)
        let reverted = try await library.revert(
            machine, to: snapshot, by: RevertContext.by ?? .person, bootedBecause: bootedBecause)
        if wasSuspended {
            noteSuspensionDiscarded(machine.id, name: machine.name)
        }
        forgetLayout(of: machine.id)
        countLayout(of: machine)
        return (reverted, run)
    }

    private func choice(of record: Record, for machine: MachineConfiguration) -> StartOptions {
        StartOptions(
            opensWindow: record.opensWindow, withoutNetwork: record.spec.network == nil && machine.network != nil)
    }

    // A worker that has not checked in cannot be asked, so it is force-quit, which it answers as a forced stop
    // (ADR-0060), not quit as the Dock does, which may ask or suspend (ADR-0091).
    private func turnOffForRevert(_ machine: MachineConfiguration) async throws {
        reapExitedWorkers()
        if let record = records[machine.id], !record.status.state.isFinal, record.control == nil,
            let worker = record.status.workerProcessIdentifier ?? record.launched
        {
            records[machine.id]?.poweringOff = true
            update(machine.id) { $0.state = .stopping }
            await forceQuit(
                worker, of: machine.id, name: machine.name,
                because: "osmatesd force-quit the worker, which had not checked in.")
        } else {
            try await forceStop(machine.id, keepingThumbnail: false)
        }
        guard try await waitUntilFinal(machine.id, timeout: timing.turnOffWait) else {
            throw ServiceError.controlFailed("\(machine.name) did not turn off.")
        }
    }

    public func deleteSnapshot(_ snapshotName: String, of name: String) async throws {
        let machine = try await library.machine(named: name)
        try await library.deleteSnapshot(library.snapshot(named: snapshotName, of: machine), of: machine)
        append(.snapshotsChanged, for: machine.id, name: machine.name)
    }

    // Read and written in the machine's turn, so that an edit and a session's end both land.
    public func editSnapshot(_ snapshotName: String, of name: String, _ edit: SnapshotEdit) async throws
        -> SnapshotRecord
    {
        let machine = try await library.machine(named: name)
        let turn = Turn(machine: machine.id, kind: .manifests)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        var snapshot = try await library.snapshot(named: snapshotName, of: machine)
        if let newName = edit.name {
            try await library.checkFreeName(newName, of: machine, besides: snapshot.id)
            snapshot.name = newName
        }
        if let isKept = edit.isKept {
            snapshot.isKept = isKept
        }
        try await library.updateSnapshot(snapshot, of: machine)
        append(.snapshotsChanged, for: machine.id, name: machine.name)
        return snapshot
    }

    public func snapshotScreen(_ snapshotName: String, of name: String) async throws -> Data? {
        let machine = try await library.machine(named: name)
        return try await library.snapshotScreen(library.snapshot(named: snapshotName, of: machine), of: machine)
    }

    public func resourceLimits(of name: String) async throws -> ResourceLimits {
        library.resourceLimits(of: try await library.machine(named: name))
    }

    // An event of a library machine, which may have no record here.
    func announce(_ kind: VirtualMachineEvent.Kind, for machine: MachineConfiguration) {
        append(kind, for: machine.id, name: machine.name)
    }

    // An event of a machine that may have ended, or left the library, since; by the name it had (ADR-0168).
    public func announce(_ kind: VirtualMachineEvent.Kind, for id: VirtualMachineID, name: String) {
        append(kind, for: id, name: name)
    }

    // The machine's state, nil for one that does not run.
    func state(of id: VirtualMachineID) -> VirtualMachineStatus? {
        reapExitedWorkers()
        return records[id].flatMap { $0.status.state.isFinal ? nil : $0.status }
    }

    // MARK: - Workspaces (ADR-0082)

    // Into a running library machine.
    public func pushWorkspace(
        _ request: WorkspaceRequest, to name: String, replace: Bool, progress: @escaping WorkspaceSync.Progress
    ) async throws -> WorkspaceRecord {
        let machine = try await library.machine(named: name)
        guard let sync = workspaceSync else { throw ServiceError.workspaceRefused("osmatesd has no workspaces.") }
        try refuseWhileBusy(machine.id, name: machine.name)
        return try await withWorkspaceWork(on: machine, "copying in a workspace") {
            _ = try await startedMachine(machine.id)
            let record = try await sync.push(
                request, to: machine, in: machine.id, replace: replace, progress: progress)
            append(
                .workspacePushed(folder: record.folder, guestPath: record.guestPath), for: machine.id,
                name: machine.name)
            return record
        }
    }

    // From a running machine; a stopped one starts for it and stops after, and a kept ephemeral one is deleted then.
    public func diffWorkspace(of name: String, output: String?, progress: @escaping WorkspaceSync.Progress)
        async throws -> WorkspaceDiffResult
    {
        let machine = try await library.machine(named: name)
        guard machine.workspace != nil else { throw ServiceError.noWorkspace(machine.name) }
        guard let sync = workspaceSync else { throw ServiceError.workspaceRefused("osmatesd has no workspaces.") }
        try refuseWhileBusy(machine.id, name: machine.name)
        return try await withWorkspaceWork(on: machine, "taking its workspace's diff") {
            guard !isActive(machine.id) else {
                let result = try await sync.diff(of: machine, in: machine.id, output: output, progress: progress)
                noteDiff(result, of: machine, atStop: false)
                return result
            }
            // Its stop after the diff would shut down what the person suspended.
            if await isSuspended(machine) {
                throw ServiceError.workspaceRefused(
                    "\(machine.name) is suspended; start it to resume it, then take the diff.")
            }
            return try await diffStopped(machine, with: sync, output: output, progress: progress)
        }
    }

    // Started without a window and waited for until its agent answers, then stopped as any stop (ADR-0060).
    private func diffStopped(
        _ machine: MachineConfiguration, with sync: WorkspaceSync, output: String?,
        progress: @escaping WorkspaceSync.Progress
    ) async throws -> WorkspaceDiffResult {
        await progress(JobProgress(message: "Starting \(host: machine.name) to take its workspace's diff"))
        let started = try await startMachine(named: machine.name, options: StartOptions(opensWindow: false))
        let result: WorkspaceDiffResult
        do {
            var status = started
            let deadline = SuspendingClock.now + Self.workspaceStartTimeout
            while status.state == .starting, SuspendingClock.now < deadline {
                try await Task.sleep(for: .milliseconds(250))
                status = records[machine.id]?.status ?? status
            }
            guard status.state == .running else {
                throw ServiceError.launchFailed(
                    "\(machine.name) did not start: \(status.detail ?? status.state.rawValue)")
            }
            // The diff needs the agent only, not the guest's network.
            try await waitForGuest(machine.id, rule: .readiness(Self.workspaceStartTimeout))
            result = try await sync.diff(of: machine, in: machine.id, output: output, progress: progress)
        } catch {
            // The machine stops and stays with its workspace, as before.
            keepReasons[machine.id] = "its workspace's diff could not be taken: \(error)"
            if isActive(machine.id) {
                try? await requestStop(machine.id)
                if machine.isEphemeral {
                    Task { _ = try? await self.forceUnlessStopped(machine.id) }
                }
            }
            throw error
        }
        noteDiff(result, of: machine, atStop: false)
        await progress(JobProgress(message: "Stopping \(host: machine.name)"))
        _ = try await stop(machine.id, force: false, workspace: .taken)
        return result
    }

    // Whether an agent's diff of the machine starts and stops it, and deletes it then (ADR-0082 point 13).
    public func workspaceDiffStarts(_ name: String) async throws -> (starts: Bool, deletes: Bool) {
        let machine = try await library.machine(named: name)
        let starts = !isActive(machine.id)
        return (starts, starts && machine.isEphemeral)
    }

    // A throwaway clone that stopped meanwhile goes after, or stays as its workspace says.
    private func withWorkspaceWork<T: Sendable>(
        on machine: MachineConfiguration, _ what: String, _ body: () async throws -> T
    ) async throws -> T {
        if takingDiffs[machine.id] != nil || records[machine.id]?.status.state == .stopping {
            throw ServiceError.workspaceRefused("\(machine.name) is stopping; its stop takes the diff.")
        }
        if let running = workspaceWork[machine.id] {
            throw ServiceError.workspaceRefused("\(machine.name) is \(running); try again once that ends.")
        }
        workspaceWork[machine.id] = what
        let result: Result<T, any Error>
        do {
            result = .success(try await body())
        } catch {
            result = .failure(error)
        }
        workspaceWork[machine.id] = nil
        if !isActive(machine.id) {
            await removeIfEphemeral(machine.id)
        }
        return try result.get()
    }

    private func refuseDuringWorkspaceWork(_ machine: MachineConfiguration) throws {
        if let running = workspaceWork[machine.id] {
            throw ServiceError.workspaceRefused("\(machine.name) is \(running); cancel that job first.")
        }
    }

    static let workspaceStartTimeout = Duration.seconds(180)

    private func noteDiff(_ result: WorkspaceDiffResult, of machine: MachineConfiguration, atStop: Bool) {
        append(
            .workspaceDiffTaken(
                path: result.patchPath, changes: result.report.changes, returnPaths: result.report.returnPaths.count,
                atStop: atStop),
            for: machine.id, name: machine.name)
    }

    public nonisolated func workspaces() -> WorkspaceSync? {
        workspaceSync
    }

    public func remountShares(of name: String) async throws -> ShareMount {
        let (configuration, record) = try await lookUp(name)
        guard let id = configuration?.id ?? record?.status.id else { throw ServiceError.noSuchMachine(name) }
        return try await startedMachine(id).remountShares()
    }

    // MARK: - USB devices (ADR-0191)

    // A running machine's worker follows what macOS gives OSMates; a machine that does not run knows only what it
    // remembers.
    public func usbDevices(of name: String) async throws -> USBDeviceListing {
        let (configuration, record) = try await lookUp(name)
        guard configuration != nil || record != nil else { throw ServiceError.noSuchMachine(name) }
        let machine = configuration?.name ?? record?.status.name ?? name
        let keys = configuration?.usbDevices ?? record?.spec.usbDevices ?? []
        if let record, !record.status.state.isFinal {
            if let notNow = Self.usbNotNow(record) {
                return .remembered(keys, machine: machine, availability: .notNow(notNow))
            }
            guard let control = record.control else { throw ServiceError.workerNotReady(record.status.id) }
            return try await answered(by: record.status.id, call: "the USB devices", within: timing.quickAnswer) {
                try await control.usbDevices()
            }
        }
        if let configuration, await suspendedRefusal(of: configuration) != nil {
            return .remembered(keys, machine: machine, availability: .notNow(.suspended))
        }
        return .remembered(keys, machine: machine, availability: .notRunning)
    }

    // Only a running machine takes a device: macOS gives it to the machine's worker. The worker remembers it, and
    // osmatesd records what the worker then remembers, also after a refusal that remembered it for the next start.
    public func attachUSB(_ device: USBDeviceSelector, to name: String) async throws -> USBDeviceChange {
        let (configuration, record) = try await lookUp(name)
        guard configuration != nil || record != nil else { throw ServiceError.noSuchMachine(name) }
        if let configuration {
            try Self.refuseTemplate(configuration)
        }
        let machine = configuration?.name ?? record?.status.name ?? name
        guard let record, !record.status.state.isFinal else {
            if let configuration, await suspendedRefusal(of: configuration) != nil {
                throw ServiceError.usbNotNow(machine: machine, .notNow(.suspended))
            }
            throw ServiceError.usbNotNow(machine: machine, .notRunning)
        }
        if let notNow = Self.usbNotNow(record) { throw ServiceError.usbNotNow(machine: machine, .notNow(notNow)) }
        guard let control = record.control else { throw ServiceError.workerNotReady(record.status.id) }
        let id = record.status.id
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        do {
            let change = try await answered(by: id, call: "the USB device", within: Self.usbAnswer) {
                try await control.attachUSB(device)
            }
            await recordUSB(of: id, control: control)
            return change
        } catch {
            await recordUSB(of: id, control: control)
            throw error
        }
    }

    // A running machine's worker takes the device out and forgets it; a shut-down machine forgets it at once.
    public func detachUSB(_ device: USBDeviceSelector, from name: String) async throws -> USBDeviceChange {
        let (configuration, record) = try await lookUp(name)
        guard configuration != nil || record != nil else { throw ServiceError.noSuchMachine(name) }
        if let configuration {
            try Self.refuseTemplate(configuration)
        }
        let machine = configuration?.name ?? record?.status.name ?? name
        if let record, !record.status.state.isFinal {
            if let notNow = Self.usbNotNow(record) { throw ServiceError.usbNotNow(machine: machine, .notNow(notNow)) }
            guard let control = record.control else { throw ServiceError.workerNotReady(record.status.id) }
            let id = record.status.id
            let turn = Turn(machine: id, kind: .settings)
            await waitForTurn(turn)
            defer { endTurn(turn) }
            let change = try await answered(by: id, call: "the USB device", within: Self.usbAnswer) {
                try await control.detachUSB(device)
            }
            await recordUSB(of: id, control: control)
            return change
        }
        guard let configuration else { throw ServiceError.usbNotNow(machine: machine, .notRunning) }
        let keys = configuration.usbDevices ?? []
        let matching = keys.filter(device.matches)
        guard let key = matching.first else {
            throw ServiceError.usbDeviceNotRemembered(
                machine: machine, device: device.description, remembered: keys.map(\.displayName))
        }
        guard matching.count == 1 else {
            throw ServiceError.ambiguousUSBDevice(device: device.hexID, serials: matching.map { $0.serial ?? "" })
        }
        let turn = Turn(machine: configuration.id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        try await library.rememberUSB(USBDeviceKey.forgetting(key, in: keys), for: configuration)
        append(.settingsChanged, for: configuration.id, name: machine)
        return USBDeviceChange(entry: nil, key: key, remembered: false)
    }

    // An attach can wait for the machine's lifecycle turn, as behind a snapshot.
    static let usbAnswer = Duration.seconds(60)

    private static func usbNotNow(_ record: Record) -> USBNotNow? {
        if record.installation != nil { return .creating }
        switch record.status.state {
        case .running, .paused: return nil
        case .starting: return .starting
        default: return .stopping
        }
    }

    // What the worker remembers is the machine's, in config.json, and in the record a rejoin reads.
    private func recordUSB(of id: VirtualMachineID, control: any MachineControl) async {
        guard
            let listing = try? await answered(
                by: id, call: "the USB devices", within: timing.quickAnswer,
                {
                    try await control.usbDevices()
                })
        else { return }
        let keys = listing.remembered.map(\.key)
        records[id]?.spec.usbDevices = keys.isEmpty ? nil : keys
        guard let configuration = await library.machine(id: id), (configuration.usbDevices ?? []) != keys else {
            return
        }
        guard (try? await library.rememberUSB(keys, for: configuration)) != nil else { return }
        append(.settingsChanged, for: id, name: configuration.name)
    }

    // MARK: - Disk images in pieces (ADR-0053)

    // Only while the machine is stopped; nothing else of it waits meanwhile.
    public func compactDisk(named name: String, job: JobID, progress: @escaping @Sendable (Double) -> Void)
        async throws -> DiskCompaction
    {
        let machine = try await library.machine(named: name)
        try refuseWhileBusy(machine.id, name: machine.name)
        try Self.refuseTemplate(machine)
        if isActive(machine.id) {
            throw ServiceError.compactingRunningMachine(machine.name)
        }
        try await refuseHeldElsewhere(machine)
        compacting[machine.id] = job
        let isTemplate = await library.machine(id: machine.id)?.isTemplate == true
        if isTemplate || templating.contains(machine.id) {
            compacting[machine.id] = nil
            throw ServiceError.machineIsTemplate(machine.name)
        }
        append(.compactionStarted(job: job), for: machine.id, name: machine.name)
        defer {
            compacting[machine.id] = nil
            append(.compactionEnded, for: machine.id, name: machine.name)
        }
        let (compaction, layout) = try await library.compactDisk(of: machine, progress: progress)
        forgetLayout(of: machine.id)
        layouts[machine.id] = layout
        return compaction
    }

    // A compaction, a growth or a revert counts the disk it leaves, and a delete leaves none.
    private func isBusy(_ id: VirtualMachineID) -> Bool {
        compacting[id] != nil || growing[id] != nil || reverting.contains(id) || deleting.contains(id)
            || workspaceWork[id] != nil || moving[id] != nil || updatingFirmware[id] != nil
    }

    // `job` passes its own firmware update's mark, for the snapshot, starts and stops it makes.
    func refuseWhileBusy(_ id: VirtualMachineID, name: String, except job: JobID? = nil) throws {
        if let updating = updatingFirmware[id], updating != job {
            throw ServiceError.firmwareUpdate(machine: name, .updating(job: updating))
        }
        if let job = compacting[id] {
            throw ServiceError.diskBeingCompacted(name, job: job)
        }
        if let job = growing[id] {
            throw ServiceError.diskBeingGrown(name, job: job)
        }
        if let job = moving[id] {
            throw ServiceError.machineBeingMoved(name, job: job)
        }
        if reverting.contains(id) {
            throw ServiceError.machineBeingReverted(name)
        }
        if deleting.contains(id) {
            throw ServiceError.machineBeingDeleted(name)
        }
        if templating.contains(id) {
            throw ServiceError.machineIsTemplate(name)
        }
    }

    static func refuseTemplate(_ machine: MachineConfiguration) throws {
        if machine.isTemplate {
            throw ServiceError.machineIsTemplate(machine.name)
        }
    }

    // MARK: - Disk growth (ADR-0088)

    // Marked in the machine's settings turn, so that no setting change or start goes between (ADR-0088).
    public func growDisk(
        named name: String, to size: UInt64, job: JobID, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> DiskGrowthResult {
        if let creation = try await library.creation(named: name) {
            throw ServiceError.creationExists(creation.name, interrupted: !isWorkedOn(creation.id))
        }
        let found = try await library.machine(named: name)
        let turn = Turn(machine: found.id, kind: .settings)
        await waitForTurn(turn)
        let machine: MachineConfiguration
        do {
            machine = try await library.machine(named: name)
            try refuseWhileBusy(machine.id, name: machine.name)
            try Self.refuseTemplate(machine)
            if isActive(machine.id) {
                throw ServiceError.diskGrowsWhileStopped(machine.name)
            }
            try await refuseHeldElsewhere(machine)
            // Its saved memory holds the disk it was saved with (ADR-0064).
            if let refusal = await suspendedRefusal(of: machine) {
                throw refusal
            }
        } catch {
            endTurn(turn)
            throw error
        }
        growing[machine.id] = job
        endTurn(turn)
        append(.diskGrowthStarted(job: job), for: machine.id, name: machine.name)
        defer {
            growing[machine.id] = nil
            append(.diskGrowthEnded, for: machine.id, name: machine.name)
        }
        let (result, grown) = try await library.growDisk(of: machine, to: size, progress: progress)
        if !result.askedGuestAgain {
            forgetLayout(of: machine.id)
            countLayout(of: grown)
            append(.diskGrown(size: size), for: machine.id, name: machine.name)
        }
        return result
    }

    // MARK: - Volumes (ADR-0159)

    // A worker that still runs a machine whose volume went keeps its state until it ends; then it is offline.
    private func offlineStatus(of machine: OfflineMachine) -> VirtualMachineStatus {
        let configuration = machine.configuration
        if let record = records[configuration.id], !record.status.state.isFinal {
            return record.status
        }
        return VirtualMachineStatus(
            id: configuration.id, name: configuration.name, state: .offline,
            detail: "\(machine.volume) isn't attached", display: configuration.display)
    }

    private func offlineInfo(of name: String) async throws -> MachineInfo {
        guard
            let machine = await library.offlineMachines().first(where: {
                Self.names($0.configuration.id, $0.configuration.name, name)
            })
        else { throw ServiceError.noSuchMachine(name) }
        var info = MachineInfo(status: offlineStatus(of: machine), configuration: machine.configuration)
        info.volume = machine.volume
        return info
    }

    // Checked as a growth is, in the machine's settings turn; the move then holds the machine against every other
    // operation until its copy has joined the other volume's library or gone.
    public func moveMachine(
        _ request: MachineMoveRequest, job: JobID, progress: @escaping @Sendable (MoveProgress) -> Void
    ) async throws -> MachineMoveResult {
        if let creation = try await library.creation(named: request.machine) {
            throw ServiceError.creationExists(creation.name, interrupted: !isWorkedOn(creation.id))
        }
        let found = try await library.machine(named: request.machine)
        let volume = try await library.volume(named: request.volume)
        let turn = Turn(machine: found.id, kind: .settings)
        await waitForTurn(turn)
        let machine: MachineConfiguration
        do {
            machine = try await library.machine(named: request.machine)
            if machine.isEphemeral {
                throw ServiceError.volumeRefused(.temporary(machine: machine.name))
            }
            try refuseWhileBusy(machine.id, name: machine.name)
            if isActive(machine.id) {
                throw ServiceError.volumeRefused(.running(machine: machine.name))
            }
            try await refuseHeldElsewhere(machine)
            // Its saved memory belongs to the disks where they are (ADR-0064).
            if let refusal = await suspendedRefusal(of: machine) {
                throw refusal
            }
            if let from = await library.volume(of: machine), from.id == volume.id {
                throw ServiceError.volumeRefused(.sameVolume(machine: machine.name, volume: volume.name))
            }
        } catch {
            endTurn(turn)
            throw error
        }
        moving[machine.id] = job
        endTurn(turn)
        append(.moveStarted(job: job), for: machine.id, name: machine.name)
        var movedTo: String?
        defer {
            moving[machine.id] = nil
            append(.moveEnded(to: movedTo), for: machine.id, name: machine.name)
        }
        let result = try await library.move(machine, to: volume, progress: progress)
        movedTo = result.to
        forgetLayout(of: machine.id)
        return result
    }

    // MARK: - The image cache (ADR-0068)

    // Refused while a creation runs, is claimed, is named or waits for its worker: a macOS installation reads its
    // restore image from the cache to its end. No creation starts until the move ends.
    public func moveImageCache(
        _ request: ImageCacheMoveRequest, job: JobID, progress: @escaping @Sendable (MoveProgress) -> Void
    ) async throws -> ImageCacheMoveResult {
        if imageCacheMove != nil {
            throw ServiceError.imageCacheRefused(.moving)
        }
        if let name = creationUsingImageCache() {
            throw ServiceError.imageCacheRefused(.creating(machine: name))
        }
        imageCacheMove = job
        defer { imageCacheMove = nil }
        return try await library.moveImageCache(request, progress: progress)
    }

    private func creationUsingImageCache() -> String? {
        if let active = activeCreations.values.first { return active.record.name }
        if let starting = creationsStarting.values.first { return starting }
        let waiting = Array(claimedResumes.keys) + Array(pendingInstalls)
        return waiting.first.map(name(of:))
    }

    // MARK: - Templates (ADR-0161)

    // Only a shut-down library machine that stays, in its settings turn, so that no start, change or growth goes
    // between the checks and the mark; a revert or a compaction that began meanwhile looks again once it holds the
    // machine. A template made again stays as it is.
    public func makeTemplate(of name: String) async throws -> MachineDetails {
        MachineDetails(try await madeTemplate(of: name))
    }

    private func madeTemplate(of name: String) async throws -> MachineConfiguration {
        try await editions.require(.templates, .add)
        if let creation = try await library.creation(named: name) {
            throw ServiceError.creationExists(creation.name, interrupted: !isWorkedOn(creation.id))
        }
        let found = try await library.machine(named: name)
        let turn = Turn(machine: found.id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        let machine = try await library.machine(named: name)
        if machine.isTemplate { return machine }
        try refuseWhileBusy(machine.id, name: machine.name)
        if isActive(machine.id) || waitingStatus(of: machine) != nil {
            throw ServiceError.templateRefused(machine.name, reason: .running)
        }
        if machine.isEphemeral {
            throw ServiceError.templateRefused(machine.name, reason: .temporary)
        }
        if machine.owner != nil {
            throw ServiceError.templateRefused(machine.name, reason: .owned)
        }
        templating.insert(machine.id)
        defer { templating.remove(machine.id) }
        try await refuseHeldElsewhere(machine)
        if await isSuspended(machine) {
            throw ServiceError.templateRefused(machine.name, reason: .suspended)
        }
        let template = try await library.makeTemplate(machine)
        append(.settingsChanged, for: template.id, name: template.name)
        return template
    }

    // The machines made from it keep their disks, which APFS keeps apart from the template's from their first write.
    public func removeTemplate(of name: String) async throws -> MachineDetails {
        MachineDetails(try await machine(fromTemplate: name))
    }

    private func machine(fromTemplate name: String) async throws -> MachineConfiguration {
        let found = try await library.machine(named: name)
        let turn = Turn(machine: found.id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        let machine = try await library.machine(named: name)
        guard machine.isTemplate else { throw ServiceError.notATemplate(machine.name) }
        try refuseWhileBusy(machine.id, name: machine.name)
        let changed = try await library.removeTemplate(machine)
        append(.settingsChanged, for: changed.id, name: changed.name)
        return changed
    }

    // MARK: - The template for agents (ADR-0162)

    // What a clone, a run or `osmates code` that names no machine clones: the newest template made from the catalog's
    // agent-linux. A client that asks without a job finds it or is refused; only a job makes it.
    public func agentTemplate() async throws -> MachineConfiguration {
        guard let template = AgentTemplate.newest(in: try await library.machines()) else {
            throw ServiceError.noAgentTemplate
        }
        return template
    }

    // The same, made first within `job` when there is none, by a creation that ends as a template. One creation makes
    // it: a request that finds one under way waits for it, and one that finds it interrupted resumes it.
    func agentTemplate(making job: JobID, progress: @escaping CreationProgress) async throws
        -> MachineConfiguration
    {
        var waited = false
        while true {
            let machines = try await library.machines()
            if let template = AgentTemplate.newest(in: machines) { return template }
            let creations = try await library.creations()
            if let creation = creations.first(where: AgentTemplate.isMaking) {
                guard isWorkedOn(creation.id) else {
                    return try await resumeCreation(named: creation.name, job: job, progress: progress)
                }
                if !waited {
                    waited = true
                    progress(
                        JobProgress(message: "Waiting for \(host: creation.name), the template for agents, to be made"))
                }
                try await Task.sleep(for: Self.agentTemplatePoll)
                continue
            }
            let name = AgentTemplate.name(avoiding: Set(machines.map(\.name) + creations.map(\.name)))
            do {
                return try await createMachine(
                    MachineRequest(template: try library.template(named: AgentTemplate.image), name: name), job: job,
                    progress: progress)
            } catch ServiceError.creationExists {
                // Another request began it after the look above.
                try await Task.sleep(for: Self.agentTemplatePoll)
            }
        }
    }

    static let agentTemplatePoll = Duration.seconds(1)

    // MARK: - Disk export (ADR-0147 point 8)

    // Checked as a growth is, in the machine's settings turn, which ends once the disk's clone is open: the machine may
    // start while the clone is copied. The destination is checked before anything is cloned or emptied.
    public func exportDisk(
        _ request: DiskExportRequest, into destination: HandedFile, job: JobID,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> DiskExportResult {
        if let creation = try await library.creation(named: request.machine) {
            throw ServiceError.creationExists(creation.name, interrupted: !isWorkedOn(creation.id))
        }
        let found = try await library.machine(named: request.machine)
        try library.checkExportDestination(destination)
        try library.checkExportedDisk(request.disk, of: found)
        let turn = Turn(machine: found.id, kind: .settings)
        await waitForTurn(turn)
        let machine: MachineConfiguration
        let clone: FileHandle
        do {
            machine = try await library.machine(named: request.machine)
            try refuseWhileBusy(machine.id, name: machine.name)
            if isActive(machine.id) {
                throw ServiceError.exportRefused(.running(machine: machine.name))
            }
            try await refuseHeldElsewhere(machine)
            // Its disk belongs to the memory it was saved with (ADR-0064).
            if let refusal = await suspendedRefusal(of: machine) {
                throw refusal
            }
            clone = try await library.cloneDiskForExport(of: machine, disk: request.disk, job: job)
        } catch {
            endTurn(turn)
            throw error
        }
        endTurn(turn)
        defer { try? clone.close() }
        return try await library.exportDisk(clone, of: machine, as: request, into: destination, progress: progress)
    }

    // Up to a second of APFS's metadata on a Windows disk, so never on a request's path; a throwaway clone's disk is
    // gone before anyone asks. Never while a worker of any build holds the machine, which the task checks, as the
    // lock's holder can take a second to read (ADR-0124 point 3).
    private func countLayout(of machine: MachineConfiguration) {
        guard !machine.isEphemeral, layoutCounts[machine.id] == nil else { return }
        let count = UUID()
        layoutCounts[machine.id] = count
        Task {
            if await runs(machine) {
                if layoutCounts[machine.id] == count {
                    layoutCounts[machine.id] = nil
                }
                return
            }
            let layout = try? await library.layout(of: machine)
            guard layoutCounts[machine.id] == count else { return }
            layoutCounts[machine.id] = nil
            let before = layouts[machine.id]
            layouts[machine.id] = layout
            // The library asks for the info of a machine an event names.
            if let layout, layout != before {
                append(.diskCounted(extents: layout.extents), for: machine.id, name: machine.name)
            }
        }
    }

    // The disk was reverted, compacted or deleted: what was counted of it, and a count under way, are of the old one.
    private func forgetLayout(of id: VirtualMachineID) {
        layouts[id] = nil
        layoutCounts[id] = nil
    }

    private func countLayoutAfterStop(of id: VirtualMachineID) async {
        guard let machine = try? await library.machines().first(where: { $0.id == id }) else { return }
        countLayout(of: machine)
    }

    // Throws once cancelled: a cancelled revert or delete neither waits out the stop nor goes on after it (ADR-0072).
    func waitUntilFinal(_ id: VirtualMachineID, timeout: Duration) async throws -> Bool {
        let deadline = SuspendingClock.now + timeout
        while true {
            reapExitedWorkers()
            if records[id]?.status.state.isFinal ?? true { return true }
            guard SuspendingClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    // MARK: - Thumbnails (ADR-0047)

    // A running or paused machine's comes from its worker, at most every `thumbnailReuse`; a stopped one's from its
    // bundle. A paused machine's screen still shows (ADR-0046).
    public func thumbnail(of id: VirtualMachineID) async throws -> MachineThumbnail? {
        reapExitedWorkers()
        if let record = records[id], record.status.state.showsScreen, record.spec.display != nil,
            let control = record.control
        {
            if let kept = thumbnails[id], ContinuousClock.now - kept.taken < timing.thumbnailReuse {
                return kept.thumbnail
            }
            if let taken = try? await takeThumbnail(of: id, with: control, saving: false) {
                return taken
            }
        }
        if let kept = thumbnails[id] {
            return kept.thumbnail
        }
        return await library.thumbnail(of: id)
    }

    private func takeThumbnail(of id: VirtualMachineID, with control: any MachineControl, saving: Bool) async throws
        -> MachineThumbnail
    {
        let screenshot = try await answered(by: id, call: "the thumbnail", within: timing.screenshotAnswer) {
            try await control.screenshot(maxPixelSize: MachineThumbnail.maximumPixelSize)
        }
        let thumbnail = MachineThumbnail(png: screenshot.png, takenAt: .now)
        var kept = Thumbnail(thumbnail: thumbnail, taken: .now, saved: thumbnails[id]?.saved)
        if saving || kept.saved.map({ ContinuousClock.now - $0 >= timing.thumbnailSaving }) ?? true {
            kept.saved = .now
            await library.saveThumbnail(screenshot.png, for: id)
        }
        thumbnails[id] = kept
        return thumbnail
    }

    private func keepFinalThumbnail(of id: VirtualMachineID) async {
        guard let record = records[id], record.status.state.showsScreen, record.spec.display != nil,
            let control = record.control
        else { return }
        // The capture is not joined: a worker that does not answer must not hold up its stop.
        let (ended, end) = AsyncStream.makeStream(of: Void.self)
        Task {
            _ = try? await self.takeThumbnail(of: id, with: control, saving: true)
            end.yield()
        }
        let limit = timing.finalThumbnail
        let timer = Task {
            try? await Task.sleep(for: limit)
            end.yield()
        }
        for await _ in ended { break }
        timer.cancel()
        end.finish()
    }

    // MARK: - Logs and events (ADR-0035)

    public func log(_ source: MachineLogSource, of name: String, limit: Int) async throws -> String {
        guard (1...Self.maximumLog).contains(limit) else {
            throw ServiceError.invalidInput("A log is read in 1 to \(Self.maximumLog) bytes.")
        }
        let text: String
        switch source {
        // A deleted machine's egress log stays readable by its identifier.
        case .egress:
            text = try await egressLog(of: name, limit: limit)
        case .console:
            let (configuration, record) = try await lookUp(name)
            guard let spec = record?.spec ?? configuration.map(library.spec(for:)) else {
                throw ServiceError.noSuchMachine(name)
            }
            text = library.console(of: spec, last: limit)
        case .worker:
            let (configuration, record) = try await lookUp(name)
            guard let id = configuration?.id ?? record?.status.id else { throw ServiceError.noSuchMachine(name) }
            guard isActive(id), let control = record?.control else {
                throw ServiceError.invalidInput("A worker's log can be read while its machine runs.")
            }
            text = try await answered(by: id, call: "its log", within: timing.logAnswer) {
                try await control.workerLog()
            }
        case .events:
            let (configuration, record) = try await lookUp(name)
            guard let id = configuration?.id ?? record?.status.id else { throw ServiceError.noSuchMachine(name) }
            text = events.filter { $0.machine == id }
                .map { "\($0.date.formatted(.iso8601))  \($0.kind)" }.joined(separator: "\n")
        }
        let tail = text.utf8.suffix(limit)
        return String(decoding: tail, as: UTF8.self)
    }

    public static let maximumLog = 1 << 20

    public func events(after sequence: UInt64?, of name: String?, waiting wait: Duration) async throws
        -> [VirtualMachineEvent]
    {
        guard wait >= .zero, wait <= Self.maximumEventWait else {
            throw ServiceError.invalidInput("A wait for events lasts at most \(Self.maximumEventWait).")
        }
        var machine: VirtualMachineID?
        if let name {
            machine = try await machineWithEvents(named: name)
        }
        let deadline = ContinuousClock.now + wait
        while true {
            let found = events.filter { event in
                event.sequence > (sequence ?? 0) && (machine == nil || event.machine == machine)
            }
            if !found.isEmpty || ContinuousClock.now >= deadline {
                return found
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    static let maximumEventWait = Duration.seconds(30)

    // Events outlast the record of a machine started from a spec file and of a creation, and carry its name and id
    // (ADR-0035). An identifier names its machine before it has events and after they are gone.
    private func machineWithEvents(named name: String) async throws -> VirtualMachineID {
        let (configuration, record) = try await lookUp(name)
        if let id = configuration?.id ?? record?.status.id {
            return id
        }
        if let creation = try await library.creation(named: name) {
            return creation.id
        }
        guard let id = events.last(where: { Self.names($0.machine, $0.name, name) })?.machine ?? VirtualMachineID(name)
        else { throw ServiceError.noSuchMachine(name) }
        return id
    }
}

extension VirtualMachineSupervisor: ClientSessions {
    // The person's sessions: the app's and the command line's (ADR-0077 point 1).
    public func perform(
        _ actions: [InputAction], on id: VirtualMachineID, by caller: InputCaller, frame: FrameID?
    ) async throws {
        try await perform(actions, on: id, by: caller, origin: .person, frame: frame)
    }

    // A worker that is gone has nothing of the caller's down; one that stops may still, while Windows works on its
    // shutdown. The release waits in the worker's input turn, so it is bounded as input (ADR-0071).
    public func sessionEnded(_ caller: InputCaller) async {
        guard let machines = leftDown.removeValue(forKey: caller) else { return }
        reapExitedWorkers()
        let controls = machines.compactMap { id in
            records[id].flatMap { $0.status.state.isFinal ? nil : $0.control.map { (id, $0) } }
        }
        await withTaskGroup(of: Void.self) { group in
            for (id, control) in controls {
                group.addTask {
                    try? await self.answeredInput(by: id, call: "the release of a session's input", own: .zero) {
                        try await control.callerEnded(caller)
                    }
                }
            }
        }
    }
}

extension VirtualMachineSupervisor: WorkerCoordinator {
    // A creation's worker that checks in once its creation began to end quits (ADR-0063).
    public func checkIn(_ id: VirtualMachineID, worker: Int32, control: any MachineControl) async throws
        -> MachineAssignment
    {
        try Self.checkProcess(worker)
        guard let record = records[id], !record.isEnding else { throw ServiceError.unknownMachine(id) }
        let run = record.run
        // A new worker tells whether it can suspend once it knows (ADR-0111).
        update(id) { status in
            status.workerProcessIdentifier = worker
            status.canSuspend = false
        }
        records[id]?.control = control
        if record.isOrphaned {
            Task { await ownerExited(id) }
        }
        // Before the worker ends, so that the machine's state names why (ADR-0078).
        do {
            return try await withControl(leaseNetwork(of: record.spec, in: run))
        } catch let error as NetworkSetupError {
            var problem = await hostNetwork.explain(error.problem)
            problem.systemChange = systemChange()
            let failure = ServiceError.networkUnavailable(machine: await libraryName(of: id), problem)
            failCheckIn(of: id, in: run, failure)
            throw failure
        } catch let failure as ServiceError {
            failCheckIn(of: id, in: run, failure)
            throw failure
        } catch {
            if records[id]?.run == run {
                update(id) { status in
                    status.state = .failed
                    status.detail = String(describing: error)
                }
            }
            throw error
        }
    }

    // A worker of a run that ended meanwhile fails nothing of the next run's (ADR-0148).
    private func failCheckIn(of id: VirtualMachineID, in run: UUID, _ failure: ServiceError) {
        guard records[id]?.run == run else { return }
        update(id) { status in
            status.state = .failed
            status.detail = failure.description
            status.failure = failure.explanation
        }
        records[id]?.startError = failure
    }

    public func rejoin(
        _ assignment: MachineAssignment,
        state: VirtualMachineState,
        worker: Int32,
        control: any MachineControl
    ) async throws -> MachineAssignment {
        try Self.checkProcess(worker)
        let spec = assignment.spec
        // Only the connection was interrupted; this supervisor still owns the machine and its network.
        if let record = records[spec.id], assignment.installation == nil || record.isWorker(worker) {
            guard !record.isEnding else { throw ServiceError.installationEnded("\(spec.name)'s creation ended") }
            // Before the state: a set-up whose report of its last step was lost meanwhile may have stopped since.
            if let step = assignment.installation?.setUpStep, step.isMacOSSetUp,
                record.installation?.setsUpMacOS == true
            {
                records[spec.id]?.installation?.setUpStep = step
            }
            update(spec.id) { status in
                status.state = state
                status.workerProcessIdentifier = worker
            }
            records[spec.id]?.control = control
            takeBuiltSound(spec.frameworkSound, of: spec.id)
            await adoptControl(of: assignment)
            if assignment.installation == nil {
                await settleEgress(of: spec.id)
                await settleDiscs(of: spec.id)
            }
            // A rejoin that found no network to make has none; this one makes it (ADR-0078).
            if record.sharedNetwork == nil, case .vmnet(_, .daemon, _) = record.spec.network {
                return try await withControl(leaseNetworkKeepingTheMachine(of: record.spec, in: record.run))
            }
            return try await withControl(self.assignment(of: spec.id))
        }

        do {
            try spec.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        var status = VirtualMachineStatus(id: spec.id, name: spec.name, state: state, display: spec.display)
        status.workerProcessIdentifier = worker
        if let installation = assignment.installation {
            let creation = try await liveCreation(installed: spec, by: worker, as: installation)
            records[spec.id] = Record(
                spec: spec, status: status, control: control, lock: assignment.lock, installation: installation,
                stopRequested: state == .stopping)
            append(.state(state, detail: nil), for: spec.id, name: spec.name)
            adoptInstall(creation)
        } else {
            // The run's window choice, which a revert's start and an update's mark keep.
            records[spec.id] = Record(
                spec: spec, status: status, control: control, stoppedAt: state.isFinal ? .now : nil,
                lock: assignment.lock, opensWindow: assignment.opensWindow, egressRevision: nil)
            append(.state(state, detail: nil), for: spec.id, name: spec.name)
        }
        guard let run = records[spec.id]?.run else { throw ServiceError.unknownMachine(spec.id) }
        await adoptControl(of: assignment)
        if assignment.installation == nil {
            await rejoinedWithoutItsOwner(assignment)
            await settleEgress(of: spec.id)
            await settleDiscs(of: spec.id)
        }
        // A network ends with the process that created it (ADR-0008), so a restarted supervisor makes a new one; the
        // machine stays when it cannot, and the next rejoin tries again (ADR-0078).
        return try await withControl(leaseNetworkKeepingTheMachine(of: spec, in: run))
    }

    // A change still on its way can overtake the policy in the rejoin's message (ADR-0086 decision 13).
    private func settleEgress(of id: VirtualMachineID) async {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        records[id]?.egressRevision = nil
        try? await settleUnknownEgress(of: id)
    }

    private func settleUnknownEgress(of id: VirtualMachineID) async throws {
        guard let record = records[id], record.egressRevision == nil,
            record.status.state == .running || record.status.state == .paused, let control = record.control
        else { return }
        let settled = try await answered(by: id, call: "the network access", within: timing.quickAnswer) {
            try await control.settleEgress()
        }
        records[id]?.egressRevision = settled.revision
        records[id]?.spec.egress = settled.policy == .open ? nil : settled.policy
        guard let machine = await library.machine(id: id), machine.egressPolicy != settled.policy else { return }
        try await library.record(.egress(.replace(settled.policy)), for: machine)
    }

    // A run's clone the person held when its osmatesd ended is kept for them, as its run ended then (ADR-0085 point
    // 15), while their hold outlives the restart: only then does the worker hear it is kept. An owner that ended before
    // the worker rejoined is acted on once, now (ADR-0124 point 9).
    private func rejoinedWithoutItsOwner(_ assignment: MachineAssignment) async {
        let id = assignment.spec.id
        if assignment.control?.isPaused == true, await library.machine(id: id)?.ownedByRun == true,
            personsHold(on: id) != nil
        {
            keptForThePerson.insert(id)
        }
        if ownerGone.remove(id) != nil {
            Task { await ownerExited(id) }
        }
    }

    private static func checkProcess(_ worker: Int32) throws {
        guard worker > 0 else {
            throw ServiceError.invalidInput("\(worker) is not the process identifier of a worker.")
        }
    }

    // Every assignment osmatesd returns comes from its record, so that none drops the installation.
    private func assignment(of id: VirtualMachineID) throws -> MachineAssignment {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        return MachineAssignment(
            spec: record.spec, lock: record.lock, sharedNetwork: record.sharedNetwork,
            protectedFolders: library.protectedFolders, installation: record.installation,
            opensWindow: record.opensWindow, ownDiscs: library.ownDiscs(of: id),
            discClones: library.discClones(of: id, lock: record.lock))
    }

    // Throws NetworkSetupError when the network does not start (ADR-0078). A lease gives back the one it replaces, and
    // goes back itself once its run ended or another run took the record meanwhile, which it leaves alone (ADR-0148).
    private func leaseNetwork(of spec: VirtualMachineSpec, in run: UUID) async throws -> MachineAssignment {
        guard case .vmnet(let named, .daemon, _) = spec.network else { return try assignment(of: spec.id) }
        let lease: NetworkLease
        do {
            lease = try await networks.acquire(try await recordedSpec(of: named))
        } catch let error as NetworkSetupError {
            throw error
        } catch let error as ServiceError {
            throw error
        } catch let taken as NetworkNameTaken {
            throw ServiceError.networkNameTaken(taken.running, machines: [])
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        guard let record = records[spec.id], record.run == run else {
            await networks.release(lease)
            throw ServiceError.unknownMachine(spec.id)
        }
        let givenBack: NetworkLease?
        if record.status.state.isFinal {
            givenBack = lease
        } else {
            records[spec.id]?.sharedNetwork = lease
            givenBack = record.sharedNetwork == lease ? nil : record.sharedNetwork
        }
        let assignment = try assignment(of: spec.id)
        if let givenBack {
            await networks.release(givenBack)
        }
        return assignment
    }

    // MARK: - Fixed addresses (ADR-0148 point 8, amended)

    private func loadNetworkRecords() throws -> NetworkRecords {
        guard let networkRecords else { return NetworkRecords() }
        do {
            return try networkRecords.load()
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
    }

    private func saveNetworkRecords(_ records: NetworkRecords) throws {
        do {
            try networkRecords?.save(records)
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
    }

    // A network that runs keeps the reservations vmnet made it with, so its record changes only once it is made again:
    // a new or changed address on it is refused, and one that goes waits.
    private func recordFixedAddress(
        _ address: IPv4Address?, of configuration: MachineConfiguration, on choice: NetworkChoice,
        library machines: [MachineConfiguration], running: [NetworkSpec]
    ) throws {
        guard networkRecords != nil else {
            if address != nil {
                throw ServiceError.invalidInput("This osmatesd keeps no records of networks, so it fixes no address.")
            }
            return
        }
        guard let macAddress = configuration.network?.macAddress else {
            if address != nil { throw ServiceError.invalidInput("\(configuration.name) has no network device.") }
            return
        }
        let stored = try loadNetworkRecords()
        var next: NetworkRecords
        do {
            next = try stored.assigning(
                address, to: configuration.id, macAddress: macAddress, on: choice.network, library: machines)
        } catch {
            throw ServiceError.fixedAddressRefused(error)
        }
        let runs = next.changed(from: stored).intersection(activeNetworks(made: running))
        if address != nil, let target = choice.network?.name, runs.contains(target) {
            let holders = records.values
                .filter { !$0.status.state.isFinal && Self.daemonNetworkName($0.spec) == target }
                .map(\.status.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            throw ServiceError.fixedAddressRefused(.networkRuns(network: target, machines: holders))
        }
        // A subnet the Mac reaches already would hide that part from it once the network is made.
        if address != nil, let target = choice.network?.name, let subnet = next.record(named: target)?.subnet,
            let interface = hostNetwork.interface(routing: subnet)
        {
            throw ServiceError.fixedAddressRefused(.subnetRouted(subnet, interface: interface))
        }
        next = next.keeping(runs, from: stored)
        if next != stored {
            try saveNetworkRecords(next)
        }
    }

    // The networks that run or are being made: a start's record names its network before vmnet lists it.
    private func activeNetworks(made: [NetworkSpec]) -> Set<String> {
        Set(made.map(\.name)).union(
            records.values.filter { !$0.status.state.isFinal }.compactMap { Self.daemonNetworkName($0.spec) })
    }

    private static func daemonNetworkName(_ spec: VirtualMachineSpec) -> String? {
        if case .vmnet(let network, .daemon, _)? = spec.network { network.name } else { nil }
    }

    // The spec osmatesd makes a library machine's network from: its record's while it runs, else the record without
    // the addresses of machines that left it, which the record then drops. Other networks that run or are being made
    // keep their records as they are.
    private func recordedSpec(of network: NetworkSpec) async throws -> NetworkSpec {
        guard network.isPlain, networkRecords != nil else { return network }
        await waitForTurn(.networkRecords)
        defer { endTurn(.networkRecords) }
        let stored = try loadNetworkRecords()
        guard stored.record(named: network.name) != nil else { return network }
        let made = await networks.networks()
        if made.contains(where: { $0.name == network.name }) {
            return stored.spec(for: network)
        }
        let others = activeNetworks(made: made).subtracting([network.name])
        let kept = stored.kept(by: try await library.machines()).keeping(others, from: stored)
        if kept != stored {
            try saveNetworkRecords(kept)
        }
        return kept.spec(for: network)
    }

    private func leaseNetworkKeepingTheMachine(of spec: VirtualMachineSpec, in run: UUID) async throws
        -> MachineAssignment
    {
        do {
            return try await leaseNetwork(of: spec, in: run)
        } catch let error as NetworkSetupError {
            var problem = await hostNetwork.explain(error.problem)
            problem.systemChange = systemChange()
            guard records[spec.id]?.run == run else { throw ServiceError.unknownMachine(spec.id) }
            var assignment = try assignment(of: spec.id)
            assignment.networkProblem = problem
            return assignment
        }
    }

    // Checked again after the wait for the record, so that a delete, a resume or another worker meanwhile wins.
    private func liveCreation(
        installed spec: VirtualMachineSpec, by worker: Int32, as installation: MachineAssignment.Installation
    ) async throws -> MachineCreation {
        try refuseTakingBack(spec)
        let creation = try await library.creations().first { $0.id == spec.id }
        let holder = await library.installWorker(of: spec.id)
        try refuseTakingBack(spec)
        guard let creation, creation.phase == (installation.setsUpMacOS ? .setUp : .install) else {
            throw ServiceError.installationEnded("\(spec.name)'s creation ended")
        }
        if let failure = creation.failure {
            // The refusal's text ends the sentence with its own period.
            let problem = failure.problem.description
            let reason = problem.hasSuffix(".") ? String(problem.dropLast()) : problem
            throw ServiceError.installationEnded("\(creation.name)'s creation failed: \(reason)")
        }
        if let holder, holder != worker {
            throw ServiceError.installationEnded("another worker installs \(creation.name)")
        }
        return creation
    }

    private func refuseTakingBack(_ spec: VirtualMachineSpec) throws {
        let (id, name) = (spec.id, spec.name)
        if deleting.contains(id) {
            throw ServiceError.installationEnded("\(name)'s creation is being deleted")
        }
        if endingInstalls.contains(id) {
            throw ServiceError.installationEnded("\(name)'s creation ended")
        }
        if claimedResumes[id] != nil {
            throw ServiceError.installationEnded("a resume installs \(name) again")
        }
        if activeCreations[id] != nil || records[id] != nil {
            throw ServiceError.installationEnded("another worker installs \(name)")
        }
    }

    // A worker that is not the machine's, as one that ended a start a later start replaced, is not heard (ADR-0078).
    public func report(_ report: WorkerReport, for id: VirtualMachineID) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        guard record.isWorker(report.worker) else { return }
        if report.endsWorker {
            records[id]?.endingWorker = report.worker
        }
        takeBuiltSound(report.frameworkSound, of: id)
        var failure: ServiceError?
        if report.state == .failed, let cause = report.startFailure {
            if cause == .machineLimit, waitsAgain(id, after: record) {
                return
            }
            failure = await words(cause, of: record)
        }
        if report.state == .suspended, let restoreFailure = report.restoreFailure,
            record.spec.savedState == .suspension,
            record.afterUpdate?.action != .resume
        {
            failure = await notRestored(record, because: restoreFailure)
        }
        // The start from the disk that follows keeps the run's place (ADR-0104).
        var bootsFromDisk = false
        if report.state == .stopped, report.restoreFailure != nil, case .snapshot = record.spec.savedState {
            bootsFromDisk = true
        }
        let discardsUpdatesMemory =
            report.state == .suspended && report.restoreFailure != nil && record.spec.savedState == .suspension
            && record.afterUpdate?.action == .resume
        if bootsFromDisk || discardsUpdatesMemory {
            keptPlaces.insert(id)
        }
        var (state, detail) = (report.state, report.detail)
        let notes = [record.savedFirst, record.startNote].compactMap(\.self)
        if report.state == .running, !notes.isEmpty {
            detail = (notes + [detail].compactMap(\.self)).joined(separator: " ")
            records[id]?.startNote = nil
            records[id]?.savedFirst = nil
        }
        // A sandbox's stop resumes the person's pause for its diff, and the machine stays stopping (ADR-0082).
        if report.state == .running, takingDiffs[id] != nil {
            (state, detail) = (.stopping, Self.takingTheDiff)
        }
        if let failure {
            records[id]?.startError = failure
        }
        update(id) { status in
            status.state = state
            status.detail = failure?.description ?? detail
            status.pauseReason = report.pauseReason
            status.shutdownWait = report.shutdownWait
            status.suspension = report.state == .suspended ? report.suspension : nil
            if let failure {
                status.failure = failure.explanation
            }
        }
        if bootsFromDisk, let failure = report.restoreFailure {
            Task {
                // Before the start, so that the guest hears its memory did not load (ADR-0131).
                await noteGuestRevertBooted(of: id, because: failure)
                await bootFromDisk(id, because: failure)
            }
        }
        // Memory saved for an update is discarded if it cannot be restored (ADR-0093 point 10).
        if discardsUpdatesMemory, let failure = report.restoreFailure, let marked = record.afterUpdate {
            discardingUpdatesMemory.insert(id)
            Task { await discardUpdatesMemory(id, saved: marked, because: failure) }
        }
    }

    // The source the worker could build beside osmatesd's choice, which a memory snapshot of the run keeps (ADR-0144
    // point 8).
    private func takeBuiltSound(_ built: FrameworkSound?, of id: VirtualMachineID) {
        guard let source = built?.source else { return }
        records[id]?.spec.frameworkSound?.source = source
    }

    private func discardUpdatesMemory(_ id: VirtualMachineID, saved marked: AfterUpdate, because failure: String) async
    {
        defer {
            discardingUpdatesMemory.remove(id)
            releasePlace(of: id)
        }
        guard let record = records[id], record.status.state == .suspended,
            let machine = try? await library.machines().first(where: { $0.id == id })
        else { return }
        do {
            try await library.discardSuspension(of: machine)
        } catch {
            return update(id) { status in
                status.detail = "\(failure) Its memory cannot be discarded: \(error)"
            }
        }
        noteSuspensionDiscarded(id, name: machine.name)
        let reason = failure.hasSuffix(".") ? failure : failure + "."
        await bootFromDisk(
            id,
            because: "Its memory, saved by OSMates \(marked.version) for the update, does not load in OSMates "
                + "\(build?.version ?? identity.version): \(reason)",
            withoutNetwork: marked.startOptions.withoutNetwork)
    }

    // Saved memory the machine did not take left it stopped: it starts from the reverted disk with its configuration,
    // network included, which a restore's spec may leave out (ADR-0078, ADR-0079); memory the update saved leaves out
    // the network its run left out, as the update's mark says (ADR-0093 point 10). The snapshot its start took first is
    // still to be told (ADR-0094).
    private func bootFromDisk(_ id: VirtualMachineID, because failure: String, withoutNetwork: Bool = false) async {
        defer { releasePlace(of: id) }
        guard let record = records[id], record.status.state == .stopped else { return }
        var spec = record.spec
        spec.savedState = nil
        let note = "\(failure) The machine started from its disk instead."
        do {
            if let machine = try await library.machines().first(where: { $0.id == id }) {
                _ = try await coldStart(
                    machine, options: StartOptions(opensWindow: record.opensWindow, withoutNetwork: withoutNetwork),
                    startNote: note, savedFirst: record.savedFirst)
                return
            }
            _ = try await launch(
                spec, installation: nil, opensWindow: record.opensWindow, startNote: note,
                savedFirst: record.savedFirst)
        } catch {
            update(id) { status in
                status.state = .failed
                status.detail =
                    "\(failure) Starting it from its disk failed too: "
                    + ((error as? ServiceError)?.description ?? String(describing: error))
            }
        }
    }

    // Through the creation's own reporter when its task runs here, so that its steps keep their order.
    public func reportProgress(_ fraction: Double, for id: VirtualMachineID) async throws {
        guard records[id] != nil else { throw ServiceError.unknownMachine(id) }
        guard fraction.isFinite else { throw ServiceError.invalidInput("A fraction of progress is a finite number.") }
        let step = CreationStep.installingMacOS(fraction: min(max(fraction, 0), 1))
        if let reporter = reporters[id] {
            reporter.yield(step)
        } else {
            setStep(step, of: id)
        }
    }

    // A step from another worker, or after the machine's end, counts for nothing (ADR-0078, ADR-0080).
    public func reportStep(_ step: CreationStep, worker: Int32, for id: VirtualMachineID) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        guard record.installation?.setsUpMacOS == true, step.isMacOSSetUp else {
            throw ServiceError.invalidInput("Only a macOS creation's set-up reports \(step).")
        }
        guard record.isWorker(worker), !record.status.state.isFinal, !record.isEnding else { return }
        records[id]?.installation?.setUpStep = step
        if let reporter = reporters[id] {
            reporter.yield(step)
        } else {
            setStep(step, of: id)
        }
    }

    // Taken only from the set-up's own worker while it runs, into the staged machine (ADR-0125).
    public func reportSetUp(_ notSet: MacOSLocale.NotSet, worker: Int32, for id: VirtualMachineID) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        guard record.installation?.setsUpMacOS == true else {
            throw ServiceError.invalidInput("Only a macOS creation's set-up reports what its guest did not set.")
        }
        guard record.isWorker(worker), !record.status.state.isFinal, !record.isEnding else { return }
        try await library.recordSetUp(notSet, of: id)
    }

    // A growth's outcome says whether a later start tries again, which only the machine's record knows (ADR-0088). A
    // driver pass's end is recorded in the same turn, for the run's pass only (ADR-0114).
    public func record(_ event: VirtualMachineEvent.Kind, for id: VirtualMachineID) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        if case .credential = event {
            throw ServiceError.invalidInput("A credential's events are osmatesd's own.")
        }
        if case .windowsDriversInstalled(let report) = event, let pass = record.spec.windowsDriverPass,
            pass.set == report.set, pass.snapshot == report.snapshot
        {
            let turn = Turn(machine: id, kind: .settings)
            await waitForTurn(turn)
            try? await library.recordWindowsDrivers(WindowsDriverRecord(report), of: id)
            endTurn(turn)
        }
        switch event {
        case .displayFellBack: records[id]?.displayFellBack = true
        case .displayRecovered: records[id]?.displayFellBack = false
        case .restarted:
            records[id]?.displayFellBack = false
            records[id]?.screenWaitsForRestart = false
            // Its agent answers again before the runner hears the login screen.
            records[id]?.signedIn = nil
        case .signedIn(let user): records[id]?.signedIn = user
        case .loginScreen: records[id]?.signedIn = nil
        default: break
        }
        settleDiscs(after: event, of: id)
        if let outcome = PartitionGrowthOutcome(event), let expected = record.spec.partitionGrowth {
            // config.json is read and written whole, as a setting change does in its turn.
            let turn = Turn(machine: id, kind: .settings)
            await waitForTurn(turn)
            let retries = (try? await library.recordPartitionGrowth(outcome, of: id, expected: expected)) ?? false
            endTurn(turn)
            append(outcome.event(retrying: retries), for: id, name: record.status.name)
            return
        }
        append(event, for: id, name: record.status.name)
        // The macOS on which a guest's network last connected, which a network that no longer starts names (ADR-0104).
        if case .networkChanged(.connected) = event, let systems {
            systems.recordNetworked(systems.current())
        }
        if case .agentConnected = event {
            agentWaitsEnded.remove(id)
            installedSystemAnswered(id)
            readsTheFirstLogon(of: id)
            await recordFirstAnswer(of: id)
            await recordAnswerInRun(of: id)
            await nameGuest(of: id)
            await keepScreenOn(of: id)
            // The runner says signedIn only when the account changes, not when its agent connects again.
            if let user = records[id]?.signedIn {
                await keepScreenOn(of: id, account: user)
            }
        }
        if case .signedIn(let user) = event {
            await fillAccount(of: id, with: user)
            await keepScreenOn(of: id, account: user)
        }
        if case .personTookControl = event {
            await pauseControl(of: id)
        }
        if case .keptCloneUnseen = event, keptForThePerson.remove(id) != nil {
            try? await discardClone(id, workspace: .take)
        }
        if case .displayChanged(let display) = event {
            await displayShows(display, on: id)
        }
        if case .suspendable(let can) = event, records[id]?.status.state.isFinal == false {
            records[id]?.status.canSuspend = can
        }
        switch event {
        case .rosettaRegistered(let byGuest): records[id]?.rosettaGuest = .registered(byGuest: byGuest)
        case .rosettaNotRegistered(let reason): records[id]?.rosettaGuest = .failed(reason: reason)
        default: break
        }
    }
}

extension VirtualMachineSupervisor {
    // The worker's drives are the run's: after any disc event osmatesd takes them in a settings turn, so that an event
    // that comes late never undoes a change made since, and records drive 1's disc in config.json. Without the worker's
    // answer, a guest's eject or a disc that did not open still clears the disc osmatesd knew of when it came, if that
    // is still the drive's. A creation's worker keeps its own discs (ADR-0152).
    private func settleDiscs(after event: VirtualMachineEvent.Kind, of id: VirtualMachineID) {
        let gone: Int
        switch event {
        case .discEjected(let drive, _, .guest), .discUnavailable(let drive, _, _): gone = drive
        case .discInserted, .discEjected: gone = 0
        default: return
        }
        let drives = records[id]?.spec.discDrives ?? []
        let left = DiscChange.eject(drive: gone, force: false).index(among: drives).map { ($0, drives[$0].disc) }
        Task { await settleDiscs(of: id, left: left) }
    }

    private func settleDiscs(of id: VirtualMachineID, left: (index: Int, disc: URL?)? = nil) async {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        guard let record = records[id], record.installation == nil, var drives = record.spec.discDrives else { return }
        let worker = record.status.workerProcessIdentifier
        if let answer = await workersDiscDrives(record), answer.count == drives.count {
            drives = zip(drives, answer).map { DiscDrive(disc: $1.disc, isRequired: $0.isRequired) }
        } else if let left, drives.indices.contains(left.index), drives[left.index].disc == left.disc {
            drives[left.index].disc = nil
        } else {
            return
        }
        guard records[id]?.status.workerProcessIdentifier == worker else { return }
        records[id]?.spec.discDrives = drives
        guard let configuration = await library.machine(id: id), configuration.disc != drives.first?.disc else {
            return
        }
        let change =
            drives.first?.disc.map { DiscChange.insert($0, drive: 1, force: false) } ?? .eject(drive: 1, force: false)
        guard (try? await library.record(.disc(change), for: configuration)) != nil else { return }
        // The disc event came before this turn, so the library's Disc row reads config.json again on this one.
        append(.settingsChanged, for: id, name: configuration.name)
    }

    private func workersDiscDrives(_ record: Record) async -> [DiscDrive]? {
        guard let control = record.control, !record.status.state.isFinal else { return nil }
        return try? await answered(by: record.status.id, call: "the disc drives", within: timing.quickAnswer) {
            try await control.discDrives()
        }
    }
}

// MARK: - Agents' leases (ADR-0077)

extension VirtualMachineSupervisor {
    static let leaseCheck = Duration.seconds(1)

    // A request that names the machine by its identifier reads its configuration alone (ADR-0074 point 14).
    public func facts(of id: VirtualMachineID) async throws -> MachineFacts {
        if let configuration = await library.machine(id: id) {
            return MachineFacts(configuration)
        }
        guard let record = records[id] else { throw ServiceError.noSuchMachine(id.description) }
        return MachineFacts(record.spec)
    }

    // The library's machine, else one started from a spec file; only a delete's question counts its snapshots.
    public func facts(of name: String, countingSnapshots: Bool = false) async throws -> MachineFacts {
        let (configuration, record) = try await lookUp(name)
        if let configuration {
            let count = countingSnapshots ? (try? await library.snapshots(of: configuration).count) ?? 0 : 0
            return MachineFacts(configuration, snapshotCount: count)
        }
        guard let record else { throw ServiceError.noSuchMachine(name) }
        return MachineFacts(record.spec)
    }

    // Takes or renews the machine's lease for an agent's session, waiting up to `wait` for another session's to end.
    // A session's first lease of a library machine starts with a snapshot of its disks, which nothing changes before
    // it is taken; a lease that starts within 30 seconds of the person's input in the window starts paused. None is
    // taken or renewed while the machine's run records the Mac's microphone, or its saved memory would (ADR-0144).
    public func takeControl(
        of id: VirtualMachineID, for holder: LeaseHolder, minutes: Int? = nil, waiting wait: Duration = .zero,
        takingSnapshot: Bool = true
    ) async throws -> MachineLease {
        if let minutes, !MachineLease.minutes.contains(minutes) {
            throw ServiceError.invalidInput(
                "A lease lasts \(MachineLease.minutes.lowerBound) to \(MachineLease.minutes.upperBound) minutes.")
        }
        let deadline = ContinuousClock.now + wait
        while true {
            if let start = leaseStarts[id] {
                _ = try? await start.value
            }
            let suspendedRecording = await recordingSuspension(of: id)
            expireLeases()
            if let refused = recordingMachine(id, suspended: suspendedRecording) {
                throw ServiceError.controlRefusedForMicrophone(machine: refused)
            }
            // After the loop's last wait, so that no lease starts between an undo's check and its revert.
            if undoing.contains(id), leases.lease(of: id)?.holder.session != holder.session {
                throw ServiceError.machineBeingReverted(name(of: id))
            }
            let acquisition: LeaseBook.Acquisition
            do {
                acquisition = try leases.acquire(id, by: holder, minutes: minutes, at: .now)
            } catch {
                switch error {
                case .held(let lease):
                    guard ContinuousClock.now < deadline else {
                        throw ServiceError.controlHeld(by: lease.holder.displayName, until: lease.expiresAt)
                    }
                    try await Task.sleep(for: .milliseconds(200))
                    continue
                case .paused(let lease):
                    throw ServiceError.controlPausedByPerson(
                        machine: name(of: id), since: lease.pausedSince ?? .now, interruptedInput: false)
                case .notHeld:
                    throw ServiceError.unknownMachine(id)
                }
            }
            switch acquisition {
            case .renewed(let lease):
                return lease
            case .taken(let lease):
                let start = Task { try await self.begin(lease, takingSnapshot: takingSnapshot) }
                leaseStarts[id] = start
                defer {
                    if leaseStarts[id] == start {
                        leaseStarts[id] = nil
                    }
                }
                return try await start.value
            }
        }
    }

    // The name of a machine whose run records the Mac's microphone, or which restores memory that does: its record's,
    // or the suspended machine's that `suspended` names.
    private func recordingMachine(_ id: VirtualMachineID, suspended: String?) -> String? {
        if recordingRestores.contains(id) { return name(of: id) }
        if let record = records[id], !record.status.state.isFinal {
            return record.spec.frameworkSound?.records == true ? record.status.name : nil
        }
        return suspended
    }

    // The name of a stopped machine whose suspension resumes a run that records the Mac's microphone: a library
    // machine's, or a spec file's while osmatesd keeps its record.
    private func recordingSuspension(of id: VirtualMachineID) async -> String? {
        guard !isActive(id) else { return nil }
        if let machine = await library.machine(id: id) {
            guard machine.takesSound, machine.engine == .virtualization,
                await library.suspension(of: machine)?.suspension?.frameworkSound?.records == true
            else { return nil }
            return machine.name
        }
        guard let record = records[id], let place = suspensionPlace(ofEnded: id),
            suspensions?.held(at: place)?.suspension?.frameworkSound?.records == true
        else { return nil }
        return record.status.name
    }

    // A lease that ends or is paused while it starts does not act (ADR-0074 point 15).
    private func begin(_ lease: MachineLease, takingSnapshot: Bool) async throws -> MachineLease {
        let id = lease.machine
        watchSession(lease.holder.session)
        let machine = await library.machine(id: id)
        let canUndo: Bool
        do {
            canUndo = try await sessionSnapshot(of: machine, for: lease, taking: takingSnapshot)
        } catch {
            if holds(lease) {
                _ = leases.end(id, because: .released)
            }
            throw error
        }
        try await refuseUnlessHeld(lease)
        append(.controlStarted(holder: lease.holder.displayName), for: id, name: name(of: id))
        // A pause during the snapshot was logged before this start, so the log says it again after.
        if let paused = leases.lease(of: id), paused.pausedSince != nil {
            append(.controlPaused(holder: paused.holder.displayName), for: id, name: name(of: id))
        }
        startLeaseWatch()
        let control = records[id]?.status.state.showsScreen == true ? records[id]?.control : nil
        if let control {
            // The book's lease, which a pause during the snapshot changed.
            let state = ControlState(
                leases.lease(of: id) ?? lease, canUndo: canUndo, recorded: (machine?.recording ?? .off) != .off)
            let recent = await queueControl(id) { (try? await control.beginControl(state)) ?? false }.value
            if recent, holds(lease), let paused = leases.pause(id, at: .now) {
                append(.controlPaused(holder: paused.holder.displayName), for: id, name: name(of: id))
                await showControl(on: id)
            }
        }
        try await refuseUnlessHeld(lease)
        let started = leases.lease(of: id) ?? lease
        if let since = started.pausedSince {
            throw ServiceError.controlPausedByPerson(machine: name(of: id), since: since, interruptedInput: false)
        }
        // A recorded machine's lease starts with a screen, before the request that took it acts (ADR-0101 point 5).
        await recording?.leaseStarted(started, screen: control != nil)
        try await refuseUnlessHeld(lease)
        return leases.lease(of: id) ?? lease
    }

    // A pause or a renewal changes the lease, not whose turn it is.
    private static func sameTurn(_ lease: MachineLease?, _ other: MachineLease) -> Bool {
        lease?.holder.session == other.holder.session && lease?.acquiredAt == other.acquiredAt
    }

    private func holds(_ lease: MachineLease) -> Bool {
        Self.sameTurn(leases.lease(of: lease.machine), lease)
    }

    // The lease's end may have marked the session's snapshots before the start wrote its own (ADR-0074 point 15).
    private func refuseUnlessHeld(_ lease: MachineLease) async throws {
        guard !holds(lease) else { return }
        let id = lease.machine
        let end = leases.lastEnd(of: id).flatMap { Self.sameTurn($0.lease, lease) ? $0.reason : nil }
        switch end {
        case .sessionEnded:
            await sessionExited(lease.holder.session)
        case .endedByPerson, .undone, .machineDeleted:
            await markSessionEnded(lease.holder.session, on: [id])
        case .released, .expired, nil:
            break
        }
        throw ServiceError.controlEnded(machine: name(of: id), interruptedInput: false)
    }

    // A machine that is starting is waited for within the call's 30 seconds; after that the call says so (ADR-0031).
    private func sessionSnapshot(of machine: MachineConfiguration?, for lease: MachineLease, taking: Bool) async throws
        -> Bool
    {
        guard let machine else { return false }
        let holder = lease.holder
        let snapshots = taking ? try await library.snapshots(of: machine) : (try? await library.snapshots(of: machine))
        let latest = snapshots?.last { $0.session != nil }?.session
        guard taking, LeaseBook.needsSnapshot(for: holder, latest: latest) else { return latest != nil }
        let id = machine.id
        if records[id]?.status.state == .starting {
            _ = try? await startedMachine(id, allowingPaused: true)
            if records[id]?.status.state == .starting { throw ServiceError.workerNotReady(id) }
        }
        // A lease that already ended, as a killed session's late first request, would leave Undo its snapshot.
        try await refuseUnlessHeld(lease)
        let mark = AgentSessionMark(
            clientKey: holder.clientKey, clientName: holder.name, session: holder.session, startedAt: .now)
        _ = try await takeSnapshot(of: machine, origin: .agentSession(mark), includingMemory: false)
        sessionMachines[holder.session, default: []].insert(id)
        await library.trimSessionSnapshots(of: machine)
        return true
    }

    public func renewControl(of id: VirtualMachineID, by session: AgentSessionID) {
        expireLeases()
        leases.renew(id, by: session, at: .now)
    }

    public func releaseControl(of id: VirtualMachineID, by session: AgentSessionID) async throws {
        expireLeases()
        let lease: MachineLease
        do {
            lease = try leases.release(id, by: session)
        } catch {
            throw ServiceError.invalidInput("This session does not hold the lease of \(name(of: id)).")
        }
        append(.controlEnded(holder: lease.holder.displayName, reason: .released), for: id, name: name(of: id))
        await showControl(on: id)
    }

    // The person used the window, or paused the agent from the app or the CLI.
    private func pauseControl(of id: VirtualMachineID, at time: Date = .now) async {
        expireLeases()
        guard let lease = leases.pause(id, at: time) else { return }
        append(.controlPaused(holder: lease.holder.displayName), for: id, name: name(of: id))
        await showControl(on: id)
    }

    // End Session and Undo: the lease ends, the session's snapshots end with it, and every client asks the person
    // again before it uses the machine.
    private func endSession(on id: VirtualMachineID, because reason: LeaseEnd) async {
        let lease = leases.end(id, because: reason)
        let machine = await library.machine(id: id)
        if let lease {
            append(.controlEnded(holder: lease.holder.displayName, reason: reason), for: id, name: name(of: id))
            await showControl(on: id)
            await markSessionEnded(lease.holder.session, on: [id])
        }
        try? await access?.sessionEnded(on: id, holder: lease?.holder.session, creator: machine?.creator)
    }

    // The book's lease once the reads are done, so a change during them is not undone.
    private func showControl(on id: VirtualMachineID) async {
        guard let control = records[id]?.control, records[id]?.status.state.isFinal == false else { return }
        var shown: (canUndo: Bool, recorded: Bool)?
        if leases.lease(of: id) != nil {
            let machine = await library.machine(id: id)
            shown = (await canUndo(machine), (machine?.recording ?? .off) != .off)
        }
        let state = leases.lease(of: id).map { lease in
            ControlState(
                lease, canUndo: shown?.canUndo ?? false, discardsOnReturn: keptForThePerson.contains(id),
                recorded: shown?.recorded ?? false)
        }
        await queueControl(id) { try? await control.showControl(state) }.value
    }

    // A start that loses its lease to the machine's deletion still fails, with no end to read.
    private func forgetControl(of id: VirtualMachineID) {
        controlMessages[id] = nil
        leases.forgetEnd(of: id)
    }

    // Synchronous, so messages queue in the order osmatesd decided them; the worker sets its copy before it answers.
    @discardableResult
    private func queueControl<Answer: Sendable>(
        _ id: VirtualMachineID, _ send: @escaping @Sendable () async -> Answer
    ) -> Task<Answer, Never> {
        let previous = controlMessages[id]
        let message = Task {
            await previous?.value
            return await send()
        }
        controlMessages[id] = Task { _ = await message.value }
        return message
    }

    func currentLease(of id: VirtualMachineID) -> MachineLease? {
        expireLeases()
        return leases.lease(of: id)
    }

    // A recording's video: the worker of a machine that runs, or, to end one, a worker whatever its machine's state, as
    // one whose machine just stopped (ADR-0101 point 13).
    func videoWorker(of id: VirtualMachineID, running: Bool) -> (any MachineControl)? {
        reapExitedWorkers()
        guard foreignRefusal(id) == nil, let record = records[id], let control = record.control else { return nil }
        guard !running || record.status.state == .running || record.status.state == .paused else { return nil }
        return control
    }

    func answeredVideo<Result: Sendable>(
        by id: VirtualMachineID, call: String, _ operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try await answered(by: id, call: call, within: timing.quickAnswer, operation)
    }

    func libraryMachine(_ machine: AuditMachine) async -> MachineConfiguration? {
        if let id = machine.id, let found = await library.machine(id: id) {
            return found
        }
        guard let name = machine.name else { return nil }
        return try? await library.machines().first { Self.names($0.id, $0.name, name) }
    }

    private func canUndo(_ machine: MachineConfiguration?) async -> Bool {
        guard let machine else { return false }
        return (try? await library.snapshots(of: machine).contains { $0.session != nil }) ?? false
    }

    private func name(of id: VirtualMachineID) -> String {
        records[id]?.status.name ?? events.last { $0.machine == id }?.name ?? id.description
    }

    private func expireLeases() {
        for lease in leases.expire(at: timing.leaseTime()) {
            append(
                .controlEnded(holder: lease.holder.displayName, reason: .expired), for: lease.machine,
                name: name(of: lease.machine))
            if let control = records[lease.machine]?.control {
                queueControl(lease.machine) { try? await control.showControl(nil) }
            }
        }
    }

    private func startLeaseWatch() {
        guard leaseWatch == nil else { return }
        let clock = timing.leaseWatchClock
        leaseWatch = Task { [weak self] in
            while let self, await self.checkLeases() {
                try? await clock.sleep(for: Self.leaseCheck)
            }
        }
    }

    private func checkLeases() -> Bool {
        expireLeases()
        guard leases.leases.isEmpty else { return true }
        leaseWatch = nil
        return false
    }

    // MARK: Sessions

    // A process's session ends with it; a remote one when osmatesd ends it (ADR-0150 point 9).
    private func watchSession(_ session: AgentSessionID) {
        guard sessionMachines[session] == nil else { return }
        sessionMachines[session] = []
        guard let process = session.process else { return }
        processes.watch(process) { [weak self] in
            Task { await self?.sessionExited(session) }
        }
    }

    // An agent's session that ended without a process exiting: its leases end with it.
    public func agentSessionEnded(_ session: AgentSessionID) async {
        guard sessionMachines[session] != nil || leases.leases.values.contains(where: { $0.holder.session == session })
        else { return }
        await sessionExited(session)
    }

    private func sessionExited(_ session: AgentSessionID) async {
        for lease in leases.sessionEnded(session) {
            append(
                .controlEnded(holder: lease.holder.displayName, reason: .sessionEnded), for: lease.machine,
                name: name(of: lease.machine))
            await showControl(on: lease.machine)
        }
        await markSessionEnded(session, on: sessionMachines.removeValue(forKey: session) ?? [])
    }

    private func markSessionEnded(_ session: AgentSessionID, on machines: Set<VirtualMachineID>) async {
        let now = Date.now
        for machine in (try? await library.machines()) ?? [] where machines.contains(machine.id) {
            let turn = Turn(machine: machine.id, kind: .manifests)
            await waitForTurn(turn)
            defer { endTurn(turn) }
            var ended = false
            for var snapshot in (try? await library.snapshots(of: machine)) ?? []
            where snapshot.session?.session == session && snapshot.session?.isLive == true {
                snapshot.session?.endedAt = now
                if (try? await library.updateSnapshot(snapshot, of: machine)) != nil {
                    ended = true
                }
            }
            if ended {
                append(.snapshotsChanged, for: machine.id, name: machine.name)
            }
        }
    }

    // A remote holder from the osmatesd before waits 2 minutes for the next helper (ADR-0150 point 9).
    private func isAlive(_ session: AgentSessionID, clientKey: String) -> Bool {
        switch session {
        case .process(let process):
            return processes.owner(process.processIdentifier) == process
        case .remote(let id):
            if let keepRemote {
                Task { await keepRemote(id, clientKey) }
            } else {
                foundRemote.append((id, clientKey))
            }
            return true
        }
    }

    // Remote's sessions, which learn of the remote holders a restarted osmatesd found, those found before it came too.
    public func keepRemoteSessions(with keep: @escaping @Sendable (RemoteSessionID, String) async -> Void) async {
        keepRemote = keep
        let found = foundRemote
        foundRemote = []
        for (id, clientKey) in found {
            await keep(id, clientKey)
        }
    }

    // A restarted osmatesd ends the sessions whose process is gone, and watches the others (ADR-0010).
    private func endSessionsWithoutProcess(in machines: [MachineConfiguration]) async {
        for machine in machines {
            for snapshot in (try? await library.snapshots(of: machine)) ?? [] {
                guard let mark = snapshot.session, mark.isLive else { continue }
                if isAlive(mark.session, clientKey: mark.clientKey) {
                    watchSession(mark.session)
                    sessionMachines[mark.session, default: []].insert(machine.id)
                } else {
                    await markSessionEnded(mark.session, on: [machine.id])
                }
            }
        }
    }

    // The lease a worker showed outlives a restart while its session's process runs, and a clone kept for the person
    // stays so.
    private func adoptControl(of assignment: MachineAssignment) async {
        if assignment.keptForThePerson {
            keptForThePerson.insert(assignment.spec.id)
        }
        guard let lease = assignment.control else { return }
        guard leases.adopt(lease, holderAlive: isAlive(lease.holder.session, clientKey: lease.holder.clientKey))
        else { return }
        watchSession(lease.holder.session)
        startLeaseWatch()
    }

    private func withControl(_ assignment: MachineAssignment) async -> MachineAssignment {
        var assignment = assignment
        expireLeases()
        assignment.control = leases.lease(of: assignment.spec.id)
        assignment.canUndo = await canUndo(library.machine(id: assignment.spec.id))
        assignment.keptForThePerson = keptForThePerson.contains(assignment.spec.id)
        assignment.guestNotice = await guestNotice(for: assignment.spec.id)
        return assignment
    }

    // MARK: The person

    public func control(_ change: PersonControl, of name: String) async throws -> MachineLease? {
        let id = try await facts(of: name).id
        expireLeases()
        guard let lease = leases.lease(of: id) else {
            throw ServiceError.invalidInput("No agent drives \(name).")
        }
        if change != .end {
            try await refuseIfSuspended(id)
        }
        switch change {
        case .pause:
            await pauseControl(of: id)
        case .resume:
            guard let resumed = leases.resume(id, at: .now) else { return lease }
            append(.controlResumed(holder: resumed.holder.displayName), for: id, name: self.name(of: id))
            // A kept clone's stop may take its diff first, and the agent drives meanwhile.
            let kept = keptForThePerson.remove(id) != nil
            await showControl(on: id)
            if kept {
                try? await discardClone(id, workspace: .take)
            }
        case .end:
            await endSession(on: id, because: .endedByPerson)
        }
        return leases.lease(of: id)
    }

    // Ends the session and reverts the machine's disks to its latest session snapshot, turning it off and starting it
    // again if it runs (ADR-0077 point 10), only while that is still the snapshot the person confirmed. A lease start
    // under way, with its snapshot, ends before the check, and none starts after it until the undo ends. The machine is
    // saved first, as its policy says, and a save that fails leaves the session going (ADR-0079).
    public func undoAgentSession(of name: String, expecting expected: SnapshotRecord.ID) async throws
        -> RevertResult
    {
        let machine = try await library.machine(named: name)
        await waitForLeaseStart(of: machine.id)
        guard !undoing.contains(machine.id) else { throw ServiceError.machineBeingReverted(machine.name) }
        undoing.insert(machine.id)
        defer { undoing.remove(machine.id) }
        guard let snapshot = try await library.snapshots(of: machine).last(where: { $0.session != nil }),
            let session = snapshot.session
        else {
            throw ServiceError.invalidInput("\(machine.name) has no snapshot of an agent's session to go back to.")
        }
        guard snapshot.id == expected else {
            throw ServiceError.sessionSnapshotChanged(machine: machine.name, latest: snapshot.name)
        }
        return try await revert(machine, to: snapshot, undoing: session)
    }

    // A start that ended is not waited for again while its caller has yet to clear it.
    private func waitForLeaseStart(of id: VirtualMachineID) async {
        var waited: Task<MachineLease, any Error>?
        while let start = leaseStarts[id], start != waited {
            _ = try? await start.value
            waited = start
        }
    }

    // A run's throwaway clone goes when its run ends, unless the person has taken it from the agent: then it stays
    // until they give control back, or its worker says nobody sees it any more (ADR-0085). A kept clone's workspace
    // goes at once when the run took its diff or was cancelled, and otherwise waits for the stop's diff (ADR-0082).
    // It returns once the clone is gone or kept, so the next run finds its place free (ADR-0033 point 7).
    public func discardRunClone(_ id: VirtualMachineID, workspace: WorkspaceAtStop) async throws {
        reapExitedWorkers()
        expireLeases()
        // Its worker handed the mark back to this osmatesd (ADR-0124 point 9).
        if keptForThePerson.contains(id) { return }
        if personsHold(on: id) != nil {
            if workspace != .take, let clone = try? await library.machines().first(where: { $0.id == id }),
                clone.workspace != nil
            {
                try? await forgetWorkspace(of: clone)
            }
            // The person may have resumed or ended the agent's session meanwhile.
            if personsHold(on: id) != nil {
                keptForThePerson.insert(id)
                await showControl(on: id)
                return
            }
        }
        try await discardClone(id, workspace: workspace)
        try await waitUntilDiscarded(id)
    }

    // The forced stop's bounds and the worker's exit, from the end of a diff the stop takes (ADR-0060, ADR-0082).
    private func waitUntilDiscarded(_ id: VirtualMachineID) async throws {
        let bound =
            timing.stopTimeout + timing.powerOffTimeout + timing.forceQuitTimeout + timing.turnOffWait
            + timing.workerExit
        var deadline = SuspendingClock.now + bound
        while !Task.isCancelled {
            if takingDiffs[id] != nil {
                deadline = SuspendingClock.now + bound
            } else if await isDiscarded(id) {
                return
            }
            guard SuspendingClock.now < deadline else {
                let problem: HostText =
                    isActive(id) ? "it did not stop within \(host: bound.spoken)." : "it stopped but was not deleted."
                throw ServiceFailure(explanation: Explanation(problem: problem))
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // Deleted, or kept with the workspace whose diff was not taken (ADR-0082).
    private func isDiscarded(_ id: VirtualMachineID) async -> Bool {
        guard !isActive(id) else { return false }
        guard let clone = await library.machine(id: id) else { return true }
        return clone.workspace?.outstanding != nil
    }

    private func personsHold(on id: VirtualMachineID) -> MachineLease? {
        guard let lease = leases.lease(of: id), lease.isPaused, records[id]?.status.state.isFinal == false else {
            return nil
        }
        return lease
    }

    // A running clone is deleted once it stops, a stopped one at once, but for one that keeps a workspace whose diff
    // the stop was to take. Nothing of the guest is kept, so its worker turns it off at once; a stop that takes the
    // workspace's diff first, or a worker that has not checked in, stops as any ephemeral machine's.
    private func discardClone(_ id: VirtualMachineID, workspace: WorkspaceAtStop) async throws {
        reapExitedWorkers()
        let hasWorkspace = await library.machine(id: id)?.workspace != nil
        let takesDiff = workspace == .take && hasWorkspace
        if let record = records[id], !record.status.state.isFinal {
            _ = try await stop(id, force: record.control != nil && !takesDiff, workspace: workspace)
        } else if let clone = try await library.machines().first(where: { $0.id == id }) {
            if workspace == .take, clone.workspace != nil { return }
            try await deleteMachine(named: clone.name)
        }
    }

    public func acquireControl(of machine: String, minutes: Int?, waiting wait: Duration) async throws -> MachineLease {
        throw ServiceError.invalidInput("Only an agent's session takes a machine's lease.")
    }

    public func releaseControl(of machine: String) async throws {
        throw ServiceError.invalidInput("Only an agent's session gives a machine's lease back.")
    }
}

// MARK: - Updates (ADR-0093)

extension VirtualMachineSupervisor {
    // An announcement older than this, of a bundle whose lock is free, is of a worker that ended.
    static let foreignAnnouncementLimit = Duration.seconds(30)

    // A worker of another build, or one of this build that has not rejoined, holds the bundle: starting, changing or
    // deleting it would meet the machine it runs (ADR-0093 point 14).
    func refuseHeldElsewhere(_ machine: MachineConfiguration) async throws {
        if let held = foreign[machine.id], !held.worker.state.isFinal {
            throw ServiceError.machineInUse(machine.name, holder: Self.lock(of: held.worker))
        }
        guard let holder = await library.holder(of: machine.id) else { return }
        if let record = records[machine.id], record.isWorker(holder.pid) { return }
        throw ServiceError.machineInUse(machine.name, holder: holder)
    }

    private static func lock(of worker: ForeignWorker) -> WorkerLock {
        WorkerLock(pid: worker.pid, build: worker.build, machine: worker.machine, name: worker.name)
    }

    // A worker of another build keeps its machine until `end` or its own quit; none of this osmatesd's requests reach
    // it but those.
    // One whose owner ended while osmatesd was away is asked to shut down, once (ADR-0124 point 9).
    public func announce(_ worker: ForeignWorker, control: any ForeignControl) {
        let before = foreign[worker.machine]?.worker.state
        foreign[worker.machine] = ForeignMachine(worker: worker, control: control, seen: .now)
        if before != worker.state {
            append(
                .state(worker.state, detail: Self.foreignDetail(worker)), for: worker.machine, name: worker.name)
        }
        if !worker.state.isFinal, ownerGone.contains(worker.machine) {
            endOwnedForeign(worker.machine)
        }
    }

    private func endOwnedForeign(_ id: VirtualMachineID) {
        ownerGone.remove(id)
        Task { _ = try? await endForeign(id, .shutDown) }
    }

    private static func foreignDetail(_ worker: ForeignWorker) -> String {
        "It runs in a worker of OSMates \(worker.build) (process \(worker.pid)); suspend or stop it to finish the update."
    }

    // Once its lock is free and it said it ended, or said nothing for `foreignAnnouncementLimit`; an ephemeral machine
    // goes then, as at its stop here (ADR-0124 point 9).
    private func pruneForeign() async {
        for (id, held) in foreign {
            let isQuiet = ContinuousClock.now - held.seen > Self.foreignAnnouncementLimit
            guard held.worker.state.isFinal || isQuiet, await library.holder(of: id) == nil else { continue }
            if foreign[id]?.seen == held.seen {
                foreign[id] = nil
                Task { await removeIfEphemeral(id) }
            }
        }
    }

    func foreignStatus(of machine: MachineConfiguration) -> VirtualMachineStatus? {
        guard let held = foreign[machine.id], records[machine.id].map({ $0.status.state.isFinal }) ?? true else {
            return nil
        }
        return VirtualMachineStatus(
            id: machine.id, name: machine.name, state: held.worker.state, workerProcessIdentifier: held.worker.pid,
            detail: Self.foreignDetail(held.worker), display: machine.display, workerBuild: held.worker.build)
    }

    func foreignRefusal(_ id: VirtualMachineID) -> ServiceError? {
        guard records[id] == nil || records[id]?.status.state.isFinal == true, let held = foreign[id],
            !held.worker.state.isFinal
        else { return nil }
        return .machineInUse(held.worker.name, holder: Self.lock(of: held.worker))
    }

    // `vm suspend`, `vm stop` and a drain end such a machine through its worker, which asks nothing (ADR-0091 point 4).
    func endForeign(_ id: VirtualMachineID, _ way: QuitWay) async throws -> Bool {
        guard records[id].map({ $0.status.state.isFinal }) ?? true, let held = foreign[id], !held.worker.state.isFinal
        else { return false }
        try await answered(by: id, call: "the end", within: timing.quickAnswer) { try await held.control.end(way) }
        return true
    }

    // An osmatesd of the installed build lists only machines in workers of another build (ADR-0093 point 6).
    public func updateItems(foreignOnly: Bool) async -> [UpdatePlan.Item] {
        await pruneForeign()
        var items = foreign.values.map { held in
            let worker = held.worker
            return UpdatePlan.Item(
                id: worker.machine.description, name: worker.name, kind: .foreignMachine, library: true,
                engine: worker.engine, engineRevision: worker.engineRevision, memory: worker.memory,
                holds: !worker.state.isFinal, state: worker.state.rawValue, refusal: worker.refusal, build: worker.build
            )
        }
        guard !foreignOnly else { return items }
        reapExitedWorkers()
        let machines = (try? await library.machines()) ?? []
        for (id, record) in records where !record.status.state.isFinal && record.installation == nil {
            guard foreign[id] == nil else { continue }
            let configuration = machines.first { $0.id == id }
            items.append(
                UpdatePlan.Item(
                    id: id.description, name: record.status.name, kind: .machine, library: configuration != nil,
                    engine: record.spec.boot.engine == .hypervisor, engineRevision: build?.engine,
                    memory: record.spec.memorySize, holds: true, state: record.status.state.rawValue,
                    refusal: await suspendRefusal(of: id, ephemeral: configuration?.isEphemeral == true)))
        }
        for creation in (try? await library.creations()) ?? [] {
            guard case .inProgress(let step, _) = status(of: creation).state else { continue }
            let holds = creation.phase != .download || records[creation.id] != nil
            items.append(
                UpdatePlan.Item(
                    id: creation.id.description, name: creation.name, kind: .creation, holds: holds,
                    state: step.description, step: holds ? .holds : .paused,
                    reason: holds ? nil : "The next osmatesd goes on with it."))
        }
        return items
    }

    // In SuspendRefusal's words, from the worker within a quick answer; nil when it can suspend now.
    private func suspendRefusal(of id: VirtualMachineID, ephemeral: Bool) async -> String? {
        guard let record = records[id] else { return SuspendRefusal.notRunning.description }
        if ephemeral {
            return "a temporary machine ends when it stops"
        }
        guard record.spec.suspension != nil else { return SuspendRefusal.noPlace.description }
        guard let control = record.control else { return SuspendRefusal.starting.description }
        do {
            let refusal = try await answered(by: id, call: "whether it can suspend", within: timing.quickAnswer) {
                try await control.suspendRefusal()
            }
            return refusal?.description
        } catch {
            return "its worker did not say whether it can: \((error as? ServiceError)?.description ?? "\(error)")"
        }
    }

    // The drain stops the downloads, which the next osmatesd goes on with as after a restart (ADR-0093 point 7).
    public func pauseCreationsForUpdate() async {
        let creations = (try? await library.creations()) ?? []
        for creation in creations where creation.phase == .download && records[creation.id] == nil {
            guard let task = activeCreations[creation.id]?.task else { continue }
            pausedForUpdate.insert(creation.id)
            task.cancel()
        }
    }

    // What runs here, for the refusal of an outdated osmatesd: "debian-13, windows-11 and 2 jobs".
    public func runningNames() async -> [String] {
        reapExitedWorkers()
        let own = records.values.filter { !$0.status.state.isFinal }.map(\.status.name)
        return (own + foreign.values.filter { !$0.worker.state.isFinal }.map(\.worker.name)).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    // Starts, or starts from its disk once the memory the update saved, which did not load, is discarded.
    public func isStarting(_ id: VirtualMachineID) -> Bool {
        records[id]?.status.state == .starting || discardingUpdatesMemory.contains(id)
    }

    // Runs by its record here, by an announcement or by another process's lock.
    public func runs(_ machine: MachineConfiguration) async -> Bool {
        if isActive(machine.id) { return true }
        if let held = foreign[machine.id], !held.worker.state.isFinal { return true }
        return await library.holder(of: machine.id) != nil
    }

    // The configured memory of what runs or starts in this osmatesd's workers, installations included, and in workers of
    // another build, which a start at login weighs (ADR-0123 point 9).
    public func memoryInUse() async -> UInt64 {
        reapExitedWorkers()
        await pruneForeign()
        let own = records.filter { !$0.value.status.state.isFinal && foreign[$0.key] == nil }.map(
            \.value.spec.memorySize)
        let others = foreign.values.filter { !$0.worker.state.isFinal }.map(\.worker.memory)
        return (own + others).reduce(0, +)
    }

    // Runs anywhere: none of this osmatesd's workers, and no other process, holds a library machine (ADR-0093 point 7).
    public func anyMachineRuns() async -> Bool {
        reapExitedWorkers()
        if records.values.contains(where: { !$0.status.state.isFinal }) { return true }
        await pruneForeign()
        if foreign.values.contains(where: { !$0.worker.state.isFinal }) { return true }
        for machine in (try? await library.machines()) ?? [] where await library.holder(of: machine.id) != nil {
            return true
        }
        return false
    }

    // A creation that copies a handed file or has a worker; a download goes on in the next osmatesd.
    public func hasHoldingCreations() async -> Bool {
        let creations = (try? await library.creations()) ?? []
        return creations.contains { creation in
            guard case .inProgress = status(of: creation).state else { return false }
            return creation.phase != .download || records[creation.id] != nil
        }
    }

    // The choices of the machine's run, which the next osmatesd's start makes again.
    public func startOptions(of machine: MachineConfiguration) -> StartOptions? {
        records[machine.id].map { choice(of: $0, for: machine) }
    }
}

// MARK: - macOS places (ADR-0104)

extension VirtualMachineSupervisor {
    static let queueCheck = Duration.seconds(1)

    // A place a start or an installation took, until its worker's record holds it.
    struct Place: Sendable, Equatable {
        var name: String
        var isMacOS: Bool
    }

    // Library machines in workers of another build: every one holds the edition's place, and a macOS machine on
    // Virtualization.framework one of the framework's.
    private func foreignPlaces(_ limit: StartLimit, besides excluded: VirtualMachineID?) async
        -> [VirtualMachineID: String]
    {
        let others = foreign.values.filter {
            !$0.worker.state.isFinal && $0.worker.machine != excluded && (limit == .edition || !$0.worker.engine)
        }
        guard !others.isEmpty else { return [:] }
        let machines = limit == .macOS ? (try? await library.machines()) ?? [] : []
        var holders: [VirtualMachineID: String] = [:]
        for held in others {
            guard
                limit == .edition || machines.first(where: { $0.id == held.worker.machine })?.operatingSystem == .macOS
            else { continue }
            holders[held.worker.machine] = held.worker.name
        }
        return holders
    }

    // osmatesd's own: its runs and ending workers, the places kept through a revert or a restart, and those a start or
    // an installation took.
    private func ownPlaces(_ limit: StartLimit, besides excluded: VirtualMachineID?) -> [VirtualMachineID: String] {
        var places: [VirtualMachineID: String] = [:]
        for (id, record) in records where id != excluded && (limit == .edition || record.spec.system == .macOS) {
            let endingRuns = record.endingWorker.map(launcher.isRunning) ?? false
            if MachinePlaces.holdsOne(state: record.status.state, endingWorkerRuns: endingRuns)
                || keptPlaces.contains(id)
            {
                places[id] = record.status.name
            }
        }
        for (id, place) in reservedPlaces where id != excluded && (limit == .edition || place.isMacOS) {
            places[id] = place.name
        }
        return places
    }

    private func holders(_ limit: StartLimit, besides excluded: VirtualMachineID?, foreign: [VirtualMachineID: String])
        -> [String]
    {
        foreign.merging(ownPlaces(limit, besides: excluded)) { _, own in own }.values
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // Those already in line take the places that free first (ADR-0104 point 9).
    private func taken(
        _ limit: StartLimit, of bound: Int, besides excluded: VirtualMachineID, foreign: [VirtualMachineID: String]
    ) -> [String] {
        let holders = holders(limit, besides: excluded, foreign: foreign)
        let ahead = startLine.waiting(for: limit, besides: excluded).map(\.name)
        return holders + ahead.prefix(max(0, bound - holders.count))
    }

    private func ownHolderNames(_ limit: StartLimit, besides excluded: VirtualMachineID?) -> [String] {
        ownPlaces(limit, besides: excluded).values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // Takes a place for a start, or says which limit refuses it: the framework's first, since Pro would not lift it
    // (ADR-0104, ADR-0164). `pastEdition`: an update's bring-back, which takes back what the update took away. What it
    // counts is read in one turn with the reservation, after its last wait.
    private func takePlace(
        for id: VirtualMachineID, name: String, isMacOS: Bool, canWait: Bool, pastEdition: Bool = false
    ) async -> ServiceError? {
        let entitlement = await editions.entitlement()
        let foreignMacOS = isMacOS ? await foreignPlaces(.macOS, besides: id) : [:]
        let foreignAll = await foreignPlaces(.edition, besides: id)
        if isMacOS {
            if let running = identifierHolder(of: id, foreign: foreignMacOS) {
                return .machineIdentifierInUse(machine: name, running: running)
            }
            let taken = taken(.macOS, of: MacOSSlots.count, besides: id, foreign: foreignMacOS)
            if taken.count >= MacOSSlots.count {
                return .macOSMachineLimit(machine: name, running: taken, othersHoldSlots: false, canWait: canWait)
            }
        }
        if !pastEdition, let limit = entitlement.machineLimit {
            let taken = taken(.edition, of: limit, besides: id, foreign: foreignAll)
            if taken.count >= limit {
                return .editionMachineLimit(machine: name, running: taken, entitlement, canWait: canWait)
            }
        }
        reservedPlaces[id] = Place(name: name, isMacOS: isMacOS)
        return nil
    }

    private static func limit(of refusal: ServiceError) -> StartLimit {
        if case .macOSMachineLimit = refusal { .macOS } else { .edition }
    }

    // A place that frees; a machine with the same identifier is the person's to stop.
    private static func waitsInLine(_ refusal: ServiceError) -> Bool {
        if case .machineIdentifierInUse = refusal { false } else { true }
    }

    // The machine holding a macOS place whose bundle has the same machine identifier: a second copy running at once
    // gets a new identity from macOS (ADR-0132 point 7, ADR-0176). Both files are read in the turn that takes the
    // place, so two starts can't both pass.
    private func identifierHolder(of id: VirtualMachineID, foreign: [VirtualMachineID: String]) -> String? {
        guard let identifier = library.machineIdentifier(of: id) else { return nil }
        return foreign.merging(ownPlaces(.macOS, besides: id)) { _, own in own }
            .filter { library.machineIdentifier(of: $0.key) == identifier }.values
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }.first
    }

    // A machine in line reads as starting, with its wait; one the line handed on reads as starting until its launch.
    private func waitingStatus(of machine: MachineConfiguration) -> VirtualMachineStatus? {
        if let wait = lineWait(of: machine.id) {
            return VirtualMachineStatus(
                id: machine.id, name: machine.name, state: .starting, detail: wait.description,
                display: machine.display, startWait: wait)
        }
        if handedOn[machine.id] != nil, records[machine.id].map({ $0.status.state.isFinal }) ?? true {
            return VirtualMachineStatus(id: machine.id, name: machine.name, state: .starting, display: machine.display)
        }
        return nil
    }

    private func lineWait(of id: VirtualMachineID, besides excluded: VirtualMachineID? = nil) -> StartWait? {
        guard let entry = startLine.entry(id) else { return nil }
        return startLine.wait(for: id, in: entry.waitsFor, running: ownHolderNames(entry.waitsFor, besides: excluded))
    }

    private func enqueueStart(_ machine: MachineConfiguration, options: StartOptions, waitingFor refusal: ServiceError)
        -> VirtualMachineStatus
    {
        startLine.enqueue(
            StartLine.Entry(
                id: machine.id, name: machine.name, kind: .start(options), isMacOS: machine.operatingSystem == .macOS,
                waitsFor: Self.limit(of: refusal)))
        watchQueue()
        let status =
            waitingStatus(of: machine)
            ?? VirtualMachineStatus(id: machine.id, name: machine.name, state: .starting, display: machine.display)
        append(.state(.starting, detail: status.detail), for: machine.id, name: machine.name)
        return status
    }

    // A creation's installation or set-up boot past a limit waits its turn, and holds the place it is handed until its
    // worker's record does. One the framework refused goes back to the front, and lets go of its place once there.
    private func takePlace(
        for spec: VirtualMachineSpec, again: Bool = false, progress: (CreationStep) -> Void
    ) async throws {
        let id = spec.id
        let isMacOS = spec.system == .macOS
        let waitsFor: StartLimit
        if again {
            // An update's drain that began while its worker ended has emptied the line.
            try await gate.allowLaunch()
            waitsFor = .macOS
        } else {
            guard let refusal = await takePlace(for: id, name: spec.name, isMacOS: isMacOS, canWait: true) else {
                return
            }
            waitsFor = Self.limit(of: refusal)
        }
        progress(waitsFor == .macOS ? .waitingForMacOS : .waitingForMachine)
        let entry = StartLine.Entry(id: id, name: spec.name, kind: .installation, isMacOS: isMacOS, waitsFor: waitsFor)
        if again {
            startLine.putBackFirst(entry)
        } else {
            startLine.enqueue(entry)
        }
        watchQueue()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wait: CheckedContinuation<Void, any Error>) in
                installationWaits[id] = wait
                if again {
                    releasePlace(of: id)
                }
            }
        } onCancel: {
            Task { await self.endStartWait(of: id, because: .cancelled) }
        }
    }

    private func releasePlace(of id: VirtualMachineID) {
        let reserved = reservedPlaces.removeValue(forKey: id) != nil
        let kept = keptPlaces.remove(id) != nil
        if reserved || kept {
            handOnPlace()
        }
    }

    // Looks at what waits in line now, not at the line's next check (ADR-0164 point 11).
    public func editionChanged() {
        handOnPlace()
    }

    private func handOnPlace() {
        guard !startLine.isEmpty else { return }
        guard !handingOn else {
            handOnAgain = true
            return
        }
        handingOn = true
        Task { await handOn() }
    }

    // First in, first out within each limit: a start runs its whole start again, so a refusal of its own fails it and
    // the next is tried.
    private func handOn() async {
        defer { handingOn = false }
        repeat {
            handOnAgain = false
            while let next = await nextInLine() {
                guard startLine.entry(next.id) == next else { continue }
                startLine.remove(next.id)
                reservedPlaces[next.id] = Place(name: next.name, isMacOS: next.isMacOS)
                switch next.kind {
                case .installation:
                    guard let wait = installationWaits.removeValue(forKey: next.id) else {
                        reservedPlaces[next.id] = nil
                        continue
                    }
                    handedOn[next.id] = next
                    wait.resume()
                case .start(let options):
                    handedOn[next.id] = next
                    do {
                        _ = try await startMachine(named: next.id.description, options: options, handedOn: true)
                    } catch {
                        handedOn[next.id] = nil
                        await noteWaitEnded(next, state: .failed, failure: Explanation(error))
                    }
                    reservedPlaces[next.id] = nil
                }
            }
        } while handOnAgain
    }

    // The first entry every limit it needs has room for. Nothing is handed on once an update began, and no macOS start
    // while one the framework refused waits for one of osmatesd's machines to let go. The edition is read again, so a
    // change of it runs the line again.
    private func nextInLine() async -> StartLine.Entry? {
        guard !startLine.isEmpty, !gate.isDraining, await !gate.isOutdated() else { return nil }
        let entitlement = await editions.entitlement()
        let foreignMacOS = await foreignPlaces(.macOS, besides: nil)
        let foreignAll = await foreignPlaces(.edition, besides: nil)
        var room: [StartLimit: Int] = [
            .macOS: MacOSSlots.count - holders(.macOS, besides: nil, foreign: foreignMacOS).count
        ]
        if let blockers = refusedWhile {
            if Set(ownPlaces(.macOS, besides: nil).keys).isSuperset(of: blockers) {
                room[.macOS] = 0
            } else {
                refusedWhile = nil
            }
        }
        if let limit = entitlement.machineLimit {
            room[.edition] = limit - holders(.edition, besides: nil, foreign: foreignAll).count
        }
        startLine.noteWaits(room: room)
        return startLine.next(room: room)
    }

    // A worker that ended without a report, or an ending worker that exited, frees a place nothing else notices; a
    // change of the edition too.
    private func watchQueue() {
        guard queueWatch == nil else { return }
        let clock = timing.queueWatchClock
        queueWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await clock.sleep(for: Self.queueCheck)
                guard let self, await self.checkQueue() else { return }
            }
        }
    }

    private func checkQueue() -> Bool {
        guard !startLine.isEmpty else {
            queueWatch = nil
            return false
        }
        reapExitedWorkers()
        handOnPlace()
        return true
    }

    private enum WaitEnd {
        // A stop, a delete, Cancel Start or a cancel of its job.
        case cancelled
        case update(ServiceError)
    }

    @discardableResult
    private func endStartWait(of id: VirtualMachineID, because end: WaitEnd) async -> Bool {
        guard let entry = startLine.remove(id) else { return false }
        await endWait(entry, because: end)
        return true
    }

    private func endWait(_ entry: StartLine.Entry, because end: WaitEnd) async {
        switch (entry.kind, end) {
        case (.installation, .cancelled):
            installationWaits.removeValue(forKey: entry.id)?.resume(throwing: CancellationError())
        case (.installation, .update(let refusal)):
            installationWaits.removeValue(forKey: entry.id)?.resume(throwing: refusal)
        case (.start, .cancelled):
            await noteWaitEnded(entry, state: .stopped, failure: nil)
        case (.start, .update(let refusal)):
            await noteWaitEnded(entry, state: .stopped, failure: refusal.explanation)
        }
    }

    private func noteWaitEnded(_ entry: StartLine.Entry, state: VirtualMachineState, failure: Explanation?) async {
        let detail = failure?.description ?? "Its start, which waited for a machine to stop, was cancelled."
        if records[entry.id] != nil {
            return update(entry.id) { status in
                status.state = state
                status.detail = detail
                status.failure = failure
            }
        }
        guard let machine = try? await library.machines().first(where: { $0.id == entry.id }) else {
            return append(.state(state, detail: detail), for: entry.id, name: entry.name)
        }
        let status = VirtualMachineStatus(
            id: machine.id, name: machine.name, state: state, detail: detail, display: machine.display,
            failure: failure)
        records[machine.id] = Record(spec: library.spec(for: machine), status: status, stoppedAt: .now)
        append(.state(state, detail: detail), for: machine.id, name: machine.name)
    }

    // A start the line handed on that the framework refused waits at the front again while one of osmatesd's machines
    // holds a place: it starts once one of those lets go, not at once (ADR-0104 point 10). A creation's installation or
    // set-up boot keeps its place until its worker has ended, and then goes back to the front. The state turns stopped
    // without update(), which would tell a stop and hand the line on.
    private func waitsAgain(_ id: VirtualMachineID, after record: Record) -> Bool {
        guard var entry = handedOn.removeValue(forKey: id) else { return false }
        let own = ownPlaces(.macOS, besides: id)
        guard !own.isEmpty else { return false }
        refusedWhile = Set(own.keys)
        records[id]?.status.state = .stopped
        records[id]?.status.detail = nil
        records[id]?.stoppedAt = .now
        // The refused run lets go of its network as a stop does; the start at its turn leases it again (ADR-0148).
        if let lease = records[id]?.sharedNetwork {
            records[id]?.sharedNetwork = nil
            let networks = networks
            Task { await networks.release(lease) }
        }
        if entry.kind == .installation {
            records[id]?.waitsForPlace = true
            return true
        }
        entry.waitsFor = .macOS
        startLine.putBackFirst(entry)
        watchQueue()
        let wait = lineWait(of: id, besides: id)
        append(.state(.starting, detail: wait?.description), for: id, name: record.status.name)
        return true
    }

    // What a worker's start failure says, with what only osmatesd knows: the machine's name, its own macOS machines,
    // the creation's file, a change of macOS and the Mac's macOS at the machine's installation.
    private func words(_ cause: StartFailure, of record: Record) async -> ServiceError {
        let (id, name) = (record.spec.id, record.status.name)
        switch cause {
        case .network(var problem):
            problem.systemChange = systemChange()
            return .networkUnavailable(machine: await libraryName(of: id), problem)
        case .machineLimit:
            let own = ownHolderNames(.macOS, besides: id)
            let isLibrary = await libraryName(of: id) != nil
            return .macOSMachineLimit(
                machine: name, running: own, othersHoldSlots: own.count < MacOSSlots.count,
                canWait: isLibrary && own.count >= MacOSSlots.count)
        case .noRoom(let volume, _):
            let creation = record.installation != nil ? name : nil
            return .volumeFilled(
                volume: volume, purpose: creation == nil ? .start : .creation, creation: creation, file: nil)
        case .restoreImage(let problem):
            let creation = try? await library.creations().first { $0.id == id }
            return .restoreImageRefused(
                creation: name, file: creation?.installationFile?.name ?? "the restore image", problem)
        case .hardwareModelUnsupported:
            let machine = try? await library.machines().first { $0.id == id }
            return .hardwareModelUnsupported(
                machine: name, installedOn: machine?.source?.installedOn, runningOn: library.hostBuild)
        }
    }

    // The build the memory was saved on, against this Mac's: memory saved before some macOS updates does not load.
    private func notRestored(_ record: Record, because reason: String) async -> ServiceError {
        var held: HeldSuspension?
        if let machine = try? await library.machines().first(where: { $0.id == record.spec.id }) {
            held = await library.suspension(of: machine)
        } else if let folder = record.spec.suspension {
            held = suspensions?.held(at: SuspensionFiles(url: folder))
        }
        return .suspensionNotRestored(
            machine: record.status.name, engine: record.spec.boot.engine, savedOn: held?.suspension?.hostBuild,
            runningOn: library.hostBuild, reason: reason)
    }

    private func systemChange() -> HostSystemChange? {
        guard let systems else { return nil }
        return HostSystemChange.between(systems.lastNetworked(), systems.current())
    }

    // Nil for a machine from a spec file and a creation, which no start without a network or line takes.
    private func libraryName(of id: VirtualMachineID) async -> String? {
        (try? await library.machines().first { $0.id == id })?.name
    }

    // Cancel Start, and a cancel of the start's job.
    public func cancelStartWait(of id: VirtualMachineID) async {
        await endStartWait(of: id, because: .cancelled)
    }

    // When an update's drain begins, the line hands nothing on and every entry ends with what holds the update
    // (ADR-0093 point 7).
    public func endStartLineForUpdate() async {
        let refusal: ServiceError
        do {
            try await gate.allowLaunch()
            return
        } catch let error as ServiceError {
            refusal = error
        } catch {
            return
        }
        for entry in startLine.drain() {
            await endWait(entry, because: .update(refusal))
        }
    }
}

extension VirtualMachineState {
    // A paused machine's guest is held, and its screen still shows (ADR-0046).
    fileprivate var showsScreen: Bool { self == .running || self == .paused }
}

extension Error {
    // The gate refused a step of an outdated osmatesd (ADR-0093 point 5).
    var isUpdatePending: Bool {
        if case .updatePending = self as? ServiceError { true } else { false }
    }
}

// MARK: - Programs in the guest (ADR-0131)

// Who asked for a revert, which the guest hears of; nil is the person.
public enum RevertContext {
    @TaskLocal public static var by: GuestNotice.Revert.Who?
}

// Called once the machine is saved before a program's revert, with whether a snapshot was taken first.
public typealias GuestAnswering = @Sendable (_ savedFirst: Bool) async -> Void

extension VirtualMachineSupervisor {
    public func guestAsks(_ call: GuestHostCall, worker: Int32, for id: VirtualMachineID) async throws
        -> GuestHostAnswer?
    {
        guard let guestRequests else {
            throw ServiceError.invalidInput("This osmatesd takes no requests from programs in its machines.")
        }
        return try await guestRequests.ask(call, worker: worker, for: id)
    }

    // Taken only from the machine's current worker, as a report is (ADR-0078).
    public func isCurrentWorker(_ worker: Int32, of id: VirtualMachineID) -> Bool {
        records[id]?.isWorker(worker) == true
    }

    // In the machine's settings turn, so that a grant changed meanwhile is served after it, not overtaken (ADR-0160).
    public func credentialRoutes(gateway: IPAddress, worker: Int32, for id: VirtualMachineID) async throws
        -> CredentialRoutes?
    {
        guard let record = records[id], record.isWorker(worker), !record.status.state.isFinal else {
            throw ServiceError.unknownMachine(id)
        }
        guard let broker else { return nil }
        try Self.checkGateway(gateway)
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        guard records[id]?.isWorker(worker) == true else { throw ServiceError.unknownMachine(id) }
        // A spec file's machine holds no grants.
        guard let configuration = await library.machine(id: id) else { return nil }
        return try await broker.serve(configuration, gateway: gateway)
    }

    public func admitCredentialFlow(sourcePort: UInt16, host: CredentialHost, worker: Int32, for id: VirtualMachineID)
        async throws
    {
        guard let record = records[id], record.isWorker(worker), !record.status.state.isFinal, let broker else {
            throw ServiceError.unknownMachine(id)
        }
        try await broker.admit(sourcePort: sourcePort, host: host, machine: id)
    }

    // The worker ends a view when its socket closes, its input passes the bounds or the machine stops; a stop ends
    // what osmatesd still counts too, so the trail has each view's end once.
    public func remoteViewEnded(_ view: UUID, _ end: RemoteViewEnd, worker: Int32, for id: VirtualMachineID)
        async throws
    {
        guard let record = records[id], record.isWorker(worker) else { throw ServiceError.unknownMachine(id) }
        await recordViewEnd(view, of: id, name: record.status.name, end)
    }

    // The control of a machine whose worker a live change reaches: neither ended nor stopping.
    func liveControl(of id: VirtualMachineID) -> (any MachineControl)? {
        guard let record = records[id], !record.status.state.isFinal, record.status.state != .stopping else {
            return nil
        }
        return record.control
    }

    // The address the leaf names for its revocation list is one the guest reaches the Mac at.
    static func checkGateway(_ gateway: IPAddress) throws {
        guard gateway.isForwardable, !HostBoundary.isNever(gateway) else {
            throw ServiceError.invalidInput("\(gateway) is not an address a guest reaches the Mac at.")
        }
    }

    // What the broker reports: a leaf due for renewal is served again in the machine's settings turn, a timed grant's
    // end is recorded as any change is, and records go to the worker's egress log (ADR-0160 points 10 and 12).
    func take(_ notice: CredentialBroker.Notice) async {
        switch notice {
        case .routes(let id):
            await replanCredentialsInTurn(of: id)
        case .expired(let id, let credential):
            // After the change under way, which may be the grant itself.
            let turn = Turn(machine: id, kind: .settings)
            await waitForTurn(turn)
            let grant = await library.machine(id: id)?.grants.first { $0.credential == credential }
            endTurn(turn)
            guard let grant, grant.ended == nil, case .at(let end) = grant.expiry else { return }
            _ = try? await changeInTurn(
                .endCredential(credential, CredentialGrantEnd(at: end, reason: .expired)), of: id.description)
        case .records(let id, let records):
            try? await liveControl(of: id)?.noteEgress(records)
        }
    }

    // In the change's settings turn: the broker serves the plan the change leaves, and the running worker takes its
    // routes before the change is recorded; a failure brings the plan before it back.
    func applyCredential(
        _ change: MachineSettingChange, to configuration: MachineConfiguration, control: (any MachineControl)?
    ) async throws {
        guard let broker, let control else { return }
        var after = configuration
        change.apply(to: &after)
        do {
            let routes = try await broker.serve(after)
            try await answered(by: configuration.id, call: "the credential routes", within: Self.credentialRoutesAnswer)
            {
                try await control.setCredentialRoutes(routes)
            }
        } catch {
            await restoreCredentials(of: configuration, control: control)
            throw error
        }
    }

    static let credentialRoutesAnswer = Duration.seconds(10)

    func restoreCredentials(of configuration: MachineConfiguration, control: (any MachineControl)?) async {
        guard let broker, let control else { return }
        let routes = try? await broker.serve(configuration)
        try? await control.setCredentialRoutes(routes)
    }

    // After the change under way, from the configuration it leaves.
    func replanCredentialsInTurn(of id: VirtualMachineID) async {
        guard broker != nil, liveControl(of: id) != nil else { return }
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        guard let machine = await library.machine(id: id) else { return }
        await replanCredentials(of: machine)
    }

    // A policy change drops a host it no longer allows from the routes at once.
    func replanCredentials(of configuration: MachineConfiguration) async {
        guard let broker, let control = liveControl(of: configuration.id) else { return }
        let routes = try? await broker.serve(configuration)
        try? await control.setCredentialRoutes(routes)
    }

    public func isRestartingForGuest(_ id: VirtualMachineID) -> Bool {
        guestRestarts[id] != nil
    }

    // The session that holds the machine's lease, active or paused.
    public func leaseHolder(of id: VirtualMachineID) -> String? {
        currentLease(of: id)?.holder.displayName
    }

    // Running, and none of the supervisor's own work holds the machine.
    public func refuseUnlessRunningForGuest(_ machine: MachineConfiguration) throws {
        try refuseWhileBusy(machine.id, name: machine.name)
        try refuseDuringWorkspaceWork(machine)
        guard isActive(machine.id), records[machine.id]?.status.state == .running else {
            throw ServiceError.invalidInput(GuestHostWords.notRunning(machine.name))
        }
    }

    // The notice as the machine's worker hands it to the agent: stripped while programs in it may not ask.
    func guestNotice(for id: VirtualMachineID) async -> GuestNotice? {
        guard let machine = await library.machine(id: id), let notice = machine.guestNotice else { return nil }
        var allowed = false
        if !machine.isEphemeral {
            allowed = await access?.guestAllowed(on: id) ?? false
        }
        return notice.forGuest(allowed: allowed)
    }

    // config.json is read and written whole, as a setting change does in its turn.
    private func changeGuestNotice(of id: VirtualMachineID, _ change: @escaping @Sendable (GuestNotice) -> GuestNotice)
        async
    {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        _ = try? await library.changeGuestNotice(of: id, change)
    }

    func noteGuestRevertBooted(of id: VirtualMachineID, because reason: String) async {
        await changeGuestNotice(of: id) { $0.revert?.booted == false ? $0.booted(because: reason) : $0 }
    }

    func cancelGuestRestart(_ id: VirtualMachineID) {
        guard guestRestarts.removeValue(forKey: id) != nil else { return }
        if records[id]?.spec.system == .macOS {
            releasePlace(of: id)
        }
    }

    // osmatesd's answer through the worker, waited for at most `wait`: the XPC request does not end when cancelled.
    public func answerGuest(
        _ call: GuestHostCallID, _ answer: GuestHostAnswer, on id: VirtualMachineID, within wait: Duration
    ) async -> Bool {
        guard let control = records[id]?.control else { return false }
        return (try? await withDeadline(wait) { try await control.answerGuest(call, answer) }) ?? false
    }

    // A guest's revert or restart waits here, so a caller on the Mac reads the exit of the program that asked (ADR-0131
    // point 10).
    public func waitForFollowedPrograms(of id: VirtualMachineID, upTo wait: Duration) async {
        let deadline = SuspendingClock.now + wait
        while let record = records[id], !record.followedPrograms.isEmpty, record.status.state != .stopping,
            !record.status.state.isFinal, SuspendingClock.now < deadline, !Task.isCancelled
        {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // ADR-0079's revert with the save first under its own kind, and the answer between the save and the turn off.
    public func revertForGuest(
        _ machine: MachineConfiguration, to target: SnapshotRecord, answering: @escaping GuestAnswering
    ) async throws -> RevertResult {
        try await RevertContext.$by.withValue(.guest) {
            try await revert(machine, to: target, answering: answering)
        }
    }

    // Stop, then Start: a cold boot with the run's window and network choice, through the launch gate and the room
    // check, keeping a macOS machine's place. The stop has no bound, as Windows may install updates while it shuts
    // down. Throws why it was refused or why the start failed; a restart someone else's request cancelled after its
    // answer returns nil.
    public func restartForGuest(_ machine: MachineConfiguration, answering: @escaping @Sendable () async -> Void)
        async throws -> VirtualMachineStatus?
    {
        try refuseUnlessRunningForGuest(machine)
        return try await restart(machine, by: .guest(answering: answering))
    }

    // Who asked for a restart: the person, a program in the guest, which hears the notice and gets its answer before
    // the stop, or the machine's watchdog, which hears that its checks passed and whose stop has a bound (ADR-0158).
    public enum Restarter: Sendable {
        case person
        case guest(answering: @Sendable () async -> Void)
        case watchdog(accepted: @Sendable () async -> Void)
    }

    // The person's restart, which applies an allowlist to a run that took its network off for it (ADR-0086 decision
    // 16). A library machine only: one from a spec file starts again from its file.
    public func restart(named name: String) async throws -> VirtualMachineStatus {
        let (configuration, record) = try await lookUp(name)
        guard let configuration else {
            if record != nil {
                throw ServiceError.invalidInput(
                    "\(name) runs from a spec file, which OSMates does not restart: stop it and start it again from its "
                        + "file.")
            }
            throw ServiceError.noSuchMachine(name)
        }
        try refuseWhileBusy(configuration.id, name: configuration.name)
        try refuseDuringWorkspaceWork(configuration)
        guard isActive(configuration.id), let state = records[configuration.id]?.status.state,
            state == .running || state == .paused
        else { throw ServiceError.machineNotRunning(configuration.name) }
        guard let status = try await restart(configuration, by: .person) else {
            throw ServiceError.invalidInput("\(configuration.name)'s restart gave way to another request.")
        }
        return status
    }

    // `accepted` runs once the checks and the launch gate let the restart go, before its stop. Nil when another
    // request took the machine meanwhile (ADR-0158).
    public func restartForWatchdog(
        _ machine: MachineConfiguration, accepted: @escaping @Sendable () async -> Void
    ) async throws -> VirtualMachineStatus? {
        try refuseWhileBusy(machine.id, name: machine.name)
        try refuseDuringWorkspaceWork(machine)
        try refuseWhileUpdatingMacOS(machine)
        guard isActive(machine.id), records[machine.id]?.status.state == .running else {
            throw ServiceError.machineNotRunning(machine.name)
        }
        try await editions.require(.watchdog, .keep)
        return try await restart(machine, by: .watchdog(accepted: accepted))
    }

    // The fourth time in an hour: the restart's stop, and the machine stays stopped (ADR-0158).
    public func stopForWatchdog(_ machine: MachineConfiguration) async throws {
        try refuseWhileBusy(machine.id, name: machine.name)
        try await editions.require(.watchdog, .keep)
        try refuseWhileUpdatingMacOS(machine)
        guard isActive(machine.id), records[machine.id]?.status.state == .running else {
            throw ServiceError.machineNotRunning(machine.name)
        }
        cancelGuestRestart(machine.id)
        guard try await watchdogStop(machine.id, while: nil) else {
            throw ServiceError.controlFailed("\(machine.name) did not turn off.")
        }
    }

    // `vm stop`'s stop, forced once it outlasts stopTimeout, also when the worker does not take it. A Windows at work
    // on its shutdown is the worker's to end (ADR-0060 point 2), so the bound counts again from the end of each wait
    // the worker reports. Ends early when `token` no longer names the machine's restart; true when the machine ended.
    func watchdogStop(_ id: VirtualMachineID, while token: UUID?) async throws -> Bool {
        do {
            try await requestStop(id)
        } catch ServiceError.workerNotAnswering, ServiceError.controlFailed {}
        var forcesAt = SuspendingClock.now + timing.stopTimeout
        var forced: SuspendingClock.Instant?
        while !Task.isCancelled, token == nil || guestRestarts[id] == token {
            reapExitedWorkers()
            // A restart's start waits for the worker to exit too.
            if let record = records[id], record.status.state.isFinal,
                token == nil || record.status.workerProcessIdentifier.map({ !launcher.isRunning($0) }) ?? true
            {
                return true
            }
            if let forced {
                if SuspendingClock.now >= forced + timing.turnOffWait { break }
            } else if records[id]?.status.shutdownWait != nil {
                forcesAt = SuspendingClock.now + timing.stopTimeout
            } else if SuspendingClock.now >= forcesAt {
                try? await forceStop(id)
                forced = SuspendingClock.now
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return records[id]?.status.state.isFinal ?? true
    }

    private func restart(_ machine: MachineConfiguration, by restarter: Restarter) async throws
        -> VirtualMachineStatus?
    {
        try await gate.allowLaunch()
        guard let record = records[machine.id] else { throw ServiceError.unknownMachine(machine.id) }
        let token = UUID()
        let run = choice(of: record, for: machine)
        guestRestarts[machine.id] = token
        keptPlaces.insert(machine.id)
        defer {
            if guestRestarts[machine.id] == token {
                guestRestarts[machine.id] = nil
                releasePlace(of: machine.id)
            }
        }
        if case .guest(let answering) = restarter {
            await changeGuestNotice(of: machine.id) { $0.restarted(at: .now) }
            // A start, stop, suspend, revert or delete meanwhile cancels the restart, before its answer or after it.
            guard guestRestarts[machine.id] == token else {
                throw ServiceError.invalidInput(GuestHostWords.restartGaveWay(machine.name))
            }
            await answering()
        }
        let isWatchdog: Bool
        if case .watchdog(let accepted) = restarter {
            isWatchdog = true
            await accepted()
        } else {
            isWatchdog = false
        }
        guard guestRestarts[machine.id] == token else { return nil }
        // A guest whose agent stopped answering may not shut down, so the watchdog's stop has a bound.
        if isWatchdog {
            _ = try await watchdogStop(machine.id, while: token)
        } else {
            try await requestStop(machine.id)
            while guestRestarts[machine.id] == token {
                reapExitedWorkers()
                if let record = records[machine.id], record.status.state.isFinal,
                    record.status.workerProcessIdentifier.map({ !launcher.isRunning($0) }) ?? true
                {
                    break
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        guard guestRestarts[machine.id] == token else { return nil }
        // A guest that failed on its way down boots again for the watchdog.
        let ended = records[machine.id]?.status.state
        guard ended == .stopped || (isWatchdog && ended == .failed) else {
            throw ServiceError.invalidInput(
                "\(machine.name) did not shut down: it is \(records[machine.id]?.status.state.rawValue ?? "gone").")
        }
        guard let current = await library.machine(id: machine.id) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        try refuseWhileBusy(current.id, name: current.name)
        try await gate.allowLaunch()
        try await library.checkRoom(.start, for: current)
        return try await coldStart(current, options: run)
    }

    public func recordGuestEvent(_ event: VirtualMachineEvent.Kind, for id: VirtualMachineID, name: String) {
        append(event, for: id, name: name)
    }

    // A temporary machine and one started from a spec file have no programs to allow.
    public func libraryMachineForGuest(named name: String) async throws -> MachineConfiguration {
        let (configuration, record) = try await lookUp(name)
        guard let configuration, !configuration.isEphemeral else {
            if configuration == nil, record == nil { throw ServiceError.noSuchMachine(name) }
            throw ServiceError.invalidInput(GuestHostWords.notALibraryMachine)
        }
        return configuration
    }
}

extension VirtualMachineSupervisor: RemoteViewHosting {}
