import Foundation
import OSMatesDomain

public actor VirtualMachineSupervisor {
    struct Record {
        var spec: VirtualMachineSpec
        var status: VirtualMachineStatus
        // A new record is a new run, which an answer that waited across a stop and a start is checked against.
        let run = UUID()
        var sharedNetwork: NetworkLease?
        var control: (any MachineControl)?
        // Its owner exited before its worker checked in.
        var isOrphaned = false
        var stoppedAt: SuspendingClock.Instant?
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
        // Its disk was never written, so the run boots only from its disc (ADR-0204).
        var startsFromDisc = false

        // The pid it reported, or the one osmatesd launched.
        func isWorker(_ worker: Int32) -> Bool {
            status.workerProcessIdentifier == worker || launched == worker
        }
    }

    // A creation this supervisor works on, by its job's task or by watching a worker that installs (ADR-0047).
    struct ActiveCreation {
        var record: MachineCreation
        var step: CreationStep
        var job: JobID?
        var task: Task<MachineConfiguration, any Error>?
        // Its job's, which hears each step and pause as it comes.
        var progress: CreationProgress?
        var published: JobProgress?
    }

    // A library machine in a worker of another build, as its announcements say (ADR-0093 point 14).
    struct ForeignMachine {
        var worker: ForeignWorker
        var control: any ForeignControl
        var seen: ContinuousClock.Instant
    }

    struct Thumbnail {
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
        // A desktop's set-up boot, counted as installTimeout: 9 minutes for Debian's at 945 kB/s and 21 for Ubuntu's at
        // 1.8 MB/s when measured, the rest for slower lines and mirrors (ADR-0136, ADR-0234).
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
        // When osmatesd reads the Mac's internet route for its shared networks, as the runner does (ADR-0078).
        public var uplinkSettle: Duration
        public var uplinkPoll: Duration
        // The clock osmatesd's waits on its workers, their answers and its sweeps count on: the suspending clock, which
        // stands still while the Mac sleeps (ADR-0109), or one a test moves.
        public var clock: any Clock<Duration>
        // The time leases expire at, which tests replace; leases stay on the Mac's time (ADR-0109).
        var leaseTime: @Sendable () -> Date = { .now }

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
            logAnswer: Duration = .seconds(5 * 60),
            signInUndrawnBefore: Duration = .seconds(1), signInUndrawnAfter: Duration = .seconds(3),
            signInFocus: Duration = .seconds(60), signInFocusRound: Duration = .seconds(3),
            endingWorkerWait: Duration = .seconds(5), workspaceAgentWait: Duration = .seconds(10),
            workspaceDiffAtStop: Duration = .seconds(30 * 60), agentHintDelay: Duration = .seconds(180),
            firstLogonRead: Duration = .seconds(5), uplinkSettle: Duration = .seconds(1),
            uplinkPoll: Duration = .seconds(10), clock: any Clock<Duration> = SuspendingClock()
        ) {
            self.agentHintDelay = agentHintDelay
            self.firstLogonRead = firstLogonRead
            self.uplinkSettle = uplinkSettle
            self.uplinkPoll = uplinkPoll
            self.workspaceAgentWait = workspaceAgentWait
            self.workspaceDiffAtStop = workspaceDiffAtStop
            self.sshAddressWait = sshAddressWait
            self.sshAccess = sshAccess
            self.screenshotAnswer = screenshotAnswer
            self.quickAnswer = quickAnswer
            self.logAnswer = logAnswer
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
            self.clock = clock
        }
    }

    let networks: any NetworkProvider
    // The library's networks with fixed addresses; nil leaves machines without them (ADR-0148 point 8, amended).
    let networkRecords: (any NetworkRecordStore)?
    let launcher: any WorkerLauncher
    let library: MachineLibrary
    // The person's credentials, which grants name; nil leaves machines without them (ADR-0160).
    let credentials: CredentialLibrary?
    // The credential listeners of running machines, which `serveCredentials(with:)` sets.
    var broker: CredentialBroker?
    private var brokerNotices: Task<Void, Never>?
    // The environment a program's first start went with, which a start sent again carries too (ADR-0160 point 4).
    var credentialEnvironments: [GuestProcessID: [String: String]] = [:]
    // The Mac's firewall and route, which a network problem names (ADR-0078).
    let hostNetwork: any HostNetwork
    let processes: any ProcessMonitor
    // Grants and questions of agents' sessions, which End Session, Undo and deletions change (ADR-0077).
    let access: AgentAccess?
    // What a workspace's push and diff need of the Mac; nil leaves machines without workspaces (ADR-0082).
    private let workspaceTools: WorkspaceSync.Tools?
    // The suspension places of machines from spec files, which a stop that discards the memory empties (ADR-0064).
    let suspensions: (any SuspensionStore)?
    let identity: (processIdentifier: Int32, version: String, startedAt: Date)
    // The build osmatesd runs, and what an update lets it do (ADR-0093).
    let build: AppBuild?
    let gate: UpdateGate
    // Lifecycle, leases, workspaces, the guest's network and osmatesd's own snapshots go to the trail (ADR-0098).
    let audit: (any AuditRecorder)?
    // Set after both exist: the recorder reads machines through the supervisor (ADR-0101).
    var recording: (any SessionRecording)?
    // Set after both exist, as the recorder is: they read machines through the supervisor (ADR-0110, ADR-0158).
    private var sinks: [any MachineEventSink] = []
    // Machines whose macOS Update macOS… installs, which the watchdog leaves alone through the restart (ADR-0133).
    private var updatingMacOS: Set<VirtualMachineID> = []
    // Which writable shares hold a repository, which `info` names (ADR-0168).
    var shareWatch: ShareWatch?
    // Set after both exist: the launchers read machines through the library (ADR-0249 point 12).
    var launchers: (any MachineLaunchers)?
    let timing: Timing
    private let clockNow: @Sendable () -> SuspendingClock.Instant
    var records: [VirtualMachineID: Record] = [:]
    var events: [VirtualMachineEvent] = []
    private var lastSequence: UInt64 = 0
    // What goes one at a time for a machine, with what waits its turn: its setting changes and starts, so that a start
    // reads the hardware a change recorded, and the edits of its snapshots' manifests.
    let turns = KeyedTurnQueue<Turn>()
    var activeCreations: [VirtualMachineID: ActiveCreation] = [:]
    // Why recorded creations that nothing works on stopped.
    var interruptions: [VirtualMachineID: CreationInterruption] = [:]
    // Installations a previous daemon left, whose workers may still rejoin.
    var pendingInstalls: Set<VirtualMachineID> = []
    // A desktop set-up's or a Linux installer's reading of its console (ADR-0136).
    var desktopReads: [VirtualMachineID: DesktopRead] = [:]
    // The template for agents' set-up's reading of its console (ADR-0162).
    var sealReads: [VirtualMachineID: ConsoleReading<TemplateSealReport>] = [:]
    // Installations whose installed system's agent runs the end of their first boot now (ADR-0173).
    var endingFirstBoots: Set<VirtualMachineID> = []
    // Windows creations whose agent answered, by their reads' run, and the first logon's failed step once their record
    // names one (ADR-0072).
    var firstLogonReads: [VirtualMachineID: UUID] = [:]
    var failedFirstLogons: [VirtualMachineID: WindowsFirstLogonStep] = [:]
    // Creations a resume has claimed, with its job, until their task runs.
    var claimedResumes: [VirtualMachineID: JobID?] = [:]
    var thumbnails: [VirtualMachineID: Thumbnail] = [:]
    var reporters: [VirtualMachineID: AsyncStream<CreationStep>.Continuation] = [:]
    // What applies each creation's reported steps, in their order.
    var stepFollowers: [VirtualMachineID: Task<Void, Never>] = [:]
    // The layout of each library machine's disk image, counted off the request path, and the count under way
    // (ADR-0053).
    private var layouts: [VirtualMachineID: DiskLayout] = [:]
    private var layoutCounts: [VirtualMachineID: UUID] = [:]
    // Machines whose disk a job compacts or grows, with the job, machines being reverted, and machines a delete holds
    // until it trashes them: each refuses the others' work.
    var compacting: [VirtualMachineID: JobID] = [:]
    var growing: [VirtualMachineID: JobID] = [:]
    // Machines a job moves to another volume (ADR-0159).
    var moving: [VirtualMachineID: JobID] = [:]
    // Machines whose firmware a job updates, from its refusals to its last stop (ADR-0172).
    var updatingFirmware: [VirtualMachineID: JobID] = [:]
    // Each running machine's views, counted from the open's start (ADR-0174 point 1).
    private var remoteViews: [VirtualMachineID: [UUID: RemoteViewSlot]] = [:]
    private var viewersSequence: UInt64 = 0
    // The job that moves the image cache, and the creations named before their task runs, which refuse each other
    // (ADR-0068).
    var imageCacheMove: JobID?
    var creationsStarting: [UUID: String] = [:]
    var reverting: Set<VirtualMachineID> = []
    var deleting: Set<VirtualMachineID> = []
    // Machines that become templates now, which neither revert nor compact meanwhile (ADR-0161).
    var templating: Set<VirtualMachineID> = []
    // Reverts that restore memory of a run that recorded the Mac's microphone, which no lease waits out (ADR-0144).
    var recordingRestores: Set<VirtualMachineID> = []
    // Creations whose install worker osmatesd ends, which no worker can rejoin meanwhile (ADR-0063).
    var endingInstalls: Set<VirtualMachineID> = []
    // By machine, the bounds of the input calls forwarded to its worker and not answered yet, and those past their
    // deadline, while which later input is answered at once (ADR-0071).
    private var inputAhead: [VirtualMachineID: [UUID: Duration]] = [:]
    private var stuckInput: [VirtualMachineID: [UUID: SuspendingClock.Instant]] = [:]
    // Agents' leases, which outlive a stop in memory and a restart through the workers (ADR-0077 point 9).
    var leases = LeaseBook()
    var leaseWatch: Task<Void, Never>?
    // The sessions whose process is watched, with the machines they took a snapshot of.
    var sessionMachines: [AgentSessionID: Set<VirtualMachineID>] = [:]
    var keepRemote: (@Sendable (RemoteSessionID, String) async -> Void)?
    var foundRemote: [(RemoteSessionID, String)] = []
    // A lease whose session snapshot is being taken, which the session's other calls wait for.
    var leaseStarts: [VirtualMachineID: Task<MachineLease, any Error>] = [:]
    // Machines an Undo Agent Session holds from its check of the latest session snapshot to its end, which no other
    // session's lease starts on (ADR-0077 point 10).
    var undoing: Set<VirtualMachineID> = []
    // The last lease message queued for each machine's worker, which the next one waits for (ADR-0074 point 15).
    var controlMessages: [VirtualMachineID: Task<Void, Never>] = [:]
    // The machines each client's or agent's session's caller sent a key or button down to, which hear of its end
    // (ADR-0074, ADR-0143).
    private var leftDown: [InputCaller: Set<VirtualMachineID>] = [:]
    // Ephemeral machines whose stop takes their workspace's diff first, and why one that stopped is kept (ADR-0082).
    var takingDiffs: [VirtualMachineID: String] = [:]
    private var keepReasons: [VirtualMachineID: String] = [:]
    // A push or a diff under way, one at a time per machine, as they share its bundle's workspace folder.
    private var workspaceWork: [VirtualMachineID: String] = [:]
    // Runs' throwaway clones whose run ended while the person had them, kept until they give control back, close the
    // window or the lease ends without it shown, or the clone stops; their workers hand them a restart (ADR-0085).
    var keptForThePerson: Set<VirtualMachineID> = []
    // Owned machines whose owner ended while no record of them was here, as while osmatesd was away: acted on once
    // their worker rejoins, or a worker of another build shows them (ADR-0124 point 9).
    var ownerGone: Set<VirtualMachineID> = []
    // Linux machines whose wait for the agent ended without it in this osmatesd's run, and those whose first agent
    // answer waits for their settings turn to be recorded (ADR-0090).
    var agentWaitsEnded: Set<VirtualMachineID> = []
    private var recordingFirstAnswers: Set<VirtualMachineID> = []
    // Clones whose agent sets their guest's host name now (ADR-0156).
    private var namingGuests: Set<VirtualMachineID> = []
    private var keepingScreens: Set<ScreenTurn> = []
    // Asked again while their attempt ran, as by a sign-in after the guest restarted (ADR-0082 point 12).
    private var screensAskedAgain: Set<ScreenTurn> = []
    // Creations a delete ends, whose disk image download's partial file goes with them (ADR-0090).
    var deletedCreations: Set<VirtualMachineID> = []
    // Xcode boots of the template for Xcode work, and those whose steps ended and that osmatesd stops (ADR-0179).
    var xcodeBoots: Set<VirtualMachineID> = []
    var xcodeStops: Set<VirtualMachineID> = []
    // Machines in workers of another build, and creations a drain stops for the next osmatesd (ADR-0093).
    var foreign: [VirtualMachineID: ForeignMachine] = [:]
    var pausedForUpdate: Set<VirtualMachineID> = []
    // Memory the update saved did not load: it is discarded and the machine starts from its disk (ADR-0093 point 10).
    var discardingUpdatesMemory: Set<VirtualMachineID> = []
    // The macOS of the last run whose guest network connected (ADR-0104).
    let systems: (any HostSystemHistory)?
    // VZLinuxRosettaDirectoryShare.availability, read at each start of a run with Rosetta (ADR-0134).
    let rosettaAvailability: @Sendable () -> RosettaAvailability
    // macOS starts past the framework's two macOS machines wait in line (ADR-0104).
    var startLine = StartLine()
    // What this Mac may run, read at each check (ADR-0164).
    public nonisolated let editions: Editions
    // What the organization set through its MDM, read at each check and above the person's settings (ADR-0195).
    public nonisolated let policy: OrganizationPolicy
    // osmatesd's check of the appcast, which status reports; none outside a build Sparkle runs in (ADR-0240).
    let releases: ReleaseCheck?
    // A macOS start or installation that took a place, by name, until its worker's record holds it.
    var reservedPlaces: [VirtualMachineID: String] = [:]
    // A revert, a restart, or a start from the disk after memory that did not load, keeps the place of the run it ends.
    var keptPlaces: Set<VirtualMachineID> = []
    // A start the line handed on, until it runs.
    var handedOn: [VirtualMachineID: StartLine.Entry] = [:]
    // A head the framework refused waits for one of these to let go of its place.
    var refusedWhile: Set<VirtualMachineID>?
    var installationWaits: [VirtualMachineID: CheckedContinuation<Void, any Error>] = [:]
    var handingOn = false
    var handOnAgain = false
    var queueWatch: Task<Void, Never>?
    // A restart programs in the guest asked for, between its stop and its start; the person's or an agent's start,
    // stop, suspend, revert or delete takes the mark away (ADR-0131).
    var guestRestarts: [VirtualMachineID: UUID] = [:]
    // osmatesd's answers to programs in the guest, which `answerGuests(with:)` sets.
    var guestRequests: GuestHostRequests?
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
        networkRecords: (any NetworkRecordStore)? = nil,
        releases: ReleaseCheck? = nil
    ) {
        self.networkRecords = networkRecords
        self.releases = releases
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
        clockNow = suspendingInstants(on: timing.clock)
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

    func interrupt(_ creation: MachineCreation, _ interruption: CreationInterruption) {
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

    func update(_ id: VirtualMachineID, _ change: (inout VirtualMachineStatus) -> Void) {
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
            record.stoppedAt = now
            keptForThePerson.remove(id)
            endedLease = record.sharedNetwork
            record.sharedNetwork = nil
        }
        record.noteHold(at: now)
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
    func runningMachine(_ id: VirtualMachineID, allowingPaused: Bool = false) throws -> any MachineControl {
        reapExitedWorkers()
        // A worker of another build answers only its end, which `vm suspend` and `vm stop` send (ADR-0093 point 14).
        if let refusal = foreignRefusal(id) { throw refusal }
        guard let record = records[id], !record.status.state.isFinal else { throw ServiceError.unknownMachine(id) }
        if record.status.state == .paused, !allowingPaused {
            throw ServiceError.machinePaused(
                record.status.name, record.status.detail ?? "it waits for its host",
                reason: record.status.pauseReason)
        }
        // The stop of an ephemeral machine with a workspace runs its diff in the guest first (ADR-0082).
        let takesDiff = record.status.state == .stopping && takingDiffs[id] != nil
        if record.status.state == .stopping, !takesDiff { throw ServiceError.machineStopping(record.status.name) }
        guard record.status.state == .running || record.status.state == .paused || takesDiff,
            let control = record.control
        else {
            throw ServiceError.workerNotReady(record.status.name)
        }
        return control
    }

    // Waits while the machine starts, as it does right after a start or a revert. A suspended machine says how to
    // resume or discard it (ADR-0064).
    func startedMachine(_ id: VirtualMachineID, allowingPaused: Bool = false) async throws
        -> any MachineControl
    {
        try await waitWhileStarting(id, on: timing.clock)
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

    func isSuspended(_ machine: MachineConfiguration) async -> Bool {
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
        guard records[id]?.spec.display != nil else { throw ServiceError.displayUnavailable(name(of: id)) }
        return control
    }

    // A worker that exits before it checks in is known by the process osmatesd launched. A creation's end records its
    // worker's force-quit itself and drops the record once the worker has gone (ADR-0063).
    func reapExitedWorkers() {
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
        let now = now
        for (id, record) in records where !kept.contains(id) && record.installation == nil && !isWorkedOn(id) {
            guard record.status.state.isFinal, let ended = record.stoppedAt, now - ended >= timing.recordRetention
            else { continue }
            records[id] = nil
            thumbnails[id] = nil
            agentWaitsEnded.remove(id)
            forgetControl(of: id)
        }
    }

    func libraryMachines() async throws -> [MachineConfiguration] {
        reapExitedWorkers()
        let machines = try await library.machines()
        forgetEnded(besides: machines)
        return machines
    }

    // MARK: - Owners and ephemeral machines (ADR-0033)

    func watch(_ owner: MachineOwner, of id: VirtualMachineID) {
        processes.watch(owner) { [weak self] in
            Task { await self?.ownerExited(id) }
        }
    }

    // A throwaway run's clone goes as its run's end has it; any other ephemeral machine stops with its workspace's diff
    // taken (ADR-0124 point 9).
    func ownerExited(_ id: VirtualMachineID) async {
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
    func removeIfEphemeral(_ id: VirtualMachineID) async {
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
    func remove(_ machine: MachineConfiguration) async throws {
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
        await launchers?.machineDeleted(machine.id, name: machine.name)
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
        await waitForExit(of: worker, until: (record.stoppedAt ?? now) + timing.workerExit)
    }

    // True once the worker has exited, at its exit or `deadline` on the supervisor's clock. Not from a cancelled task,
    // whose waits would end at once.
    @discardableResult
    func waitForExit(of worker: Int32, until deadline: SuspendingClock.Instant) async -> Bool {
        let launcher = launcher
        guard launcher.isRunning(worker) else { return true }
        _ = try? await withDeadline(max(.zero, deadline - now), on: timing.clock) { await launcher.exited(worker) }
        return !launcher.isRunning(worker)
    }

    // Now on `timing.clock`, which osmatesd's waits on its workers count.
    nonisolated var now: SuspendingClock.Instant { clockNow() }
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
            imageCache: library.imageCacheStatus(movingJob: imageCacheMove),
            update: await releases?.status()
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

    // An outdated osmatesd launches no worker of the new bundle (ADR-0093 point 5). `savedSound` is what the run whose
    // memory it restores played and recorded on Virtualization.framework (ADR-0144 point 8).
    func launch(
        _ spec: VirtualMachineSpec, installation: MachineAssignment.Installation?, lock: URL? = nil,
        opensWindow: Bool = true, startNote: String? = nil, afterUpdate: AfterUpdate? = nil, savedFirst: String? = nil,
        savedSound: FrameworkSound? = nil, firmwareUpdate: JobID? = nil, startsFromDisc: Bool = false
    ) async throws -> VirtualMachineStatus {
        var spec = spec
        var startNote = startNote
        try await gate.allowLaunch()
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
            throw ServiceError.alreadyRunning(spec.name)
        }
        try refuseWhileBusy(spec.id, name: spec.name, except: firmwareUpdate)
        // A machine never runs in two workers: one still starting in the framework ends with its worker (ADR-0078).
        if let ending = records[spec.id]?.endingWorker, launcher.isRunning(ending) {
            guard await waitForExit(of: ending, until: now + timing.endingWorkerWait) else {
                throw ServiceError.previousWorkerRunning(spec.name, worker: ending)
            }
            // A compaction, a revert or a delete may have begun meanwhile.
            if isActive(spec.id) {
                throw ServiceError.alreadyRunning(spec.name)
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
        // A library machine's run carries its host name; a spec file's has none (ADR-0235).
        let status = VirtualMachineStatus(
            id: spec.id, name: spec.name, hostName: await library.machine(id: spec.id)?.hostName, state: .starting,
            display: spec.display)
        records[spec.id] = Record(
            spec: spec, status: status, lock: lock, installation: installation, opensWindow: opensWindow,
            startNote: startNote, savedFirst: savedFirst, afterUpdate: afterUpdate, rosettaAtStart: rosettaAtStart,
            startsFromDisc: startsFromDisc)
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
            throw ServiceError.alreadyRunning(machine.name)
        }
        try await refuseHeldElsewhere(machine)
        try await library.discardSuspension(of: machine)
        noteSuspensionDiscarded(machine.id, name: machine.name)
    }

    // A machine from a spec file is suspended in the place its spec names, which osmatesd knows while it keeps the
    // record (ADR-0064).
    func suspensionPlace(ofEnded id: VirtualMachineID) -> SuspensionFiles? {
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

    func noteSuspensionDiscarded(_ id: VirtualMachineID, name: String) {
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
        guard record.status.workerProcessIdentifier != nil else { throw ServiceError.workerNotReady(machine.name) }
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

    static let takingTheDiff = "taking the workspace's diff before it stops"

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
                guard await self.library.machine(id: machine.id)?.workspace != nil else { return nil }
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
        guard let control = records[id]?.control else { throw ServiceError.workerNotReady(name(of: id)) }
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

    func forgetWorkspace(of machine: MachineConfiguration) async throws {
        if let workspaceSync {
            try await workspaceSync.forget(machine)
        } else {
            try await library.recordWorkspace(nil, of: machine)
        }
    }

    // Through the worker's session: a worker asked to quit asks first or follows the Quit setting (ADR-0091). One that
    // has not checked in has no machine, and quits.
    func requestStop(_ id: VirtualMachineID) async throws {
        reapExitedWorkers()
        guard let record = records[id], !record.status.state.isFinal else { throw ServiceError.unknownMachine(id) }
        guard let worker = record.status.workerProcessIdentifier else {
            throw ServiceError.workerNotReady(record.status.name)
        }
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
            throw ServiceError.workerNotReady(record.status.name)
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
    nonisolated func powerOff(_ control: any MachineControl) async -> String? {
        do {
            try await withDeadline(timing.powerOffTimeout, on: timing.clock) { try await control.powerOff() }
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
    func forceQuit(_ worker: Int32) async -> Bool {
        guard await launcher.forceTerminate(worker) else { return false }
        if await !waitForExit(of: worker, until: now + timing.forceQuitTimeout) {
            await launcher.kill(worker)
        }
        return true
    }

    // A machine already shutting down when a revert replaces its disk is waited for as any stop, and forced only past
    // ADR-0049's old bound. False when it still runs then.
    func stopDiscarding(_ id: VirtualMachineID) async throws -> Bool {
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
            throw ServiceError.notPaused(name(of: id))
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

    // A machine of the library with its own record by identifier, host name or name, else one from a spec file whose
    // record is kept, by identifier or its spec's name: the one that runs, else the one that ended last; two that run
    // are refused with both (ADR-0235 point 7).
    // A library machine whose volume is not attached is refused, unless its worker still runs it (ADR-0159).
    func lookUp(_ name: String) async throws -> (configuration: MachineConfiguration?, record: Record?) {
        let reference = MachineReference(name)
        if let configuration = reference.resolve(try await libraryMachines()) {
            return (configuration, records[configuration.id])
        }
        let named = records.values.filter { reference.names($0.status) }
        let running = named.filter { !$0.status.state.isFinal }
        if running.count > 1 {
            throw ServiceError.ambiguousMachine(
                reference: name,
                matches: running.sorted { $0.status.id.description < $1.status.id.description }.map {
                    MachineMatch(id: $0.status.id, name: $0.status.name, fromSpecFile: $0.status.hostName == nil)
                })
        }
        let record = running.first ?? named.max { $0.status.updatedAt < $1.status.updatedAt }
        if record.map({ $0.status.state.isFinal }) ?? true,
            let offline = await library.offlineMachines().first(where: { reference.names($0.configuration) })
        {
            throw ServiceError.machineOffline(machine: offline.configuration.name, volume: offline.volume)
        }
        return (nil, record)
    }

    static func names(_ id: VirtualMachineID, _ machineName: String, _ hostName: String?, _ name: String) -> Bool {
        MachineReference(name).names(id: id, name: machineName, hostName: hostName)
    }

    // A library machine that does not run is suspended while its bundle holds a suspension, which outlives osmatesd and
    // the Mac's restart; a resume that failed says why (ADR-0064). It carries the machine's names as they are now
    // (ADR-0235).
    func status(of machine: MachineConfiguration) async -> VirtualMachineStatus {
        var status = await recordedStatus(of: machine)
        status.name = machine.name
        status.hostName = machine.hostName
        return status
    }

    private func recordedStatus(of machine: MachineConfiguration) async -> VirtualMachineStatus {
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
        if let configuration {
            info.engine = configuration.engineFacts(on: library.host.macOS)
            info.oneDisplay = MachineInfo.oneDisplay(of: configuration, on: library.host.macOS)
        } else if let spec = record?.spec {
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
            if record.spec.hasDisplayPorts(on: library.host.macOS) {
                info.displays = try? await answered(by: id, call: "the displays", within: quick) {
                    try await control.machineDisplays()
                }
            }
            if record.spec.basicDisplay == true {
                info.basicDisplay = .startedWithoutGPU
            } else if record.displayFellBack {
                info.basicDisplay = .fellBack
            }
            if record.spec.startsInRecovery {
                info.startedInRecovery = true
            }
            info.fourKiBPagesThisRun = record.spec.fourKiBPages == true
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
            if AppLaunchers.takes(record.spec) {
                info.seamless = try? await answered(by: id, call: "whether its apps show alone", within: quick) {
                    try await control.seamlessState()
                }
            }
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
            info.reach = await reach(of: configuration, credentials: info.credentials)
            if configuration.daemonNetwork != nil, let records = try? loadNetworkRecords(),
                let machines = try? await library.machines()
            {
                let running = await networks.networks()
                info.fixedAddress = records.address(of: configuration, library: machines, running: running)
                info.networkInterface = configuration.daemonNetwork.flatMap {
                    records.spec(for: $0, library: machines, running: running).externalInterface
                }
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
    func refuseWhileUpdatingMacOS(_ machine: MachineConfiguration) throws {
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
    func recordFirstAnswer(of id: VirtualMachineID) async {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        _ = try? await library.recordFirstAgentAnswer(of: id)
        endTurn(turn)
    }

    // A Linux guest takes a host name it has yet to take, a clone's without cloud-init or one the person changed,
    // through its agent, in a task of its own; one that does not take it is asked again at the agent's next answer
    // (ADR-0156, ADR-0235).
    func nameGuest(of id: VirtualMachineID) async {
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
    // at its next start only after that start (ADR-0082 point 12). An ask while the same attempt runs, as an account's
    // sign-in after the guest restarted under it, is tried once that attempt ends without keeping the screen on.
    func keepScreenOn(of id: VirtualMachineID, account: String? = nil) async {
        let key = account ?? ""
        let turn = ScreenTurn(machine: id, account: key)
        guard let record = records[id], !record.status.state.isFinal, !record.keptScreens.contains(key),
            account != nil || !record.screenWaitsForRestart,
            let machine = await library.machine(id: id), machine.preset == .agentSandbox
        else { return }
        guard keepingScreens.insert(turn).inserted else {
            screensAskedAgain.insert(turn)
            return
        }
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
            let askedAgain = screensAskedAgain.remove(turn) != nil
            guard let now = records[id], now.run == record.run, !now.status.state.isFinal else { return }
            if let failure {
                if waitsForRestart {
                    records[id]?.screenWaitsForRestart = true
                }
                append(.screenNotKeptOn(reason: failure), for: id, name: machine.name)
                if askedAgain {
                    await keepScreenOn(of: id, account: account)
                }
            } else {
                records[id]?.keptScreens.insert(key)
                append(.screenKeptOn(account: account), for: id, name: machine.name)
            }
        }
    }

    // A machine's next cold boot leaves its first-run tools out once its agent answered in this run (ADR-0093 point 13,
    // ADR-0117).
    func recordAnswerInRun(of id: VirtualMachineID) async {
        guard let record = records[id], !record.agentAnswered, record.spec.guestTools != nil else { return }
        records[id]?.agentAnswered = true
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        _ = try? await library.recordAgentAnsweredInLastRun(true, of: id)
        endTurn(turn)
    }

    // A Linux machine, or an imported Windows machine, whose agent never answered, once a wait for it ended or it has
    // run a start's timeout without it in this osmatesd's run (ADR-0090, ADR-0117). No agent runs in macOS Recovery
    // (ADR-0237).
    private func neverAnswered(_ machine: MachineConfiguration) -> Bool {
        guard Self.isToldOfTheAgent(machine), machine.firstAgentAnswer == nil, !isInRecovery(machine.id) else {
            return false
        }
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
        guard records[id]?.status.state == .running, !isInRecovery(id), let machine = await library.machine(id: id),
            Self.isToldOfTheAgent(machine), machine.firstAgentAnswer == nil
        else { return error }
        agentWaitsEnded.insert(id)
        // Linux installed by hand takes its agent from its OSMATES disc, as an imported machine does (ADR-0204).
        return .guestAgentNeverAnswered(
            machine: machine.name, system: machine.operatingSystem, imported: machine.takesAgentFromDisc)
    }

    private func isInRecovery(_ id: VirtualMachineID) -> Bool {
        records[id].map { !$0.status.state.isFinal && $0.spec.startsInRecovery } ?? false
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
    func runningForwarder(of key: PortForward.Key, besides machine: VirtualMachineID) -> String? {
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

    func recordViewEnd(_ view: UUID, of id: VirtualMachineID, name: String, _ end: RemoteViewEnd) async {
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

    // MARK: - Answers from workers (ADR-0071)

    // A worker that does not answer within `bound` is reported with its log; its call is left to end by itself. The
    // bound stands still while the guest is held.
    func answered<Result: Sendable>(
        by id: VirtualMachineID, call: String, within bound: Duration, isInput: Bool = false,
        _ operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        do {
            return try await withDeadline(
                bound, on: timing.clock, standingStill: { [weak self] in await self?.heldTime(of: id) ?? .zero },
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
        records[id]?.heldTime(at: now) ?? .zero
    }

    // A snapshot of a running machine holds its guest while the machine's state stays running.
    func holdForSnapshot(_ id: VirtualMachineID, _ isHeld: Bool) {
        guard var record = records[id] else { return }
        record.isSnapshotting = isHeld
        record.noteHold(at: now)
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
                machine: record?.status.name ?? id.description, earlierUnansweredFor: now - since,
                worker: record?.status.workerProcessIdentifier ?? record?.launched)
        }
        let ahead = inputAhead[id]?.values.reduce(Duration.zero, +) ?? .zero
        // The worker's own short turns, the person's input in the window and placing the pointer.
        let bound = own + ahead + .seconds(10)
        let token = UUID()
        let sent = now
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
    func machineShowingItsScreen(_ id: VirtualMachineID, display: Int = 0) async throws -> any MachineControl {
        reapExitedWorkers()
        if let record = records[id], record.status.state == .stopping, record.status.shutdownWait != nil,
            let control = record.control
        {
            guard record.spec.display != nil else { throw ServiceError.displayUnavailable(record.status.name) }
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
            try await liftWindowsLoginScreen(for: actions, of: id, with: control, origin: origin)
        case .window, .view, .osmatesd:
            break
        }
        try await perform(actions, on: id, with: control, by: caller, origin: origin, frame: frame)
    }

    // Windows' login and lock screens take back their curtain after about 35 seconds without a key, and the keys that
    // lift it never reach a box, so text typed there waits until a text box has the keyboard: the password box, or
    // another as a user name box (ADR-0145).
    private func liftWindowsLoginScreen(
        for actions: [InputAction], of id: VirtualMachineID, with control: any MachineControl, origin: InputOrigin
    ) async throws {
        guard let record = records[id], record.spec.guestSystem == .windows,
            actions.contains(where: { if case .type = $0 { true } else { false } }),
            let state = try? await session(of: control, in: id), Self.showsWindowsLogonUI(state)
        else { return }
        switch try await untilTheKeyboardReaches([.passwordBox, .textBox], of: id, with: control, origin: origin) {
        case .box, .signedIn, .noLoginScreen:
            return
        case .elsewhere(let focus):
            let seconds = Int(Milliseconds(timing.signInFocus).wholeSeconds)
            throw ServiceError.loginScreenKeptKeys(machine: record.status.name, focus: focus, seconds: seconds)
        }
    }

    // LogonUI shows its login screen with nobody signed in, and its lock screen over a signed-in account.
    private static func showsWindowsLogonUI(_ state: GuestSessionState) -> Bool {
        state.showsLoginScreen || (state.user != nil && state.isLocked == true)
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
                own: InputAction.answerBound(actions, typesOnGuestLayout: mapped)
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
            guard record.spec.display != nil else { throw ServiceError.displayUnavailable(record.status.name) }
            control = stopping
        } else {
            control = try await controllableMachine(id, allowingPaused: true)
        }
        try await answered(by: id, call: "the request to show its window", within: timing.quickAnswer) {
            try await control.showWindow()
        }
    }

    // MARK: - Display (ADR-0044)

    // A display after the first takes a size while the machine runs, and the machine keeps none of it: its window asks
    // for its own at the next start (ADR-0226).
    public func resizeDisplay(of name: String, display index: Int, width: Int, height: Int, scale: Int?) async throws
        -> DisplayResizeResult
    {
        reapExitedWorkers()
        let configuration = try? await library.machine(named: name)
        let active =
            configuration.flatMap { records[$0.id] }.flatMap { $0.status.state.isFinal ? nil : $0 }
            ?? records.values.first { !$0.status.state.isFinal && MachineReference(name).names($0.status) }
        guard let spec = active?.spec ?? configuration.map(library.spec(for:)) else {
            throw ServiceError.noSuchMachine(name)
        }
        guard let current = spec.display else { throw ServiceError.displayUnavailable(spec.name) }
        do {
            try spec.checkDisplay(index)
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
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
            guard index == 0 else {
                throw ServiceError.invalidInput(
                    "\(configuration.name) is stopped. Display \(index) takes the size of its window when the machine "
                        + "runs; only display 0's size is kept.")
            }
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
        let result = try await control.resizeDisplay(display, on: index)
        guard index == 0 else { return result }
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
    func displayShows(_ shown: DisplaySpec, on id: VirtualMachineID) async {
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
        var bound = request.answerBound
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
                "OSMates keeps no password for a Linux machine, so it cannot sign in to one. A desktop machine signs "
                    + "in by itself when it starts; its lock screen takes the password you gave it.")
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
            let seconds = Milliseconds(timing.signInFocus).wholeSeconds
            let bound = seconds == 1 ? "1 second" : "\(seconds) seconds"
            switch try await untilTheKeyboardReaches([.passwordBox], of: id, with: control, origin: origin) {
            case .box:
                break
            case .signedIn(let user):
                return Self.alreadySignedIn(user, account: account)
            case .noLoginScreen:
                return Verification(.unverified, Self.noLoginScreen)
            case .elsewhere(.textBox):
                return Verification(
                    .unverified,
                    "Nothing was typed: another text box of Windows' login screen, as a user name box, kept the "
                        + "keyboard for \(bound); type into it and press Tab, then sign in again.")
            case .elsewhere(.otherControl):
                return Verification(
                    .unverified,
                    "Nothing was typed: another control of Windows' login screen kept the keyboard for \(bound), as "
                        + "the message that a password is incorrect does; dismiss it, then sign in again.")
            case .elsewhere:
                return Verification(
                    .unverified,
                    "Nothing was typed: Windows' login screen did not give its password box the keyboard within "
                        + "\(bound); try again.")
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
                try await timing.clock.sleep(for: timing.signInUndrawnBefore)
                try await perform(
                    [.press(Keystroke(.control))], on: id, with: control, by: .osmatesd, origin: origin, frame: nil)
                try await timing.clock.sleep(for: timing.signInUndrawnAfter)
                unseen = " The password was typed while OSMates could not see the screen."
            }
            try await type(password, after: [], to: machine, with: control, origin: origin)
        }
        guard let before else {
            return Verification(
                .unverified, "The password was typed; the guest agent cannot tell who is signed in.\(unseen)")
        }
        // Asks at least once, however late this runs after the typing.
        let deadline = SuspendingClock.now + timing.signInVerification
        repeat {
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
        } while SuspendingClock.now < deadline
        return Verification(
            .failed, "The guest agent still reports no one signed in; the password may be wrong.\(unseen)")
    }

    // Where the rounds of Control and focus reads left Windows' keyboard.
    enum LoginScreenRounds: Equatable {
        // One of the boxes asked for.
        case box(LoginFocus)
        case signedIn(String?)
        case noLoginScreen
        // The bound passed with the last reading elsewhere.
        case elsewhere(LoginFocus)
    }

    // A Control sent to the black screen is lost, so each round presses it again (ADR-0145).
    private func untilTheKeyboardReaches(
        _ boxes: Set<LoginFocus>, of id: VirtualMachineID, with control: any MachineControl, origin: InputOrigin
    ) async throws -> LoginScreenRounds {
        let deadline = SuspendingClock.now + timing.signInFocus
        var focus = LoginFocus.nothing
        repeat {
            let round = SuspendingClock.now
            try await perform(
                [.press(Keystroke(.control))], on: id, with: control, by: .osmatesd, origin: origin, frame: nil)
            let left = max(.zero, deadline - SuspendingClock.now)
            focus = try await loginFocus(of: id, with: control, waiting: min(timing.signInFocusRound, left))
            if boxes.contains(focus) { return .box(focus) }
            if let state = try? await session(of: control, in: id) {
                if state.isSignedIn == true { return .signedIn(state.user) }
                if Self.showsNoLoginScreen(state) { return .noLoginScreen }
            }
            // A guest that answers before the wait ends does not set the pace of the presses.
            let next = min(round + timing.signInFocusRound, deadline)
            if SuspendingClock.now < next { try await Task.sleep(until: next, clock: .suspending) }
        } while SuspendingClock.now < deadline
        return .elsewhere(focus)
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
        let home = try await access.authorize("\(key.line) osmates \(machine.hostName)", as: user)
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
            name: machine.name, hostName: names[id]?.dialed ?? SSHHostNames.qualified(machine.hostName),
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
        let started = try await startMachine(
            named: machine.id.description, options: StartOptions(opensWindow: false))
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

    func refuseDuringWorkspaceWork(_ machine: MachineConfiguration) throws {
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
        if let needs = USBAvailability.on(library.host.macOS) {
            return .remembered(keys, machine: machine, availability: needs)
        }
        if let record, !record.status.state.isFinal {
            if let notNow = Self.usbNotNow(record) {
                return .remembered(keys, machine: machine, availability: .notNow(notNow))
            }
            guard let control = record.control else { throw ServiceError.workerNotReady(record.status.name) }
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
        if let needs = USBAvailability.on(library.host.macOS) { throw ServiceError.usbNotNow(machine: machine, needs) }
        guard let record, !record.status.state.isFinal else {
            if let configuration, await suspendedRefusal(of: configuration) != nil {
                throw ServiceError.usbNotNow(machine: machine, .notNow(.suspended))
            }
            throw ServiceError.usbNotNow(machine: machine, .notRunning)
        }
        if let notNow = Self.usbNotNow(record) { throw ServiceError.usbNotNow(machine: machine, .notNow(notNow)) }
        guard let control = record.control else { throw ServiceError.workerNotReady(record.status.name) }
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
            guard let control = record.control else { throw ServiceError.workerNotReady(record.status.name) }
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
    func offlineStatus(of machine: OfflineMachine) -> VirtualMachineStatus {
        let configuration = machine.configuration
        if let record = records[configuration.id], !record.status.state.isFinal {
            return record.status
        }
        return VirtualMachineStatus(
            id: configuration.id, name: configuration.name, hostName: configuration.hostName, state: .offline,
            detail: "\(machine.volume) isn't attached", display: configuration.display)
    }

    private func offlineInfo(of name: String) async throws -> MachineInfo {
        guard
            let machine = await library.offlineMachines().first(where: {
                MachineReference(name).names($0.configuration)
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
            let name = AgentTemplate.name(avoiding: try await library.nameIndex())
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
    func countLayout(of machine: MachineConfiguration) {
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

    // By the layout counted after the machine last stopped, as `vm info` gives it (ADR-0053).
    func refuseWhileItMayStall(_ machine: MachineConfiguration, _ step: FragmentedDiskStep, force: Bool) async throws {
        guard !force, machine.operatingSystem == .windows, isActive(machine.id), let layout = layouts[machine.id],
            var usage = await library.diskUsage(of: machine)
        else { return }
        usage.layout = layout
        guard usage.mayStallWindows else { return }
        throw ServiceError.fragmentedDiskWhileRunning(machine: machine.name, extents: layout.extents, step: step)
    }

    // The disk was reverted, compacted or deleted: what was counted of it, and a count under way, are of the old one.
    func forgetLayout(of id: VirtualMachineID) {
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

    func keepFinalThumbnail(of id: VirtualMachineID) async {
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
        guard
            let id = events.last(where: { Self.names($0.machine, $0.name, nil, name) })?.machine
                ?? VirtualMachineID(name)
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

extension VirtualMachineState {
    // A paused machine's guest is held, and its screen still shows (ADR-0046).
    var showsScreen: Bool { self == .running || self == .paused }
}

extension Error {
    // The gate refused a step of an outdated osmatesd (ADR-0093 point 5).
    var isUpdatePending: Bool {
        if case .updatePending = self as? ServiceError { true } else { false }
    }
}

extension VirtualMachineSupervisor: RemoteViewHosting {}
