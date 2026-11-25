import Foundation
import OSMatesDomain

public actor VirtualMachineRunner {
    public struct Timing: Sendable {
        // How long a request waits for the agent of a guest that is still booting.
        public var guestAgentWait: Duration
        // How often the guest monitor asks the agent what the screen shows, and how long an agent may take to answer
        // and still count as answering; a shutdown waits as long for the agent's answer to power/off (ADR-0049). One
        // heartbeat waits for its reply at a time, up to `heartbeatReplyDeadline` (ADR-0071).
        public var heartbeatInterval: Duration
        public var heartbeatTimeout: Duration
        public var heartbeatReplyDeadline: Duration
        // How long a request about a program waits for an agent that does not answer, or a guest the host holds,
        // before it says what the guest does, and how long the worker remembers a program nobody asks about, on
        // `programClock`, which tests move (ADR-0071); element reads are kept on it too (ADR-0142).
        public var answerWait: Duration
        public var startedProcessKept: Duration
        public var programClock: @Sendable () -> SuspendingClock.Instant
        // An agent silent this long is lost; a guest whose agent is lost and whose screen is still this long is
        // unresponsive.
        public var agentLostAfter: Duration
        public var unresponsiveAfter: Duration
        // How long an update may take before an agent of the app's build answers: a Windows guest that puts its old
        // agent back takes about two and a half minutes (ADR-0040).
        public var agentUpdateWait: Duration
        // How long a paste waits for the agent, without waiting for an update.
        public var pasteWait: Duration
        // How long Windows gets to set a display's mode and scale, and the display to show the size then (ADR-0044).
        public var displayGuestStep: Duration
        public var displayShownWithin: Duration
        // How long the window says the guest was asked to shut down, which it may decline (ADR-0048).
        public var shutDownRequestShown: Duration
        // How long a snapshot holds a running machine before the window and the machine's state say so, and how long
        // a shutdown waits for one before the guest's grace starts (ADR-0053).
        public var snapshotShownAfter: Duration
        public var snapshotWait: Duration
        // A Windows stop's watch, stall and cap (ADR-0060); CBS gives its preshutdown an hour in 15-minute blocks.
        public var shutdownWatch: Duration
        public var windowsShutdownStall: Duration
        public var windowsShutdownCap: Duration
        // Keeps the minutes in the wait's detail true.
        public var waitDetailEvery: Duration
        // power/off again restarts a shutdown Windows aborted.
        public var lateAgentEvery: Duration
        // Vision's first read of a new build takes minutes.
        public var screenReadWait: Duration
        public var restartReadWait: Duration
        public var stopReadPause: Duration
        public var restartQuickBoot: Duration
        public var displayWake: Duration
        // How long an installation goes on without a daemon that takes it back (ADR-0063).
        public var installRejoinLimit: Duration
        // The guest's readiness (ADR-0078): how long from the agent's first answer an IPv4 address may take, how often
        // guest/info is asked for one until then and after, how often a guest that is not connected is checked again,
        // and how long each connection of the check gets.
        public var addressWithin: Duration
        public var addressPoll: Duration
        public var addressRecheck: Duration
        public var readinessRecheck: Duration
        public var probeTimeout: Duration
        public var macOSSetUp: MacOSSetUp.Timing
        // How long an agent's pointer action waits for the window's pointer, and how much of that a machine's agent gets
        // within a window of time (ADR-0085).
        public var agentPointerLimit: Duration
        public var approachBudget: Duration
        public var approachWindow: Duration
        // How long a suspend and a snapshot wait for the guest agent to write the guest's cached data to its disks
        // (ADR-0064).
        public var suspendFlush: Duration
        public var snapshotFlush: Duration
        // A NAT attachment Virtualization.framework disconnects this soon after the start failed to start (ADR-0104).
        public var startNetworkWindow: Duration
        // How often a recording's video looks at the room on its volume, and how long the stop's report and a rejoin
        // wait for the videos to end (ADR-0101 point 13).
        public var videoRoomCheck: Duration
        public var videoEndLimit: Duration
        // After a wake, how long apart the two checks of a guest that lost its internet are, how long the Mac's own
        // path has to have been usable, and how long the check waits for it; a join after a lost attachment comes at
        // most this often (ADR-0109).
        public var wakeRecheck: Duration
        public var pathSteady: Duration
        public var pathWait: Duration
        public var lossJoinEvery: Duration
        // How long after the Mac's paths change its route is read, and how often it is read anyway (ADR-0078 point 12,
        // amended).
        public var uplinkSettle: Duration
        public var uplinkPoll: Duration
        public var driverPassLimit: Duration
        public var driverDisplayWait: Duration
        public var installerRetryEvery: Duration
        public var installerRetryFor: Duration
        // How long after a boot's login screen or sign-in its GPU may still draw first (ADR-0114).
        public var gpuDrawsAfterLogin: Duration
        // How long the agent's hand-out waits for the guest to register Rosetta (ADR-0134).
        public var rosettaWait: Duration
        // How long after a DNS connection ended, or none opened, the next opens, and after the agent refused it
        // (ADR-0015, amended).
        public var guestDNSRetry: Duration
        public var guestDNSRefusedRetry: Duration
        // How long a program's start waits for the guest to trust the credential authority (ADR-0160).
        public var trustWait: Duration
        public var memoryInterval: Duration
        // How long an insert waits for its image to open, and an eject the guest holds for the guest (ADR-0152).
        public var discOpen: Duration
        public var discGuestWait: Duration
        // How often a firmware update's wait for Windows reads the screen while the agent is silent, and how long it
        // waits while the screen shows update work (ADR-0172).
        public var windowsBootPoll: Duration
        public var windowsLongestBoot: Duration
        // The clock the host's holds and the guest's time are read on, which tests move.
        var guestClock: @Sendable () -> SuspendingClock.Instant = { .now }
        // The clock WinFsp's tries count the guest's time on, which tests move.
        var installerClock: @Sendable () -> SuspendingClock.Instant = { .now }
        // The Mac's time a read-back of the guest's clock brackets, which tests fix.
        var hostTime: @Sendable () -> Date = { .now }
        // The clock the network check's wait for the guest's answer counts on, which tests move.
        var probeClock: any Clock<Duration> = SuspendingClock()
        // The clock the wait before the agent's next try runs on, which tests move.
        var agentRetryClock: any Clock<Duration> = SuspendingClock()

        public init(
            guestAgentWait: Duration = .seconds(60), heartbeatInterval: Duration = .seconds(2),
            heartbeatTimeout: Duration = .seconds(5), heartbeatReplyDeadline: Duration = .seconds(5 * 60),
            answerWait: Duration = GuestProcessLimits.maximumWait,
            startedProcessKept: Duration = GuestProcessLimits.keptUnasked,
            programClock: @escaping @Sendable () -> SuspendingClock.Instant = { .now },
            agentLostAfter: Duration = .seconds(10),
            unresponsiveAfter: Duration = .seconds(30), agentUpdateWait: Duration = .seconds(180),
            pasteWait: Duration = .seconds(10), displayGuestStep: Duration = .seconds(10),
            displayShownWithin: Duration = .seconds(5), shutDownRequestShown: Duration = .seconds(120),
            snapshotShownAfter: Duration = .seconds(1), snapshotWait: Duration = VirtualMachineRunner.snapshotWait,
            shutdownWatch: Duration = .seconds(20), windowsShutdownStall: Duration = .seconds(10 * 60),
            windowsShutdownCap: Duration = .seconds(2 * 60 * 60), waitDetailEvery: Duration = .seconds(60),
            lateAgentEvery: Duration = .seconds(60), screenReadWait: Duration = .seconds(180),
            restartReadWait: Duration = .seconds(30), stopReadPause: Duration = .seconds(2),
            restartQuickBoot: Duration = GuestRestarts.quickBoot, displayWake: Duration = .seconds(2),
            installRejoinLimit: Duration = VirtualMachineSupervisor.rejoinGrace,
            addressWithin: Duration = .seconds(20), addressPoll: Duration = .seconds(1),
            addressRecheck: Duration = .seconds(5), readinessRecheck: Duration = .seconds(30),
            probeTimeout: Duration = DNSLookupBudget.lookupTimeout,
            macOSSetUp: MacOSSetUp.Timing = MacOSSetUp.Timing(),
            agentPointerLimit: Duration = InputAction.approachLimit,
            approachBudget: Duration = InputAction.approachBudget,
            approachWindow: Duration = InputAction.maximumTypingDuration, suspendFlush: Duration = .seconds(5),
            snapshotFlush: Duration = .seconds(2), startNetworkWindow: Duration = .seconds(15),
            videoRoomCheck: Duration = .seconds(10), videoEndLimit: Duration = .seconds(2),
            wakeRecheck: Duration = .seconds(10), pathSteady: Duration = .seconds(10),
            pathWait: Duration = .seconds(120),
            lossJoinEvery: Duration = .seconds(60), uplinkSettle: Duration = .seconds(1),
            uplinkPoll: Duration = .seconds(10), driverPassLimit: Duration = .seconds(15 * 60),
            driverDisplayWait: Duration = .seconds(30), installerRetryEvery: Duration = .seconds(15),
            installerRetryFor: Duration = .seconds(2 * 60), gpuDrawsAfterLogin: Duration = .seconds(10),
            rosettaWait: Duration = .seconds(10), guestDNSRetry: Duration = .seconds(1),
            guestDNSRefusedRetry: Duration = .seconds(10), memoryInterval: Duration = MemoryWatch.interval,
            discOpen: Duration = DiscDrive.openLimit, discGuestWait: Duration = DiscDrive.guestWait,
            trustWait: Duration = .seconds(30), windowsBootPoll: Duration = .seconds(5),
            windowsLongestBoot: Duration = FirmwareUpdate.longestBootWait
        ) {
            self.guestAgentWait = guestAgentWait
            self.heartbeatInterval = heartbeatInterval
            self.heartbeatTimeout = heartbeatTimeout
            self.heartbeatReplyDeadline = heartbeatReplyDeadline
            self.answerWait = answerWait
            self.startedProcessKept = startedProcessKept
            self.programClock = programClock
            self.agentLostAfter = agentLostAfter
            self.unresponsiveAfter = unresponsiveAfter
            self.agentUpdateWait = agentUpdateWait
            self.pasteWait = pasteWait
            self.displayGuestStep = displayGuestStep
            self.displayShownWithin = displayShownWithin
            self.shutDownRequestShown = shutDownRequestShown
            self.snapshotShownAfter = snapshotShownAfter
            self.snapshotWait = snapshotWait
            self.shutdownWatch = shutdownWatch
            self.windowsShutdownStall = windowsShutdownStall
            self.windowsShutdownCap = windowsShutdownCap
            self.waitDetailEvery = waitDetailEvery
            self.lateAgentEvery = lateAgentEvery
            self.screenReadWait = screenReadWait
            self.restartReadWait = restartReadWait
            self.stopReadPause = stopReadPause
            self.restartQuickBoot = restartQuickBoot
            self.displayWake = displayWake
            self.installRejoinLimit = installRejoinLimit
            self.addressWithin = addressWithin
            self.addressPoll = addressPoll
            self.addressRecheck = addressRecheck
            self.readinessRecheck = readinessRecheck
            self.probeTimeout = probeTimeout
            self.macOSSetUp = macOSSetUp
            self.agentPointerLimit = agentPointerLimit
            self.approachBudget = approachBudget
            self.approachWindow = approachWindow
            self.suspendFlush = suspendFlush
            self.snapshotFlush = snapshotFlush
            self.startNetworkWindow = startNetworkWindow
            self.videoRoomCheck = videoRoomCheck
            self.videoEndLimit = videoEndLimit
            self.wakeRecheck = wakeRecheck
            self.pathSteady = pathSteady
            self.pathWait = pathWait
            self.lossJoinEvery = lossJoinEvery
            self.uplinkSettle = uplinkSettle
            self.uplinkPoll = uplinkPoll
            self.driverPassLimit = driverPassLimit
            self.driverDisplayWait = driverDisplayWait
            self.installerRetryEvery = installerRetryEvery
            self.installerRetryFor = installerRetryFor
            self.gpuDrawsAfterLogin = gpuDrawsAfterLogin
            self.rosettaWait = rosettaWait
            self.guestDNSRetry = guestDNSRetry
            self.guestDNSRefusedRetry = guestDNSRefusedRetry
            self.trustWait = trustWait
            self.memoryInterval = memoryInterval
            self.discOpen = discOpen
            self.discGuestWait = discGuestWait
            self.windowsBootPoll = windowsBootPoll
            self.windowsLongestBoot = windowsLongestBoot
        }
    }

    let id: VirtualMachineID
    let worker: Int32
    let coordinator: any WorkerCoordinator
    // Keeps the machine while osmatesd is of another build (ADR-0093 point 14).
    let foreignLink: (any ForeignWorkerLink)?
    let engine: any VirtualMachineEngine
    // The Mac's routes, name servers and firewall, which the guest's readiness and a network problem name (ADR-0078).
    let hostNetwork: any HostNetwork
    // The keep-awake assertion, and the Mac's own path, which a guest's network after a wake is judged against
    // (ADR-0109).
    let idleSleep: (any IdleSleepPrevention)?
    let internetPath: (any HostInternetPath)?
    var hostSleep = RunnerHostSleep()
    var rosetta = RunnerRosetta()
    var networkJoins = NetworkJoins()
    private let bundleLock: (any BundleLock)?
    private let retryDelays: [Duration]
    let timing: Timing
    private let readWorkerLog: @Sendable () async throws -> String
    let log: @Sendable (String) -> Void
    // The window's side of osmatesd's showWindow, which returns once the window has the person's attention.
    private let showWindowForThePerson: @Sendable () async -> Void
    // The agents of the app's build, read when the worker starts, or why there are none.
    private let guestAgents: Result<[GuestAgentPackage], ServiceError>
    // The Mac's pasteboard and files, which only a worker with a window has (ADR-0045).
    let clipboardHost: ClipboardHost?
    // The organization's keys, read at each drag and drop of the window (ADR-0195).
    let policy: OrganizationPolicy
    let screenReader: (any TextRecognizer)?
    // The worker's own footprint, and a Debug worker's test allowance; without a reader, no watch (ADR-0149).
    let processMemory: (any ProcessMemory)?
    let memoryAllowance: @Sendable () -> UInt64?
    var memoryWatch = RunnerMemory()
    // What a macOS guest's agent says it can use of the machine's memory (ADR-0177).
    var guestMemory = RunnerGuestMemory()
    // The Mac's copies of Apple's layouts, which a macOS guest's text and shortcuts are mapped on; nil types as U.S.
    // (ADR-0125).
    let hostLocale: (any HostLocaleSource)?
    // The space for important use of the volume that holds a folder, which a save of memory checks first (ADR-0064).
    let capacity: (@Sendable (URL) throws -> LibraryVolume)?
    // The spec's suspension place; without it the machine does not suspend (ADR-0064).
    let suspensions: (any SuspensionStore)?
    // The Mac's build, which a suspension records as a snapshot's does.
    let hostBuild: String?
    // The app's build this worker runs, which its bundle lock and an announcement to another build name (ADR-0093).
    let build: AppBuild?
    // osmatesd is of another build, named so: it reaches the machine only through `end` (ADR-0093 point 14).
    var servesOtherBuild: String?
    // A suspend under way, which a stop or a quit waits for, and what it committed.
    var suspending: Task<Suspension, any Error>?
    var suspension: Suspension?
    var isSuspending = false
    // Read once the machine is made.
    var memorySaving = MemorySaving.unsupported("the machine has not started")
    // The answer osmatesd last heard, which a check-in starts at false (ADR-0111).
    var recordedCanSuspend = false
    var clipboard = RunnerClipboard()
    // Programs' requests in the guest, relayed to osmatesd (ADR-0131).
    var guestCalls = RunnerGuestCalls()
    // The microphone's state the events last recorded (ADR-0099).
    var lastMicrophone: MicrophoneState?
    // The camera's state the events last recorded (ADR-0198).
    var lastCamera: CameraState?
    // Recordings' videos by their session, and what each that ended before osmatesd asked left (ADR-0101 point 13).
    var videos: [AgentSessionID: RunnerVideo] = [:]
    var endedVideos: [AgentSessionID: Task<VideoSummary, Never>] = [:]
    var videoStarts: [AgentSessionID: Task<Void, any Error>] = [:]
    var videoRoomWatch: Task<Void, Never>?
    // What the guest sees of the machine's shares (ADR-0043).
    var shareStatuses: [ShareStatus] = []
    let discImages: (any DiscImages)?
    var discs = DiscState()
    // The USB devices macOS gives OSMates, which this run follows (ADR-0191).
    let usbAccessories: (any USBAccessories)?
    var usb = RunnerUSB()
    // Where the agent mounted the shares, and which; the Mac's changes replayed there (ADR-0082).
    var shareMount: (root: String, generation: String, shares: [SharedFolder])?
    // Why the agent did not mount the shares served now.
    var shareMountFailure: String?
    var shareMounting: Task<Void, Never>?
    var shareReplay: ShareEventReplay?
    // The guest's step of a disk growth: the call in flight, and whether this run is done with it (ADR-0088).
    var partitionGrowing: Task<Void, Never>?
    var partitionGrowthSettled = false
    // The app's Windows driver files, the pass's cuts in this run, whether it ended, and the guest restarts seen;
    // display reports the pass held, a fall back waiting for the agent, and this boot's display (ADR-0114).
    let windowsDriverFiles: (any WindowsDriverFiles)?
    let driverSet: WindowsDriverSet
    var driverPassCuts = 0
    var driverPassSettled = false
    var isInstallingDrivers = false
    var guestRestarts = 0
    var heldDisplaySource: DisplaySource?
    var bootDisplay = BootDisplay()
    // What the guest's agent last named of its USB controllers, for a machine whose saved memory needs their driver
    // (ADR-0079).
    var usbControllers: [GuestUSBController]?
    let shareEvents: ShareEventReplay.Host?

    var isPerformingInput = false
    private var inputWaiters: [CheckedContinuation<Void, Never>] = []
    // Where input last put the pointer; the engine forgets it when Windows' mode changes (ADR-0044).
    var pointer: DisplayPoint?
    // A mode Windows changed to, which the pointer has yet to go back into.
    private var pointerReturnsInto: DisplaySpec?
    // What callers' actions left down and who holds each: a caller's end lets go of what only it holds, a pause and
    // the end of osmatesd's session what any caller but the window holds (ADR-0054, ADR-0074).
    var heldByCallers = CallersHeldInput()
    // The key each caller's mapped keyDown pressed, which its keyUp lifts (ADR-0115).
    var shortcutKeys: [InputCaller: [Key: Key]] = [:]
    // The person's input on the machine's window that waits for the input turn, oldest first (ADR-0043), and the
    // relative mouse's buttons last sent (ADR-0113).
    private(set) var windowInputs: [WindowInput] = []
    private var isSendingWindowInput = false
    private var mouseButtons: Set<MouseButton> = []
    private var isApplyingChange = false
    private var changeWaiters: [CheckedContinuation<Void, Never>] = []
    private var isChangingLifecycle = false
    private var lifecycleWaiters: [CheckedContinuation<Void, Never>] = []
    // A person's pause past its checks, which a shutdown waits for and lifts.
    private var isPausing = false
    // A snapshot holds the machine: the guest's agent cannot answer, and a shutdown waits for it (ADR-0053).
    private var isTakingSnapshot = false
    private var snapshotNotice: Task<Void, Never>?
    private var isSnapshotShown = false
    private(set) var machine: (any RunningMachine)?
    var resizing: DisplayResizing?
    // The display the machine last took as shown, from the one it starts with.
    private var recordedDisplay: DisplaySpec?
    private var agent = AgentState.unavailable(problem: nil)
    private var connectStep: Task<Void, Never>?
    private var finishedConnectSteps = 0
    private(set) var agentWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var failedUpdates: [UpdatePair: FailedUpdate] = [:]
    // The agent the events last said connected. An update clears it, so the agent after it is announced even when
    // it is the build that served before.
    private var announcedAgent: GuestAgentBuild?
    // An agent answered in this run, so a disk image's cloud-init ran (ADR-0165).
    private(set) var agentAnsweredInRun = false
    // Every run sets the guest's clock at the agent's first answer, and again after a restore, a pause, a snapshot's
    // hold or a restart of the guest (ADR-0065), and reads it back (ADR-0078).
    private var needsClock = true
    var readiness = RunnerReadiness()
    // Times the clock fell behind. A clock set that an agent answers only after another leaves the clock behind.
    private var clockLapses = 0
    private var clockStep: Task<Void, Never>?
    // The offset from UTC the agent last reported for Windows' zone, logged once a change (ADR-0065).
    private var reportedZoneOffset: Int?
    // Why the machine is paused, while it is; reported again to a restarted supervisor.
    private(set) var pauseReason: PauseReason?
    // The agent's lease the window shows, and when the person last used the window (ADR-0077 point 9).
    var control: ControlState?
    var lastPersonInput: ContinuousClock.Instant?
    // The window's drawing of the agent's pointer, the agent's input in its turn, the last stop of the agent's driving,
    // and the approaches of the last `approachWindow` (ADR-0085).
    var pointerPresenter: (any AgentPointerPresenter)?
    var agentInput: (id: Int, task: Task<Void, any Error>)?
    var agentInputs = 0
    var agentStop: AgentStop?
    var approaches: [(at: ContinuousClock.Instant, took: Duration)] = []
    // A run's throwaway clone osmatesd kept for the person, and whether its window shows or the person closed it.
    var keptForThePerson = false
    var windowShows = false
    var windowClosedByThePerson = false
    // The boxes of the elements the guest last listed, by ref, for the agent's pointer.
    private var elementBoxes: (width: Int, height: Int, epoch: DisplayEpoch?, boxes: [String: ElementBox])?
    // The machine's last element reads, for reads of what changed since one (ADR-0142).
    private var elementReads = AccessibilityReads()
    // The window's last request for a display, and the last display shown, while paused: both wait for the guest.
    private var heldWindowRequest: DisplaySpec?
    private var heldShownDisplay: DisplaySpec?
    // A restore's first display is the saved state's, until the agent answers (ADR-0064).
    private var takesRestoredDisplay = false
    // The worker's one shutdown, which later requests wait for (ADR-0049).
    private var shutdown: Task<Void, Never>?
    // The window's Force Stop, which turns the machine off at once, also during a shutdown (ADR-0048).
    var isForcingStop = false
    // Why a shutdown turned the machine off, which the run loop reports with the machine's stop, in the state it names.
    var forcedOff: String?
    var forcedState = VirtualMachineState.stopped
    // Virtualization.framework can end a stop the runner asked for as a failure, when the machine's process exits
    // before the framework hears the stop, as on a loaded host: the machine is off as asked (ADR-0060).
    private var isTurningOff: Bool { isForcingStop || forcedOff != nil }
    // A forced stop through osmatesd, or the worker's termination, ends the worker with the machine (ADR-0060), and so
    // does a suspend of osmatesd's or a quit's while it lasts (ADR-0064).
    public var stopEndsWorker: Bool { endsWorker || suspendEndsWorker }
    var endsWorker = false
    var suspendEndsWorker = false
    private(set) var runEnded = false
    // A shut down the window asked the guest for, which ends the notice when the time is up (ADR-0048).
    var shutDownRequest: Task<Void, Never>?
    // From a Shut Down press until its last notice ends: a stop of the guest meanwhile was asked for (ADR-0072).
    private var isShutDownAsked = false
    private var shutDownPresses = 0
    // SIGTERM's stop comes first and its `stopping` report after, so that the stop never waits for osmatesd.
    private var isTerminating = false
    // The window's notice that the guest did not shut down, while it shows (ADR-0060).
    var unansweredNotice: Task<Void, Never>?
    // What a stop waits for while Windows works on its shutdown, or the update work the window's Shut Down saw, with
    // the detail last reported for it (ADR-0060).
    var shutdownWait: ShutdownWait?
    var waitDetail: String?
    // Screen reads, one at a time, and the read of a Windows stop under way, with what it found once it lands.
    var screenReads: Task<Void, Never>?
    var stopReadInFlight = false
    var landedStopRead: [ScreenText]??
    // Restarts of the guest, the count of the last, which waits for the read of its frame, and the stop codes read
    // after their restart was counted (ADR-0060).
    var restarts = GuestRestarts()
    // A restart during a Windows stop, which the stop takes in.
    var restartedInStop = false
    // The guest's kernel printed a panic in this life of the guest, which a stop nobody asked for then ends as failed
    // (ADR-0073).
    private var hasPanicked = false
    var restartCount: Task<Void, Never>?
    var lateStopCodes: Task<Void, Never>?
    private var reportListeners: [UUID: AsyncStream<MachineReport>.Continuation] = [:]
    private var currentReport = MachineReport(state: .starting)
    private var clipboardReports: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    var uplinkWatch: Task<Void, Never>?
    var guestDNS: Task<Void, Never>?
    private var observation = Observation()
    // When the agent last answered and the guest last wrote, without the host's holds (ADR-0071).
    var quiet = GuestQuiet(startedAt: .now)
    private var notedSilentStart = false
    // The heartbeats of the connection `heartbeatConnection`, and when the one that waits for its reply went out.
    private var heartbeats: Task<Void, Never>?
    private var heartbeatConnection = 0
    private var heartbeatSentAt: SuspendingClock.Instant?
    // Connections to the agent handed out, the last one's time, and the last restart of the guest the engine saw.
    private var connections = 0
    private var connectedAt: Date?
    private var restartedAt: Date?
    // Programs started through this worker, by their id, until they are released, nobody asked about them for
    // `startedProcessKept` or the machine stops (ADR-0071).
    private var startedProcesses: [String: StartedProcess] = [:]
    private(set) var assignment: MachineAssignment?
    // The sound streams the engine built for this run, its source included, which a suspend saves and osmatesd hears
    // with each report, so that a restore builds that set again (ADR-0144 point 8).
    private(set) var builtSound: FrameworkSound?
    // Reported again to a restarted supervisor on rejoin().
    private(set) var state = VirtualMachineState.starting
    private var isRejoining = false
    private var rejoinRequested = false
    // Sent with every accessibility request; a new one makes the guest's refs of the earlier one stale (ADR-0058).
    private var accessibilityEpoch = UInt64.random(in: .min ... .max)
    // Every rejoin sends the first assignment's installation; the lease is held for the runner's life (ADR-0063).
    private(set) var installation: MachineAssignment.Installation?
    private var bundleLease: (any BundleLease)?
    // An installation osmatesd refused or none took back reports only to its window: a report carries just the
    // machine's id, which another worker may install by then (ADR-0063).
    private var isDetached = false
    // osmatesd turned the machine off: one not started yet never starts.
    private var isPoweredOff = false
    // A macOS installation under way, which the installer's end or `endInstallation(_:)` resumes once.
    private var installerEnd: CheckedContinuation<InstallerOutcome, Never>?
    // A macOS creation's set-up, which ends with the machine (ADR-0080).
    var setUp: Task<Void, Never>?
    // The machine's forwards of the Mac's ports, and ssh's streams, through its agent (ADR-0084); nil in a worker
    // without the Mac's sockets.
    var forwarding: PortForwarding?
    // The worker's filter and the egress logs, which a worker without them runs without (ADR-0086).
    let egress: (any EgressControl)?
    let egressLog: (any EgressLog)?
    var egressState = RunnerEgress()
    var credentialState = RunnerCredentials()
    let listening: (any LoopbackListening)?
    let socketPairs: (@Sendable () throws -> (local: any HostStream, remote: FileHandle))?
    let forwardTiming: PortForwarding.Timing
    // A view's socket pair: this end for the view, the other for osmatesd to hand on (ADR-0174).
    let viewChannels: (@Sendable () throws -> (local: any ViewChannel, remote: FileHandle))?
    var views: [UUID: RunnerView] = [:]
    var viewsAgentPointer: ViewPoint?

    public init(
        id: VirtualMachineID,
        worker: Int32,
        coordinator: any WorkerCoordinator,
        foreignLink: (any ForeignWorkerLink)? = nil,
        engine: any VirtualMachineEngine,
        hostNetwork: any HostNetwork,
        bundleLock: (any BundleLock)? = nil,
        retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(10)],
        timing: Timing = Timing(),
        guestAgents: Result<[GuestAgentPackage], ServiceError>,
        workerLog: @escaping @Sendable () async throws -> String = { "" },
        log: @escaping @Sendable (String) -> Void = { _ in },
        clipboardHost: ClipboardHost? = nil,
        screenReader: (any TextRecognizer)? = nil,
        capacity: (@Sendable (URL) throws -> LibraryVolume)? = nil,
        suspensions: (any SuspensionStore)? = nil,
        hostBuild: String? = nil,
        build: AppBuild? = nil,
        listening: (any LoopbackListening)? = nil,
        socketPairs: (@Sendable () throws -> (local: any HostStream, remote: FileHandle))? = nil,
        forwardTiming: PortForwarding.Timing = PortForwarding.Timing(),
        viewChannels: (@Sendable () throws -> (local: any ViewChannel, remote: FileHandle))? = nil,
        showWindow: @escaping @Sendable () async -> Void = {},
        shareEvents: ShareEventReplay.Host? = nil,
        idleSleep: (any IdleSleepPrevention)? = nil,
        internetPath: (any HostInternetPath)? = nil,
        windowsDriverFiles: (any WindowsDriverFiles)? = nil,
        driverSet: WindowsDriverSet = .current,
        hostLocale: (any HostLocaleSource)? = nil,
        processMemory: (any ProcessMemory)? = nil,
        memoryAllowance: @escaping @Sendable () -> UInt64? = { nil },
        egress: (any EgressControl)? = nil,
        egressLog: (any EgressLog)? = nil,
        discImages: (any DiscImages)? = nil,
        usbAccessories: (any USBAccessories)? = nil,
        policy: OrganizationPolicy = .unmanaged
    ) {
        self.policy = policy
        self.discImages = discImages
        self.usbAccessories = usbAccessories
        self.processMemory = processMemory
        self.memoryAllowance = memoryAllowance
        self.egress = egress
        self.egressLog = egressLog
        self.windowsDriverFiles = windowsDriverFiles
        self.driverSet = driverSet
        self.hostLocale = hostLocale
        self.shareEvents = shareEvents
        self.idleSleep = idleSleep
        self.internetPath = internetPath
        self.id = id
        self.worker = worker
        self.coordinator = coordinator
        self.foreignLink = foreignLink
        self.engine = engine
        self.hostNetwork = hostNetwork
        self.bundleLock = bundleLock
        self.retryDelays = retryDelays
        self.timing = timing
        self.guestAgents = guestAgents
        readWorkerLog = workerLog
        self.log = log
        self.clipboardHost = clipboardHost
        self.screenReader = screenReader
        self.capacity = capacity
        self.suspensions = suspensions
        self.hostBuild = hostBuild
        self.build = build
        showWindowForThePerson = showWindow
        restarts = GuestRestarts(quickBoot: timing.restartQuickBoot)
        self.listening = listening
        self.socketPairs = socketPairs
        self.forwardTiming = forwardTiming
        self.viewChannels = viewChannels
    }

    // An installation rejoins from here on, before its machine runs (ADR-0063).
    public func checkIn() async throws -> MachineAssignment {
        let assignment = try await coordinator.checkIn(id, worker: worker, control: self)
        self.assignment = assignment
        installation = assignment.installation
        await setControl(assignment.controlState)
        return assignment
    }

    // Ends with the machine, which it lets go, with the window's reports. A rejoin since the check-in, or while the
    // machine is made, puts it on the restarted daemon's network (ADR-0010).
    public func run(_ assignment: MachineAssignment) async {
        defer {
            runEnded = true
            // A library machine's lock goes with its run, so that a start from a window kept after the stop finds it
            // free; an installation's stays until the worker ends (ADR-0063).
            if installation == nil {
                bundleLease = nil
            }
            releaseDiscs()
        }
        var assignment = assignment
        if let renewed = self.assignment {
            assignment.sharedNetwork = renewed.sharedNetwork
        }
        self.assignment = assignment
        installation = installation ?? assignment.installation
        keepMacAwake()
        publish {
            $0.display = assignment.spec.display
            $0.shortcuts = ShortcutProfile.effective(assignment.spec.shortcuts, for: assignment.spec.system)
            $0.isBasicDisplay = assignment.spec.basicDisplay == true
        }
        await startClipboard(assignment.spec.clipboard ?? .off)
        defer { finishReports() }
        defer { await endEgress() }
        if let lock = assignment.lock, await !holdBundle(lock) {
            return
        }
        if case .macOS(let boot) = assignment.spec.boot, boot.restoreImage != nil {
            await install(assignment.spec)
            return
        }
        if await refuseColdStart(of: assignment.spec) {
            return
        }
        let saved: SavedNetworkPath?
        do {
            saved = try savedNetworkPath(resuming: assignment.spec)
        } catch {
            return await reportUnrestored(error, of: assignment.spec)
        }
        let plan = Self.plannedPath(of: assignment.spec, saved: saved)
        beginEgress(assignment.spec, path: plan.path, resume: plan.resume)
        do {
            // Read before the machine's network is made, so that a change while it starts is followed too.
            let uplinkAtStart = hostNetwork.uplink()
            let machine = try await makeMachine(&assignment, networkPath: plan.path)
            self.machine = machine
            let takesDiscs = await machine.takesDiscs
            publish { $0.takesDiscs = takesDiscs }
            publishDiscs()
            if assignment.spec.frameworkSound != nil {
                builtSound = await machine.soundStatus()?.thisRun
            }
            // A restored guest runs before `restore` returns, and may capture at once (ADR-0099 point 10).
            await noteSoundControl()
            guard !isPoweredOff else { return await report(.stopped, detail: forcedOff) }
            await learnMemorySaving(of: machine)
            if let renewed = self.assignment, renewed.sharedNetwork != assignment.sharedNetwork {
                try await machine.reconnectNetwork(to: renewed.sharedNetwork)
            }
            // Vision prepares its model for each new binary, which takes minutes, before a stop, a restart or a set-up.
            if isWindowsOnEngine || setsUpMacOS, let screenReader {
                let log = log
                Task {
                    let started = ContinuousClock.now
                    await screenReader.prepare()
                    log("Text recognition is ready, \(ContinuousClock.now - started) after the machine was made.")
                }
            }
            // Apart from the machine's events, which can wait seconds for the agent.
            let windowInputReader = Task { await readWindowInputs(from: machine) }
            defer { windowInputReader.cancel() }
            await startShares(assignment.spec.shares ?? [], outside: assignment.protectedFolders, on: machine)
            // Windows' basic display keeps the firmware's size (ADR-0114).
            if let display = assignment.spec.display, assignment.spec.basicDisplay != true {
                recordedDisplay = display
                resizing = DisplayResizing(
                    machine: machine, display: display, engine: assignment.spec.boot.engine,
                    system: assignment.spec.guestSystem,
                    timing: DisplayResizing.Timing(
                        guestStep: timing.displayGuestStep, shownWithin: timing.displayShownWithin),
                    agent: { [weak self] in await self?.readyAgent() },
                    placePointer: { [weak self] display in await self?.placePointer(on: display) }, log: log)
            }
            // Saved memory the machine does not take leaves it as it was. This machine has the restore's shape, which
            // may lack the network, so osmatesd starts the reverted disk in a new one (ADR-0079); a suspension stays
            // for a later start or a discard (ADR-0064).
            if let savedState = assignment.spec.savedStateFiles {
                takesRestoredDisplay = true
                linkChanges()
                do {
                    let restored = try await machine.restore(
                        from: savedState, detached: plan.resume?.detachesBeforeResume ?? false,
                        onceRead: consumeSuspension(of: assignment.spec))
                    log("The machine \(restored).")
                    // A detached save resumed as open gets a new attachment once it runs (ADR-0086 decision 3).
                    if plan.resume?.attachesAfter == true {
                        await withEgressTurn {
                            // A change during the restore may have detached the run.
                            guard egressState.run == .direct else { return }
                            await machine.attachNetwork()
                        }
                    }
                    await record(.resumedFromMemory(restored))
                    rosetta.again = true
                    startConnectStep()
                } catch let failure as MachineRestoreFailure {
                    return await reportUnrestored(failure, of: assignment.spec)
                }
            } else {
                try await machine.start()
            }
            startMemoryWatch()
            await startForwards(assignment.spec.forwards ?? [])
            let started = ContinuousClock.now
            restarts.machineStarted(at: .now)
            quiet.started(at: guestNow)
            notedSilentStart = false
            if isPoweredOff, !isForcingStop {
                await forceStop()
            }
            await report(.running)
            if !isShuttingDown {
                await startUSB()
                monitor = Task { await monitorGuest() }
                if Self.followsUplink(assignment.spec.network) {
                    uplinkWatch = Task { await watchUplink(from: uplinkAtStart) }
                }
                if Self.resolvesThroughAgent(assignment.spec) {
                    guestDNS = Task { await carryGuestDNS(on: machine) }
                }
                if setsUpMacOS {
                    startSetUp(on: machine)
                }
            }
            if assignment.spec.network == nil {
                await showNetwork(.off)
            } else if let detached = detachedNetwork {
                await showNetwork(detached)
            }
            for await event in machine.events {
                switch event {
                case .suspended:
                    await reportSuspended()
                // A stop that crossed a suspend's commit still leaves the machine suspended.
                case .stopped where suspension != nil:
                    await reportSuspended()
                case .stopped:
                    // A Virtualization.framework guest that restarts after its panic ends the machine (ADR-0073).
                    if hasPanicked, !isShuttingDown, !isShutDownAsked, !isTerminating {
                        forcedState = .failed
                        forcedOff = Self.panicked
                        log(Self.panicked)
                    }
                    // Only a stop nobody asked for goes from running to stopped, which ends Setup (ADR-0072).
                    if isTerminating, state != .stopping {
                        await report(.stopping)
                    } else if isShutDownAsked, state == .running, !isForcingStop {
                        await report(.stopping, detail: Self.shutDownRequested)
                    }
                    await report(forcedState, detail: forcedOff)
                case .failed(let reason) where isTurningOff:
                    log("The machine was turned off; the engine reported: \(reason)")
                    await report(forcedState, detail: forcedOff)
                case .failed(let reason):
                    await report(.failed, detail: reason)
                // Taking the attachment off on purpose is no lost network, and a detached run joins nothing.
                case .networkLost(let reason) where isEgressDetached:
                    log("The detached network's attachment ended: \(reason)")
                case .networkLost(let reason):
                    let isAtStart = ContinuousClock.now - started < timing.startNetworkWindow
                    let reason = await lostNetworkReason(reason, since: started)
                    let lost = "Network connection lost: \(reason)"
                    if let pauseReason {
                        await report(.paused, detail: "\(pauseReason.description). \(lost)")
                    } else {
                        await report(.running, detail: lost)
                    }
                    await setNetwork(.lost(reason: reason))
                    // The framework drops an attachment as the Mac's network changes; the join checks the guest after.
                    if isAtStart {
                        startReadinessCheck()
                    } else {
                        joinNetwork(because: .attachmentDropped)
                    }
                case .displayChanged(let display):
                    publish { $0.display = display }
                    if takesRestoredDisplay {
                        takesRestoredDisplay = false
                        await displayRestored(display)
                    } else if isGuestHeld {
                        heldShownDisplay = display
                    } else {
                        await displayShows(display)
                    }
                case .paused(let reason):
                    await enterPause(reason)
                case .resumed:
                    await leavePause()
                case .restarted(let lastScreen):
                    // The guest read the real-time clock's whole seconds as it started again.
                    clockFellBehind()
                    forgetReadiness()
                    // The first session after it says loginScreen or signedIn, which osmatesd waits for.
                    observation.session = nil
                    restartedAt = .now
                    quiet.started(at: guestNow)
                    notedSilentStart = false
                    hasPanicked = false
                    guestRestarts += 1
                    await displayRestarted()
                    await noteRestart(lastScreen)
                case .guestKernelFault(let fault):
                    await note(fault)
                case .sound(let report):
                    await noteSound(report)
                case .soundUnavailable(let reason):
                    await noteSoundUnavailable(reason)
                case .camera(let report):
                    await noteCamera(report)
                case .displaySourceChanged(let source):
                    await noteDisplaySource(source)
                case .discEjectedByGuest(let drive, let disc):
                    await noteGuestEject(drive, disc: disc)
                case .discUnavailable(let drive, let name, let reason):
                    await noteUnavailableDisc(drive, name: name, reason: reason)
                case .usbDeviceLeft(let registryID):
                    await deviceLeft(registryID, device: usb.given.first { $0.registryID == registryID })
                }
            }
            stopUSB()
            monitor?.cancel()
            uplinkWatch?.cancel()
            guestDNS?.cancel()
            heartbeats?.cancel()
            stopMemoryWatch()
            await endViews(.machineStopped)
            await stopForwards()
            startedProcesses = [:]
            setUp?.cancel()
            connectStep?.cancel()
            clockStep?.cancel()
            readiness.task?.cancel()
            shutDownRequest?.cancel()
            unansweredNotice?.cancel()
            stopGuestCalls()
            await stopShareEvents()
            await finishRestartReads()
        } catch {
            await reportFailedRun(error)
        }
    }

    // A network the host could not give names the Mac's firewall and route. A Virtualization.framework machine still
    // starting cannot be stopped, so its worker ends with it (ADR-0078). osmatesd words the failure (ADR-0104).
    private func reportFailedRun(_ error: any Error) async {
        var failure = error as? StartFailure
        if let setup = error as? NetworkSetupError {
            failure = .network(await hostNetwork.explain(setup.problem))
        }
        let isStillRunning = await machine?.isRunning ?? false
        if isStillRunning {
            endsWorker = true
            log("The machine is still starting, which cannot be stopped; the worker ends with it.")
        }
        await report(
            .failed, detail: failure?.description ?? String(describing: error), startFailure: failure,
            endsWorker: isStillRunning)
    }

    // A NAT network's attachment the framework disconnects as the machine starts leaves it running without one, and
    // the host explains why (ADR-0104).
    private func lostNetworkReason(_ reason: String, since started: ContinuousClock.Instant) async -> String {
        guard ContinuousClock.now - started < timing.startNetworkWindow, let spec = assignment?.spec,
            spec.boot.engine == .virtualization, case .nat? = spec.network
        else { return reason }
        let problem = await hostNetwork.explain(HostNetworkProblem(step: .startMachine, cause: .disconnected(reason)))
        return problem.description
    }

    // A stopped machine's memory and objects go, once its window shows none of them, so that a window kept after the
    // stop holds neither, nor counts against the system's limit of macOS machines (ADR-0048). One that still runs, as
    // one still starting does, stays (ADR-0078).
    public func releaseMachine() async {
        guard let machine, await !machine.isRunning else { return }
        resizing = nil
        self.machine = nil
    }

    public var machineIsRunning: Bool {
        get async { await machine?.isRunning ?? false }
    }

    // The clipboard and the display hear of it before osmatesd, so that a request meanwhile finds them in step. A
    // change of reason, as when the host's volume fills while the person paused, is reported too.
    // Each change is numbered, so that the Mac's sleep can wait for osmatesd to have its report (ADR-0109).
    func enterPause(_ reason: PauseReason) async {
        guard reason != pauseReason else { return }
        let wasRunning = pauseReason == nil
        pauseReason = reason
        hostSleep.pauseChanges += 1
        let change = hostSleep.pauseChanges
        quiet.hold(reason.description, at: guestNow)
        holdReadinessCheck()
        if reason.refusesWaitsForTheGuest {
            agentChanged()
        }
        await clipboard.sync?.observePause(reason.description)
        if wasRunning {
            letGoOfCallersInputAfterTheTurn()
            await resizing?.guestPaused()
        }
        await report(.paused, detail: reason.description)
        pauseAnswered(change)
    }

    func leavePause() async {
        guard pauseReason != nil else { return }
        pauseReason = nil
        quiet.hold(isTakingSnapshot ? Self.takingSnapshot : nil, at: guestNow)
        await clipboard.sync?.observePause(nil)
        guard !isShuttingDown else { return }
        await resizing?.guestResumed()
        clockFellBehind()
        await report(.running, detail: shutDownRequest == nil ? nil : Self.shutDownRequested)
        startClockStep()
        resumeReadinessCheck()
        await takeUpHeldDisplay()
        await attachRemembered()
    }

    // The suspending clock keeps a Mac's sleep out of an installation's `installRejoinLimit` (ADR-0063).
    public func rejoin() async {
        letGoOfCallersInputAfterTheTurn()
        // The next osmatesd closes their recordings, so their files are whole before it reads them.
        await endVideos(.osmatesdLost)
        rejoinRequested = true
        guard !isRejoining else { return }
        isRejoining = true
        defer { isRejoining = false }

        var failedAttempts = 0
        var unanswered: SuspendingClock.Instant?
        while rejoinRequested, !isDetached, var current = assignment, isAlive {
            rejoinRequested = false
            current.installation = installation
            current.control = control?.lease
            current.keptForThePerson = keptForThePerson
            if let builtSound {
                current.spec.frameworkSound = builtSound
            }
            do {
                let sent = state
                var renewed = try await coordinator.rejoin(current, state: sent, worker: worker, control: self)
                renewed.installation = installation
                await setControl(renewed.controlState)
                // osmatesd could not make the shared network again; it tries at the next rejoin (ADR-0078).
                if let problem = renewed.networkProblem, renewed.sharedNetwork == nil {
                    takeRenewed(renewed)
                    let explained = await hostNetwork.explain(problem)
                    await report(state, detail: "Network connection lost: \(explained)")
                    await setNetwork(.lost(reason: explained.description))
                    throw NetworkSetupError(explained)
                }
                // A machine not made yet takes the new network from run(); a made one through the join a wake shares,
                // which takes the renewed lease (ADR-0109).
                if renewed.sharedNetwork != current.sharedNetwork, machine != nil {
                    takeRenewed(renewed)
                    do {
                        try await joinNetwork(because: .daemonRestarted).value
                    } catch {
                        assignment?.sharedNetwork = current.sharedNetwork
                        throw error
                    }
                }
                takeRenewed(renewed)
                await askCredentialRoutesAgain()
                if installation == nil {
                    await recordCanSuspend()
                    await recordLastRosettaAnswer()
                    await recordMemoryAgain()
                }
                if let pauseReason {
                    await report(.paused, detail: pauseReason.description)
                }
                if state == .stopping, shutdownWait != nil {
                    await report(.stopping, detail: waitDetail)
                } else if state != sent, state != .paused {
                    // osmatesd answers each message on its own, so a report sent meanwhile can come before the rejoin.
                    await report(state, detail: currentReport.detail)
                }
                failedAttempts = 0
                unanswered = nil
            } catch ServiceError.installationEnded(let reason) where installation != nil {
                return await endInstallation(ServiceError.installationEnded(reason).description)
            } catch ServiceError.otherBuild(let daemon) {
                guard await serveOtherBuild(daemon) else { return }
                rejoinRequested = true
                failedAttempts = 0
            } catch {
                rejoinRequested = true
                let delay = delay(afterFailedAttempts: failedAttempts)
                failedAttempts += 1
                guard installation != nil else {
                    try? await Task.sleep(for: delay)
                    continue
                }
                let since = unanswered ?? SuspendingClock.now
                unanswered = since
                let deadline = since + timing.installRejoinLimit
                try? await Task.sleep(until: min(SuspendingClock.now + delay, deadline), clock: .suspending)
                if SuspendingClock.now >= deadline {
                    let limit = timing.installRejoinLimit.spoken
                    return await endInstallation("No osmatesd took the installation back within \(limit).")
                }
            }
        }
    }

    // The run keeps the policy it applied and the discs in its drives: osmatesd's answer can predate a change the
    // worker took while it came, and osmatesd takes the drives from the worker (ADR-0086 decision 13, ADR-0152).
    private func takeRenewed(_ renewed: MachineAssignment) {
        var renewed = renewed
        renewed.spec.egress = assignment?.spec.egress
        renewed.spec.discDrives = assignment?.spec.discDrives
        assignment = renewed
    }

    // An installation from its check-in until its run ends, a macOS installation under way, or a machine from its
    // check-in until it stops, also before it starts: a daemon that restarts meanwhile would not know it (ADR-0010).
    var isAlive: Bool {
        if installation != nil { return !runEnded }
        guard installerEnd == nil else { return true }
        return !runEnded && !state.isFinal
    }

    func endInstallation(_ reason: String) async {
        isDetached = true
        log(reason)
        await turnOff(because: reason)
    }

    // At once, without the guest: a machine not started yet never starts, and a macOS installation ends. A forced stop
    // under way, as a restart loop's or the worker's termination, keeps its own reason.
    private func turnOff(because reason: String) async {
        if installerEnd != nil {
            return endInstaller(.ended(reason))
        }
        guard !isPoweredOff else { return }
        isPoweredOff = true
        guard !isForcingStop else { return }
        forcedOff = reason
        await forceStop()
    }

    // Another process's lock on the bundle ends the run before the machine is built: a machine never runs in two
    // workers (ADR-0063, ADR-0093 point 14).
    private func holdBundle(_ lock: URL) async -> Bool {
        guard let bundleLock, bundleLease == nil else { return true }
        let name = assignment?.spec.name ?? id.description
        let holder = WorkerLock(pid: worker, build: build?.description, machine: id, name: name)
        do {
            bundleLease = try await bundleLock.acquire(at: lock, holder: holder)
            return true
        } catch BundleLockError.unsupported {
            log("The volume of \(lock.path) has no advisory locks; the machine runs without its lock.")
            return true
        } catch BundleLockError.held(let holder) {
            let process = holder.map { " (process \($0.pid)\($0.build.map { ", OSMates \($0)" } ?? ""))" } ?? ""
            let files = installation == nil ? "bundle" : "staged files"
            await report(.failed, detail: "Another worker\(process) holds \(name)'s \(files).")
            return false
        } catch {
            await report(.failed, detail: String(describing: error))
            return false
        }
    }

    public static let snapshotWait = Duration.seconds(120)
    public static let shutDownGrace = Duration.seconds(30)
    static let runLoopWait = Duration.seconds(5)
    // A shutdown that waits for a snapshot, then gives the guest its grace, then waits for the run loop.
    public static let longestShutDown = snapshotWait + shutDownGrace + runLoopWait

    // The worker exits once this returns, so it waits for the run loop to report the final state, up to
    // `runLoopWait` after the machine was let go. A machine not made yet never starts, and a macOS installation ends,
    // as at osmatesd's stop (ADR-0091).
    public func shutDown(timeout: Duration = shutDownGrace) async {
        guard machine != nil else {
            await turnOff(because: Self.shutDownBeforeStart)
            return await waitForRunEnd()
        }
        if shutdown == nil {
            shutdown = Task { await stopMachine(timeout: timeout) }
        }
        await shutdown?.value
    }

    // Once a shutdown starts or Force Stop turns the machine off, the runner reports only stopping and final states.
    var isShuttingDown: Bool { shutdown != nil || isForcingStop }

    // A machine that cannot be asked yet, or not for a moment, as while it starts, restores or takes a snapshot, is
    // asked once it can be. The person's pause ends first, also one in flight, so that the guest is asked (ADR-0048).
    // A guest held at a failed write answers neither the agent nor the power button, so it is turned off at once, also
    // when the hold comes during the shutdown (ADR-0046, ADR-0049), unless Windows works on its shutdown (ADR-0060).
    // A guest held for room, at the stop or during it, is resumed once on the room it kept and asked; a hold that comes
    // back after that cuts it (ADR-0073).
    // A snapshot under way holds the guest, which gets its whole grace once the snapshot ends (ADR-0053).
    // A suspend under way ends the machine suspended, which the stop then waits for (ADR-0064).
    // A hold for the Mac's sleep, at the stop or during it, is waited through: the guest is asked once the Mac is awake,
    // and the grace leaves the hold out (ADR-0109).
    private func stopMachine(timeout: Duration) async {
        if await suspendEnded() { return }
        guard let machine else { return }
        let started = SuspendingClock.now
        let since = Date.now
        monitor?.cancel()
        let shownWork = shutdownWait.map { WindowsScreen.UpdateWork(percent: $0.percent) }
        shutDownRequest?.cancel()
        shutDownRequest = nil
        unansweredNotice?.cancel()
        unansweredNotice = nil
        shutdownWait = nil
        let snapshotEnded = await waitForSnapshot()
        var deadline = SuspendingClock.now + (snapshotEnded ? timeout : .zero)
        var isHeldPastTheGrace = false
        if pauseReason == .person || isPausing {
            isHeldPastTheGrace = await !liftPersonsPause(before: deadline)
        }
        // The room the machine kept is for this: the guest shuts down on it, unless it is used up first (ADR-0073).
        var hasLiftedRoom = false
        if case .volumeLow = pauseReason, !isHeldPastTheGrace {
            hasLiftedRoom = true
            await liftRoomHold(within: deadline - SuspendingClock.now)
        }
        var grace = Grace(
            timeout: timeout, ends: deadline, snapshotEnded: snapshotEnded, isHeldPastTheGrace: isHeldPastTheGrace)
        let reason: String?
        if isWindowsOnEngine {
            reason = await stopWindows(machine, grace, started: started, since: since, shown: shownWork)
        } else {
            if let pauseReason, pauseReason != .hostAsleep, !isHeldPastTheGrace {
                await report(.stopping, detail: "Turning the paused machine off.")
            }
            var asked = false
            var sleepHeldSince: SuspendingClock.Instant?
            while !hasLetGo, !isForcingStop {
                if pauseReason == .hostAsleep {
                    sleepHeldSince = sleepHeldSince ?? .now
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                if let since = sleepHeldSince {
                    deadline = deadline + (SuspendingClock.now - since)
                    sleepHeldSince = nil
                }
                guard SuspendingClock.now < deadline else { break }
                if let pauseReason {
                    guard case .volumeLow = pauseReason, !hasLiftedRoom else { break }
                    hasLiftedRoom = true
                    await liftRoomHold(within: deadline - SuspendingClock.now)
                    if self.pauseReason != nil { break }
                } else if !asked, await machine.canRequestStop {
                    // A pause that ends the wait for the agent's yes leaves the guest to be asked again.
                    asked = await askToShutDown(machine) != .interrupted || pauseReason == nil
                } else {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            grace.hasRunOut = asked && SuspendingClock.now >= deadline
            reason = hasLetGo || isForcingStop ? nil : cutReason(asked: asked, grace)
        }
        if let reason, !hasLetGo, !isForcingStop {
            shutdownWait = nil
            forcedOff = reason
            log(reason)
            try? await machine.stop()
        }
        let ended = ContinuousClock.now + Self.runLoopWait
        while !runEnded, ContinuousClock.now < ended {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if !hasLetGo {
            await report(forcedState, detail: forcedOff)
        }
    }

    // The guest's grace in a stop, and what decides how a machine still running at its end is turned off. The Mac's
    // sleep does not count toward it.
    struct Grace {
        var timeout: Duration
        var ends: SuspendingClock.Instant
        var snapshotEnded: Bool
        var isHeldPastTheGrace: Bool
        // The guest was asked and the grace ended. The lift for room ends with it and holds the machine again, so a
        // hold by then is the grace's end, not the volume's.
        var hasRunOut = false
    }

    // Why a machine still running after the grace, or held by the host, is turned off (ADR-0049).
    func cutReason(asked: Bool, _ grace: Grace) -> String {
        if let pauseReason, !grace.isHeldPastTheGrace, !grace.hasRunOut {
            "The machine was paused, so it was turned off as by a power cut: \(pauseReason.cause)."
        } else if asked {
            "The guest did not shut down within \(grace.timeout.spoken), so the machine was turned off as by a "
                + "power cut."
        } else {
            "The machine was still starting, restoring or taking a snapshot after "
                + "\((grace.snapshotEnded ? grace.timeout : timing.snapshotWait).spoken), so it was turned off as by a "
                + "power cut."
        }
    }

    // The run loop has reported the machine's final state, or is reporting it.
    var hasLetGo: Bool { runEnded || state.isFinal }

    // False when a snapshot still holds the machine after `snapshotWait`.
    private func waitForSnapshot() async -> Bool {
        let deadline = ContinuousClock.now + timing.snapshotWait
        while isTakingSnapshot {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    // A machine that cannot lift it stays paused, and the stop turns it off.
    private func liftRoomHold(within limit: Duration) async {
        guard let machine, limit > .zero else { return }
        do {
            try await machine.resumeForShutdown(within: limit)
            await leavePause()
        } catch {
            log("The machine paused for room stays paused for its stop: \(error)")
        }
    }

    // A pause in flight holds the lifecycle turn, and so does a snapshot, which can hold it past the grace: false then,
    // and the machine stays paused.
    private func liftPersonsPause(before deadline: SuspendingClock.Instant) async -> Bool {
        let (turns, turn) = AsyncStream.makeStream(of: Bool.self)
        Task {
            let isInTime = await withLifecycleTurn {
                guard SuspendingClock.now < deadline else { return false }
                if !hasLetGo, pauseReason == .person {
                    try? await liftPersonsPause(endingSleepHold: false)
                }
                return true
            }
            turn.yield(isInTime)
        }
        let grace = Task {
            try await Task.sleep(until: deadline, clock: .suspending)
            turn.yield(false)
        }
        defer { grace.cancel() }
        for await isInTime in turns {
            return isInTime
        }
        return false
    }

    enum ShutdownAsk {
        case accepted
        case pressed
        // Paused, or stopped while the agent was asked.
        case interrupted
    }

    static let askingTheAgent = "Asking the guest agent to shut the guest down."

    // The agent of the app's build first, and the power button when none is ready or it does not say yes in time.
    // After its yes nothing more is sent, and a pause meanwhile ends the wait.
    func askToShutDown(_ machine: any RunningMachine) async -> ShutdownAsk {
        var press = "Pressing the power button."
        // Windows' update screen shows how far its shutdown is, which a display the power plan turned off hides.
        if isWindowsOnEngine {
            await wakeDisplay(machine)
        }
        if let agent = readyAgent() {
            await report(.stopping, detail: Self.askingTheAgent)
            switch await askToPowerOff(agent) {
            case .accepted:
                return .accepted
            case .paused:
                return .interrupted
            case .declined:
                break
            case .failed(let reason):
                // The guest closes the agent's connection as it powers off, before the run loop hears of the stop.
                guard await machine.isRunning else { return .interrupted }
                press =
                    "Pressing the power button; the guest agent could not shut the guest down: "
                    + GuestText.printable(reason)
            }
        }
        await report(.stopping, detail: press)
        try? await machine.requestStop()
        return .pressed
    }

    enum PowerOffAnswer: Sendable {
        case accepted
        // A Linux agent without systemd leaves the shutdown to the power button (-32007).
        case declined
        case failed(String)
        case paused
    }

    // Windows' zone is read first, within the same wait, so that its clock keeps the zone it shuts down in (ADR-0065).
    // A read that does not answer within it leaves power/off unsent.
    func askToPowerOff(_ agent: any GuestAgent) async -> PowerOffAnswer {
        let timeout = timing.heartbeatTimeout
        return await withTaskGroup(of: PowerOffAnswer.self) { group in
            group.addTask {
                do {
                    try await Self.withTimeout(timeout) {
                        await self.keepClock(with: agent, timeout: nil)
                        try Task.checkCancellation()
                        try await agent.powerOff()
                    }
                    return .accepted
                } catch ServiceError.guestFeatureUnavailable {
                    return .declined
                } catch ServiceError.guestRequestFailed(let reason), ServiceError.guestAgentUnavailable(let reason),
                    ServiceError.guestAgentBusy(let reason)
                {
                    return .failed(reason)
                } catch {
                    return .failed(String(describing: error))
                }
            }
            group.addTask {
                await self.waitForPause()
                return .paused
            }
            defer { group.cancelAll() }
            return await group.next() ?? .paused
        }
    }

    private func waitForPause() async {
        while pauseReason == nil, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private var reportedProgress = -1

    enum InstallerOutcome: Sendable {
        case finished(Result<Void, any Error>)
        case ended(String)
    }

    // The installer's task is left to the process's exit: Virtualization raises on a cancel before it starts.
    private func install(_ spec: VirtualMachineSpec) async {
        guard !isPoweredOff else { return await report(.failed, detail: forcedOff) }
        let (fractions, reporter) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(100))
        let reporting = Task {
            for await fraction in fractions {
                await self.reportInstallation(fraction)
            }
        }
        let engine = engine
        let outcome = await withCheckedContinuation { ended in
            installerEnd = ended
            Task {
                let result = await Result { try await engine.installMacOS(for: spec) { reporter.yield($0) } }
                self.endInstaller(.finished(result))
            }
        }
        reporter.finish()
        await reporting.value
        switch outcome {
        case .finished(.success): await report(.stopped, detail: "macOS is installed.")
        case .finished(.failure(let error)):
            await report(.failed, detail: String(describing: error), startFailure: error as? StartFailure)
        case .ended(let reason): await report(.failed, detail: reason)
        }
    }

    private func endInstaller(_ outcome: InstallerOutcome) {
        installerEnd?.resume(returning: outcome)
        installerEnd = nil
    }

    private func reportInstallation(_ fraction: Double) async {
        let percent = Int(fraction * 100)
        guard percent > reportedProgress, state == .starting, !isDetached else { return }
        reportedProgress = percent
        try? await coordinator.reportProgress(Double(percent) / 100, for: id)
    }

    func report(
        _ state: VirtualMachineState, detail: String? = nil, startFailure: StartFailure? = nil,
        endsWorker: Bool = false, restoreFailure: String? = nil, suspension: Suspension? = nil
    ) async {
        // A lost network's, a rejoin's or a pause's report would show a machine that is stopping as running or paused
        // again.
        defer { wakePauseReportWaiters() }
        if !state.isFinal, self.state.isFinal || (isShuttingDown && state != .stopping) {
            keepMacAwake()
            return
        }
        self.state = state
        keepMacAwake()
        let pauseReason = state == .paused ? pauseReason : nil
        let wait = state == .stopping ? shutdownWait : nil
        let isShutDownRequested = state == .running && shutDownRequest != nil
        let shownWait = wait ?? (isShutDownRequested ? shutdownWait : nil)
        publish { report in
            report.state = state
            report.detail = detail
            report.pauseReason = pauseReason
            report.isShutDownRequested = isShutDownRequested
            report.shutdownWait = shownWait
            report.isShutDownUnanswered = state == .running && unansweredNotice != nil
            report.startFailure = startFailure
        }
        // osmatesd hears of the stop with the videos' files whole, and without a read of the machine that ended.
        if state.isFinal {
            stopMemoryWatch()
            await endVideos(.machineStopped)
        }
        guard !isDetached else { return }
        // The machine keeps running when the supervisor is unreachable; rejoin() reports the state later.
        do {
            try await coordinator.report(
                WorkerReport(
                    state, detail: detail, pauseReason: pauseReason, shutdownWait: wait, startFailure: startFailure,
                    worker: worker, endsWorker: endsWorker, restoreFailure: restoreFailure, suspension: suspension,
                    frameworkSound: builtSound),
                for: id)
        } catch {
            // Without it osmatesd reads the worker's exit as one without a final state.
            if state.isFinal { log("osmatesd did not take the machine's \(state.rawValue) state: \(error)") }
        }
    }

    // MARK: - The machine's window (ADR-0048)

    // The newest report at once, then each change, until the machine has stopped.
    public func reports() -> AsyncStream<MachineReport> {
        let (stream, continuation) = AsyncStream<MachineReport>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let listener = UUID()
        reportListeners[listener] = continuation
        continuation.onTermination = { _ in Task { await self.forgetReportListener(listener) } }
        continuation.yield(currentReport)
        return stream
    }

    private func forgetReportListener(_ listener: UUID) {
        reportListeners[listener] = nil
    }

    func publish(_ change: (inout MachineReport) -> Void) {
        var report = currentReport
        change(&report)
        guard report != currentReport else { return }
        currentReport = report
        for listener in reportListeners.values {
            listener.yield(report)
        }
    }

    private func finishReports() {
        clipboardReports?.cancel()
        for listener in reportListeners.values {
            listener.finish()
        }
        reportListeners = [:]
    }

    func follow(_ sync: ClipboardSync) {
        clipboardReports?.cancel()
        clipboardReports = Task { [weak self] in
            for await status in await sync.updates() {
                await self?.publish { $0.clipboard = status }
            }
        }
    }

    static let shutDownRequested = "The guest was asked to shut down."
    static let shutDownUnanswered =
        "The guest did not shut down when it was asked; Force Stop turns the machine off at once."

    // The window's Shut Down: the guest is asked, and may decline, as for unsaved work; the machine runs on, and says
    // so for a while, and then that the guest did not shut down. A person's pause and a hold for the Mac's sleep end
    // first, since only a full wake shows the window (ADR-0109), and a hold for room is lifted while the notice shows
    // (ADR-0073); a hold of a guest that cannot answer refuses it, and Force Stop is left.
    public func requestShutDown() async throws {
        guard let machine, await machine.isRunning, !isShuttingDown else { throw ServiceError.workerNotReady(id) }
        if let pauseReason, !pauseReason.letsTheGuestShutDown {
            throw ServiceError.machinePaused(id, pauseReason.description, reason: pauseReason)
        }
        if pauseReason == .person || pauseReason == .hostAsleep {
            try await resume()
        } else if let pauseReason, case .volumeLow = pauseReason {
            let shown = timing.shutDownRequestShown
            do {
                try await withLifecycleTurn { try await machine.resumeForShutdown(within: shown) }
            } catch {
                throw ServiceError.machinePaused(id, pauseReason.description, reason: pauseReason)
            }
            await leavePause()
        }
        isShutDownAsked = true
        shutDownPresses += 1
        defer { shutDownPresses -= 1 }
        do {
            try await withRunningMachine { try await pressPowerButton($0) }
        } catch {
            if shutDownPresses == 1, shutDownRequest == nil {
                isShutDownAsked = false
            }
            throw error
        }
        guard await machine.isRunning, !isShuttingDown else { return }
        shutDownRequest?.cancel()
        unansweredNotice?.cancel()
        unansweredNotice = nil
        shutDownRequest = Task { [weak self] in await self?.followShutDownRequest() }
        if pauseReason == nil {
            await report(.running, detail: Self.shutDownRequested)
        }
    }

    func endShutDownRequest() async {
        shutDownRequest = nil
        if shutDownPresses == 0 {
            isShutDownAsked = false
        }
        shutdownWait = nil
        guard state == .running, let machine, await machine.isRunning, !isShuttingDown else { return }
        let shown = timing.shutDownRequestShown
        unansweredNotice = Task { [weak self] in
            try? await Task.sleep(for: shown)
            guard !Task.isCancelled else { return }
            await self?.endUnansweredNotice()
        }
        log(Self.shutDownUnanswered)
        await report(.running, detail: Self.shutDownUnanswered)
    }

    private func endUnansweredNotice() async {
        unansweredNotice = nil
        guard state == .running, shutDownRequest == nil else { return }
        await report(.running)
    }

    // The window's Force Stop and osmatesd's power-off, as from a power cut. Virtualization's machine refuses a stop
    // while it starts, which then counts as none: once started, a machine osmatesd turned off is stopped again.
    public func forceStop() async {
        guard let machine, await machine.isRunning else { return }
        isForcingStop = true
        shutDownRequest?.cancel()
        unansweredNotice?.cancel()
        shutdownWait = nil
        await report(.stopping)
        do {
            try await machine.stop()
        } catch {
            // A stop that failed but ended the machine still stopped it.
            isForcingStop = await !machine.isRunning
        }
    }

    static let poweredOff = "osmatesd turned the machine off."
    static let stoppedBeforeStart = "osmatesd stopped the machine before it started."
    static let shutDownBeforeStart = "The machine was shut down before it started."

    // osmatesd's stop: the guest is asked to shut down and the worker ends with the machine; returns once the stop
    // began. A suspend under way ends the machine suspended (ADR-0064).
    public func stop() async {
        endsWorker = true
        guard machine != nil else { return await turnOff(because: Self.stoppedBeforeStart) }
        if shutdown == nil {
            shutdown = Task { await stopMachine(timeout: Self.shutDownGrace) }
        }
    }

    // osmatesd's forced stop and a creation's end, also while a stop waits for Windows: the worker ends with the
    // machine (ADR-0060, ADR-0063). osmatesd refuses a forced stop of a macOS installation, which only a creation's end
    // turns off.
    public func powerOff() async {
        endsWorker = true
        await turnOff(because: Self.poweredOff)
    }

    static let terminated = "The machine was turned off as by a power cut: its worker was terminated."
    // How long the worker's SIGTERM handler waits for `terminate()` before it exits anyway.
    public static let longestTermination = runLoopWait + .seconds(5)

    // The worker was terminated, as by Force Quit, whose SIGTERM would end the vCPUs with the process: the machine
    // stops as a forced stop does, so that its disks are written, and osmatesd hears why (ADR-0060).
    public func terminate() async {
        endsWorker = true
        guard let machine, await machine.isRunning, !hasLetGo else { return }
        if !isForcingStop {
            isForcingStop = true
            forcedState = .stopped
            forcedOff = Self.terminated
            shutdownWait = nil
            isTerminating = true
            log(Self.terminated)
            try? await machine.stop()
        }
        let ended = ContinuousClock.now + Self.runLoopWait
        while !runEnded, ContinuousClock.now < ended {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // A size the window asks for: nil when a later request replaced it or nothing changes. While the guest is held it
    // waits for the guest.
    public func windowAsksForDisplay(_ request: DisplaySpec) async -> DisplayResizeResult? {
        guard let resizing else { return nil }
        guard !isGuestHeld else {
            heldWindowRequest = request
            return nil
        }
        return await resizing.windowAsks(request)
    }

    // The detail is OSMates' words: the kernel's are the guest's, which the event and the console log keep (ADR-0102).
    static let panicked =
        "The guest's kernel panicked; its event and the console log hold the kernel's message. OSMates turned the "
        + "machine off."

    // A panic's end is printed only by a kernel that stays down: the machine is turned off as failed, also during a
    // stop, as a restart loop is (ADR-0060). Oopses and disk errors are events; the machine runs on (ADR-0073).
    private func note(_ fault: GuestKernelFault) async {
        guard !hasLetGo, !isForcingStop else { return }
        switch fault.kind {
        case .panic:
            hasPanicked = true
            log("The guest's kernel panicked: \(fault.message)")
            await record(.guestKernelFault(fault))
        case .panicHalted:
            log("The guest's kernel halted after its panic: \(fault.message)")
            await turnOffAsFailed(Self.panicked)
        case .oops, .storage:
            await record(.guestKernelFault(fault))
        }
    }

    // At once, also during a stop; the run loop reports `failed` with the detail.
    func turnOffAsFailed(_ detail: String) async {
        guard let machine else { return }
        isForcingStop = true
        forcedState = .failed
        shutdownWait = nil
        forcedOff = detail
        log(detail)
        shutDownRequest?.cancel()
        try? await machine.stop()
    }

    func record(_ event: VirtualMachineEvent.Kind) async {
        guard !isDetached else { return }
        try? await coordinator.record(event, for: id)
    }

    // The installation keeps the step, so that a rejoin tells a restarted osmatesd how far the set-up is (ADR-0080).
    func reportSetUpStep(_ step: CreationStep) async {
        installation?.setUpStep = step
        guard !isDetached else { return }
        try? await coordinator.reportStep(step, worker: worker, for: id)
    }

    // Off the event loop, so that a pause while the agent answers is reported at once.
    func startClockStep() {
        guard needsClock, pauseReason == nil, clockStep == nil else { return }
        guard case .ready(let agent, _) = agent, agent.isConnected else { return startConnectStep() }
        clockStep = Task {
            let answered = await setClock(with: agent)
            await readBackClock(with: agent)
            clockStep = nil
            if answered { startClockStep() }
        }
    }

    // True when the agent answered. Each set is read back once the agent is announced (ADR-0078).
    private func setClock(with agent: any GuestAgent) async -> Bool {
        let lapses = clockLapses
        do {
            try await agent.setClock(to: .now)
        } catch {
            readiness.clockSet = .failed(String(describing: error))
            return false
        }
        if lapses == clockLapses { needsClock = false }
        readiness.clockSet = .succeeded
        return true
    }

    func clockFellBehind() {
        clockLapses += 1
        needsClock = true
    }

    // Windows on the engine never writes its clock, so the host keeps its zone's offset (ADR-0065). Without a timeout of
    // its own the read lasts as long as the caller's wait, which cancels it.
    private func keepClock(with agent: any GuestAgent, timeout: Duration?) async {
        guard isWindowsOnEngine else { return }
        let read = { @Sendable in try await agent.sessionState() }
        let answer =
            if let timeout { try? await Self.withTimeout(timeout, read) } else { try? await read() }
        guard let session = answer else { return }
        await keepClock(in: session)
    }

    private func keepClock(in session: GuestSessionState) async {
        guard isWindowsOnEngine, let reported = session.utcOffset, let machine else { return }
        let isChange = reported != reportedZoneOffset
        reportedZoneOffset = reported
        guard let offset = RealTimeClockOffset(zoneOffset: reported) else {
            if isChange {
                log(
                    "The guest agent reports Windows \(reported) s from UTC, beyond any zone; the clock keeps its time."
                )
            }
            return
        }
        // The clock ignores the offset it already counts, and loading every read puts right two loads that crossed.
        do {
            try await machine.setRealTimeClock(offset)
        } catch {
            if isChange {
                log("The machine's clock cannot keep Windows' zone: \(error)")
            }
            return
        }
        if isChange {
            log("The machine's clock keeps Windows' local time, \(reported) s from UTC.")
        }
    }

    // Paused, or held for a snapshot: neither its display driver nor its agent answers (ADR-0053).
    var isGuestHeld: Bool { pauseReason != nil || isTakingSnapshot || isSuspending }

    var heldTime: Duration { quiet.held(at: guestNow) }

    // What the display did while the guest was held is taken up now that it runs again.
    func takeUpHeldDisplay() async {
        guard !isGuestHeld else { return }
        if let shown = heldShownDisplay {
            heldShownDisplay = nil
            await displayShows(shown)
        }
        if let asked = heldWindowRequest {
            heldWindowRequest = nil
            _ = await resizing?.windowAsks(asked)
        }
    }

    // What waits for the guest to answer, or for its screen, fails at once while it is held.
    func refuseWhilePaused() throws {
        if let pauseReason { throw ServiceError.machinePaused(id, pauseReason.description, reason: pauseReason) }
    }

    private func delay(afterFailedAttempts attempts: Int) -> Duration {
        retryDelays.isEmpty ? .zero : retryDelays[min(attempts, retryDelays.count - 1)]
    }

    // MARK: - Display (ADR-0044)

    // A size the display shows that the machine's rule takes is the machine's from now on, when it is the one asked for
    // or the guest's own while a user is signed in and no change works or waits: the firmware's console and Windows'
    // login screen show sizes of their own, before the agent answers or after, and so does Windows while a session
    // starts. Once the agent answers, a size outside the rule is a fault. The scale is the one the machine changes to,
    // as a change that lowers it shows its size first; a Mac display keeps the density it shows (ADR-0048).
    private func displayShows(_ display: DisplaySpec) async {
        guard let spec = assignment?.spec, let resizing else { return }
        let (width, height) = (display.width, display.height)
        let target = await resizing.target
        let shown = DisplaySpec(
            width: width, height: height, scale: target.scale,
            pixelsPerInch: display.pixelsPerInch ?? target.pixelsPerInch)
        guard target.sameSize(as: shown) || readyAgent() != nil else {
            log("The guest shows \(width) x \(height) before its agent answers; the machine keeps its display.")
            return
        }
        do {
            try shown.validate(engine: spec.boot.engine, system: spec.guestSystem)
        } catch {
            log("The guest shows a display the machine does not take: \(error)")
            return
        }
        if !target.sameSize(as: shown), await !userAtScreen() {
            log("The guest shows \(width) x \(height) while nobody is signed in; the machine keeps its display.")
            return
        }
        guard await resizing.guestShows(shown) else {
            log(
                "The guest shows \(width) x \(height) while the display changes to \(target.width) x \(target.height); "
                    + "the machine keeps its display.")
            return
        }
        guard recordedDisplay != shown else { return }
        recordedDisplay = shown
        assignment?.spec.display = shown
        await record(.displayChanged(shown))
    }

    // The guest shows what its saved state showed, at the saved scale, whether its agent answers yet or not: the
    // machine's display follows it (ADR-0064).
    private func displayRestored(_ display: DisplaySpec) async {
        guard let spec = assignment?.spec, let resizing else { return }
        do {
            try display.validate(engine: spec.boot.engine, system: spec.guestSystem)
        } catch {
            log("The restored guest shows a display the machine does not take: \(error)")
            return
        }
        await resizing.restored(display)
        guard recordedDisplay != display else { return }
        recordedDisplay = display
        assignment?.spec.display = display
        await record(.displayChanged(display))
    }

    private func follow(_ event: VirtualMachineEvent.Kind) async {
        if case .signedIn = event {
            await resizing?.userSignedIn()
            startPartitionGrowth()
        }
        switch event {
        case .loginScreen, .signedIn: checkGPUDrew()
        default: break
        }
    }

    // Unknown when the agent does not answer in time, which counts as nobody.
    private func userAtScreen() async -> Bool {
        guard let agent = readyAgent(),
            let session = try? await Self.withTimeout(timing.heartbeatTimeout, { try await agent.sessionState() })
        else { return false }
        return session.user != nil && !session.showsLoginScreen
    }

    func readyAgent() -> (any GuestAgent)? {
        guard case .ready(let agent, _) = agent, agent.isConnected else { return nil }
        return agent
    }

    // MARK: - Guest agent (ADR-0040)

    private enum AgentState {
        case unavailable(problem: HostText?)
        case updating(from: GuestAgentIdentity, to: GuestAgentPackage, since: SuspendingClock.Instant)
        // The agent of the app's build answers the driver pass only, until it ends (ADR-0114).
        case installingDrivers(any GuestAgent, GuestAgentIdentity, since: SuspendingClock.Instant)
        case ready(any GuestAgent, GuestAgentIdentity)
        case refused(Refusal)
    }

    // A program started through this worker: what it runs, the connection its start went on and when, its PID once
    // the agent answered, why the agent no longer holds it, and when a follower last asked about it.
    private struct StartedProcess {
        var request: GuestProcessRequest
        var connection: Int
        var at: Date
        var pid: UInt32?
        var lost: String?
        var askedAt: SuspendingClock.Instant
    }

    // An agent that serves no requests: another build the update could not replace, or one that breaks the rules.
    private struct Refusal {
        var identity: GuestAgentIdentity?
        var problem: HostText
        var failedUpdate: String?
        // Kept open and idle while that agent runs, so that it is looked at again only once it has gone, not on every
        // heartbeat.
        var connection: (any GuestAgentUpdater)?
    }

    private struct UpdatePair: Hashable {
        var from: GuestAgentBuild
        var to: GuestAgentBuild
    }

    private struct AgentFault: Error {
        var problem: HostText

        init(_ problem: HostText) {
            self.problem = problem
        }
    }

    private struct FailedUpdate {
        var reason: String
        // False when the wait ran out: a later reason is still reported, and an agent naming none is tried again.
        var isTheAgents: Bool
    }

    // A connection to a port nobody listens on yet fails at once, so a booting guest's agent is asked often.
    static let guestAgentRetryInterval = Duration.milliseconds(100)

    // The time the guest ran since `start`: the Mac's sleep and the host's holds stand it still (ADR-0071, ADR-0109).
    func guestTime(since start: SuspendingClock.Instant) -> Duration {
        quiet.span(from: start, to: guestNow)
    }

    var guestNow: SuspendingClock.Instant { timing.guestClock() }

    // Waits for an agent of the app's build, `wait` of the guest's time. A guest request also waits for an update in
    // progress. The person's pause, the Mac's sleep and a snapshot stand the wait still; the host's other holds end it
    // with their reason (ADR-0073 point 2), and enterPause wakes it for them.
    func withGuestAgent<Result: Sendable>(
        waiting wait: Duration? = nil, throughUpdates: Bool = false,
        _ body: (any GuestAgent) async throws -> Result
    ) async throws -> Result {
        guard let machine else { throw ServiceError.workerNotReady(id) }
        try refuseWithoutGuestAgent()
        let wait = wait ?? timing.guestAgentWait
        let started = guestNow
        let steps = finishedConnectSteps
        while true {
            guard await machine.isRunning else { throw ServiceError.workerNotReady(id) }
            var left = wait - guestTime(since: started)
            let problem: String
            switch agent {
            case .ready(let agent, _) where agent.isConnected:
                return try await body(agent)
            case .refused(let refusal):
                if refusal.connection?.isConnected == true || finishedConnectSteps > steps {
                    throw ServiceError.guestAgentUnavailable(refusal.problem.description)
                }
                startConnectStep()
                problem = refusal.problem.description
            case .updating(let from, let to, let since):
                if throughUpdates {
                    left = max(left, timing.agentUpdateWait - guestTime(since: since))
                }
                problem = "The guest agent is being updated from \(from) to \(to); try again in a moment."
            case .installingDrivers(_, _, let since):
                if throughUpdates {
                    left = max(left, timing.driverPassLimit - guestTime(since: since))
                }
                problem = "\(installingDriversText); try again in a moment."
            case .unavailable(let reason):
                startConnectStep()
                problem =
                    "Nothing answered in the guest within \(wait.spoken). \(ServiceError.whereTheAgentComesFrom)"
                    + (reason.map { " (\($0.description))" } ?? "")
            case .ready:
                startConnectStep()
                problem = "The connection to the guest agent closed, and it has not answered again."
            }
            if let pauseReason, pauseReason.refusesWaitsForTheGuest {
                throw ServiceError.machinePaused(id, pauseReason.description, reason: pauseReason)
            }
            guard left > .zero else {
                throw ServiceError.guestAgentUnavailable("\(problem) \(silence())")
            }
            await waitForAgentChange(within: left)
            try Task.checkCancellation()
        }
    }

    // One step at a time connects, updates an agent of another build and hands out the connection (ADR-0040).
    func startConnectStep() {
        guard connectStep == nil, let machine, hasGuestAgent else { return }
        connectStep = Task { await runConnectStep(on: machine) }
    }

    // A guest whose system has no build of the agent is never asked (ADR-0207).
    var hasGuestAgent: Bool {
        assignment?.spec.guestSystem?.hasGuestAgent ?? true
    }

    func refuseWithoutGuestAgent() throws {
        guard hasGuestAgent else { throw ServiceError.guestAgentUnavailable(GuestOperatingSystem.noGuestAgentReason) }
    }

    private func runConnectStep(on machine: any RunningMachine) async {
        defer {
            connectStep = nil
            finishedConnectSteps += 1
            agentChanged()
        }
        while !Task.isCancelled, await machine.isRunning {
            guard let connection = await connect(to: machine) else { return }
            if await adopt(connection, on: machine) { return }
        }
    }

    // Nil once the machine has stopped or the step was cancelled, or once `limit` of the guest's time from `since`
    // passed; until then it tries again.
    private func connect(
        to machine: any RunningMachine, within limit: (since: SuspendingClock.Instant, wait: Duration)? = nil
    ) async -> GuestAgentConnection? {
        while !Task.isCancelled, await machine.isRunning {
            do {
                return try await machine.connectGuestAgent()
            } catch {
                quiet.problem = String(describing: error)
                if case .unavailable = agent {
                    setAgent(.unavailable(problem: ServiceError.text(of: error)))
                }
            }
            if let limit, guestTime(since: limit.since) + Self.guestAgentRetryInterval >= limit.wait { return nil }
            try? await timing.agentRetryClock.sleep(for: Self.guestAgentRetryInterval)
        }
        return nil
    }

    // Hands out an agent of the app's build, updates one of another, or refuses it. False to connect again.
    private func adopt(_ connection: GuestAgentConnection, on machine: any RunningMachine) async -> Bool {
        restarts.agentAnswered()
        agentAnsweredInRun = true
        guard let identity = connection.identity else {
            let problem: HostText =
                "The guest agent does not say which build it is; agents from before ADR-0040 have to be installed "
                + "again by hand."
            setAgent(.refused(Refusal(identity: nil, problem: problem, connection: connection.updater)))
            return true
        }
        let package: GuestAgentPackage
        switch packageToInstall(for: identity) {
        case .success(let found):
            package = found
        case .failure(let fault):
            setAgent(.refused(Refusal(identity: identity, problem: fault.problem, connection: connection.updater)))
            return true
        }
        if identity.build == package.agentBuild {
            return await handOut(connection, identity)
        }
        let pair = UpdatePair(from: identity.build, to: package.agentBuild)
        let named = Self.failure(named: identity, updatingTo: package)
        if let failure = failedUpdates[pair], failure.isTheAgents || named != nil {
            if !failure.isTheAgents, let named {
                failedUpdates[pair] = FailedUpdate(reason: named, isTheAgents: true)
                await record(.agentUpdateFailed(reason: named))
            }
            setAgent(.refused(refusal(of: identity, updatingTo: package, connection: connection.updater)))
            return true
        }
        return await update(connection, identity, to: package, on: machine)
    }

    // The package that replaces this agent, or why the agent cannot be used at all.
    private func packageToInstall(for identity: GuestAgentIdentity) -> Result<GuestAgentPackage, AgentFault> {
        let system = assignment?.spec.guestSystem ?? identity.system
        guard identity.system == system else {
            return .failure(
                AgentFault(
                    "The guest agent says it runs in \(host: identity.system.rawValue), but the machine runs "
                        + "\(host: system.rawValue)."))
        }
        let packages: [GuestAgentPackage]
        switch guestAgents {
        case .success(let all): packages = all
        case .failure(.guestAgentUnavailable(let reason)): return .failure(AgentFault(HostText(host: reason)))
        case .failure(let error): return .failure(AgentFault(error.text))
        }
        guard let package = packages.first(where: { $0.system == system }) else {
            return .failure(AgentFault("The app has no guest agent for \(host: system.rawValue)."))
        }
        guard identity.architecture == package.architecture else {
            return .failure(
                AgentFault(
                    "The guest agent runs on \(guest: identity.architecture), but the app's runs on "
                        + "\(host: package.architecture)."))
        }
        return .success(package)
    }

    // The agent of the app's build that does not speak its protocol is broken, not old.
    private func handOut(_ connection: GuestAgentConnection, _ identity: GuestAgentIdentity) async -> Bool {
        guard let agent = connection.agent else {
            setAgent(
                .refused(
                    Refusal(
                        identity: identity,
                        problem: "The guest agent \(identity) is the app's build, but does not speak its protocol.",
                        connection: connection.updater)))
            return true
        }
        if needsClock {
            _ = await setClock(with: agent)
        }
        guard agent.isConnected else { return false }
        connections += 1
        connectedAt = .now
        heartbeatSentAt = nil
        renewAccessibilityEpoch()
        // The pass's replies are the agent's, and it serves once the pass ended (ADR-0114).
        if driverPassIsDue {
            setAgent(.installingDrivers(agent, identity, since: guestNow))
            await installDrivers(with: agent)
            guard agent.isConnected else { return false }
            // A restart cut it: the guest's next agent takes it up.
            guard driverPassSettled else {
                connection.updater.close()
                return false
            }
        }
        // Before the agent is ready, so that whoever waits for it finds the event.
        if announcedAgent != identity.build {
            announcedAgent = identity.build
            await record(.agentConnected(agent: identity.description))
        }
        await registerRosetta(with: agent)
        guard agent.isConnected else { return false }
        await startGuestCalls(with: agent)
        forgetReadiness()
        setAgent(.ready(agent, identity))
        startTrustInstall()
        takesRestoredDisplay = false
        agentAnswered()
        startReadinessCheck()
        startShareMount()
        startPartitionGrowth()
        startUSBControllersCheck()
        await resizing?.agentConnected()
        await keepClock(with: agent, timeout: timing.heartbeatTimeout)
        return true
    }

    // After update/apply, only a restart leaves the old build naming no failure (ADR-0040). False to connect again.
    private func update(
        _ connection: GuestAgentConnection, _ from: GuestAgentIdentity, to package: GuestAgentPackage,
        on machine: any RunningMachine
    ) async -> Bool {
        let pair = UpdatePair(from: from.build, to: package.agentBuild)
        let since = guestNow
        setAgent(.updating(from: from, to: package, since: since))
        announcedAgent = nil
        await record(.agentUpdating(from: from.description, to: package.description))
        var current = (connection: connection, identity: from)
        while true {
            let updater = current.connection.updater
            guard guestTime(since: since) < timing.agentUpdateWait else {
                let reason = "the update did not finish within \(timing.agentUpdateWait.spoken)"
                await fail(pair, current.identity, updater, package, reason, isTheAgents: false)
                return true
            }
            var applied = false
            do {
                try await updater.send(package)
                if updater.isConnected {
                    applied = true
                    try await updater.apply(package)
                }
            } catch ServiceError.guestRequestFailed(let reason) {
                await fail(pair, current.identity, updater, package, reason, isTheAgents: true)
                return true
            } catch ServiceError.guestAgentBusy {
                // The agent has yet to close a connection the worker gave up on, which owns the update until then.
                try? await Task.sleep(for: Self.guestAgentRetryInterval)
                continue
            } catch {}
            updater.close()
            guard let next = await connect(to: machine, within: (since, timing.agentUpdateWait)) else {
                // A machine that stopped meanwhile says nothing about the update.
                if !Task.isCancelled, await machine.isRunning {
                    let reason = "no agent answered within \(timing.agentUpdateWait.spoken) of the update"
                    await fail(pair, from, nil, package, reason, isTheAgents: false)
                }
                return true
            }
            guard let identity = next.identity, identity.build == from.build else {
                return await adopt(next, on: machine)
            }
            if applied {
                if let reason = Self.failure(named: identity, updatingTo: package) {
                    await fail(pair, identity, next.updater, package, reason, isTheAgents: true)
                    return true
                }
                log(
                    "The guest agent \(identity) answered after update/apply without the update or a failure, as "
                        + "after the guest restarted; sending the update again.")
            }
            current = (next, identity)
        }
    }

    // The reason an agent that kept running, or was put back, gives for an update to the package (ADR-0040).
    private static func failure(named identity: GuestAgentIdentity, updatingTo package: GuestAgentPackage) -> String? {
        identity.failedUpdate.flatMap { $0.build == package.agentBuild ? $0.reason : nil }
    }

    private func fail(
        _ pair: UpdatePair, _ identity: GuestAgentIdentity, _ connection: (any GuestAgentUpdater)?,
        _ package: GuestAgentPackage, _ reason: String, isTheAgents: Bool
    ) async {
        let reason = GuestText.printable(reason)
        failedUpdates[pair] = FailedUpdate(reason: reason, isTheAgents: isTheAgents)
        await record(.agentUpdateFailed(reason: reason))
        setAgent(.refused(refusal(of: identity, updatingTo: package, connection: connection)))
    }

    private func refusal(
        of identity: GuestAgentIdentity, updatingTo package: GuestAgentPackage, connection: (any GuestAgentUpdater)?
    ) -> Refusal {
        let reason = failedUpdates[UpdatePair(from: identity.build, to: package.agentBuild)]?.reason ?? "unknown"
        return Refusal(
            identity: identity,
            problem:
                "The guest agent \(identity) could not be updated to the app's \(host: package.description), so it "
                + "serves no requests: \(guest: reason). Starting the machine again tries again.",
            failedUpdate: reason, connection: connection)
    }

    private func setAgent(_ state: AgentState) {
        agent = state
        agentChanged()
    }

    private func agentChanged() {
        let waiters = agentWaiters.values
        agentWaiters = [:]
        for waiter in waiters {
            waiter.resume()
        }
    }

    // Returns when the agent's state changes, after `wait` of the suspending clock, or when the task is cancelled.
    private func waitForAgentChange(within wait: Duration) async {
        let waiter = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: wait, clock: .suspending)
            await self?.resumeAgentWaiter(waiter)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                } else {
                    agentWaiters[waiter] = continuation
                }
            }
        } onCancel: {
            Task { await self.resumeAgentWaiter(waiter) }
        }
        timer.cancel()
    }

    private func resumeAgentWaiter(_ waiter: UUID) {
        agentWaiters.removeValue(forKey: waiter)?.resume()
    }

    // MARK: - Guest monitor (ADR-0035)

    private struct Observation {
        var connected = false
        var session: GuestSessionState?
        var silentSince: SuspendingClock.Instant?
        var stillSince: SuspendingClock.Instant?
        var frameWhenSilent: FrameID?
        var reportedLost = false
        var reportedUnresponsive = false
    }

    // An update, an agent refused while it runs, or a guest paused or held for a snapshot is not silence. The guest's
    // disk writes are read on each tick, and the agent answers while its heartbeat is young or it sent anything after
    // the heartbeat went out (ADR-0071).
    private func monitorGuest() async {
        while !Task.isCancelled, let machine, await machine.isRunning {
            await watchGuest(machine)
            try? await Task.sleep(for: timing.heartbeatInterval)
        }
        heartbeats?.cancel()
    }

    private func watchGuest(_ machine: any RunningMachine) async {
        quiet.wrote(await machine.diskWrites, at: guestNow)
        noteSilentStart()
        hearAgent()
        if isGuestHeld {
            observation.silentSince = nil
            observation.stillSince = nil
            // A hold ends a silence, so a guest still silent after it is reported again (ADR-0110).
            observation.reportedUnresponsive = false
            return
        }
        switch agent {
        case .ready(let agent, let identity) where agent.isConnected:
            beat(agent, identity)
            if isAgentAnswering {
                if observation.silentSince != nil {
                    observation.silentSince = nil
                    observation.stillSince = nil
                    agentChanged()
                }
            } else {
                await noteClipboard(nil)
                await noticeSilence(of: machine)
            }
        case .updating:
            observation.silentSince = nil
            observation.stillSince = nil
        case .installingDrivers(let agent, _, _) where agent.isConnected:
            observation.silentSince = nil
            observation.stillSince = nil
        case .refused(let refusal) where refusal.connection?.isConnected == true:
            observation.silentSince = nil
            observation.stillSince = nil
        case .ready, .refused, .unavailable, .installingDrivers:
            startConnectStep()
            await noteClipboard(nil)
            await noticeSilence(of: machine)
        }
    }

    // Facts only: where such a guest stopped is for its screenshot and console to show.
    private func noteSilentStart() {
        guard !notedSilentStart, installation == nil, let spec = assignment?.spec, spec.guestSystem == .linux,
            quiet.showsNothing(for: timing.guestAgentWait, at: guestNow)
        else { return }
        notedSilentStart = true
        let secureBoot = if case .uefi(let boot) = spec.boot, boot.secureBoot == true { "on" } else { "off" }
        log(
            "The guest wrote nothing to its disks and its agent never answered \(timing.guestAgentWait.spoken) after "
                + "the start, with Secure Boot \(secureBoot).")
    }

    // One heartbeat waits for its reply at a time, up to `heartbeatReplyDeadline`, and the next goes once it ended, so
    // a slow agent's late reply counts and an hour of silence leaves at most 12 requests unanswered (ADR-0071). None
    // goes while the guest is held, as during a snapshot (ADR-0053).
    private func beat(_ agent: any GuestAgent, _ identity: GuestAgentIdentity) {
        guard heartbeats == nil || heartbeatConnection != connections else { return }
        heartbeats?.cancel()
        heartbeatConnection = connections
        let connection = connections
        heartbeats = Task { [weak self] in await self?.beat(agent, identity, connection: connection) }
    }

    private func beat(_ agent: any GuestAgent, _ identity: GuestAgentIdentity, connection: Int) async {
        defer {
            if heartbeatConnection == connection {
                heartbeats = nil
                heartbeatSentAt = nil
            }
        }
        while !Task.isCancelled, agent.isConnected, connection == connections {
            if !isGuestHeld {
                hearAgent()
                // A beat that ran out its deadline unanswered stays the one silence counts from.
                if heartbeatSentAt.map(quiet.answered(since:)) ?? true {
                    heartbeatSentAt = .now
                }
                let sentAt = SuspendingClock.now
                let reply = await Result { try await agent.sessionState(within: timing.heartbeatReplyDeadline) }
                hearAgent()
                let answered =
                    if case .success = reply { true } else { heartbeatSentAt.map(quiet.answered(since:)) ?? true }
                if connection == connections, answered {
                    heartbeatSentAt = nil
                }
                if case .success(let session) = reply {
                    await heard(session, from: identity, sentAt: sentAt)
                } else {
                    await noteClipboard(nil)
                }
            }
            try? await Task.sleep(for: timing.heartbeatInterval)
        }
    }

    private func heard(_ session: GuestSessionState, from identity: GuestAgentIdentity, sentAt: SuspendingClock.Instant)
        async
    {
        if observation.reportedLost {
            await record(.agentConnected(agent: identity.description))
        }
        await judgeFallBack(answeredAfter: sentAt)
        startClockStep()
        await keepClock(in: session)
        observation.connected = true
        observation.silentSince = nil
        observation.stillSince = nil
        observation.reportedLost = false
        observation.reportedUnresponsive = false
        let previous = observation.session
        observation.session = session
        for event in Self.changes(from: previous, to: session) {
            await record(event)
            await follow(event)
        }
        if session.user != nil, !session.showsLoginScreen, session.dialogs.isEmpty {
            await resizing?.desktopReturned()
        }
        await noteGuestMemory(session, connection: connections)
        await noteClipboard(session)
        agentChanged()
    }

    // What the current connection last heard of the agent.
    private func hearAgent() {
        switch agent {
        case .ready(let agent, _), .installingDrivers(let agent, _, _):
            if let heard = agent.lastHeard {
                quiet.heard(at: heard)
            }
        default:
            break
        }
    }

    var isAgentAnswering: Bool {
        quiet.isAnswering(heartbeatSentAt: heartbeatSentAt, window: timing.heartbeatTimeout, at: .now)
    }

    func silence() -> GuestSilence {
        hearAgent()
        return quiet.silence(at: guestNow)
    }

    // The agent is lost after `agentLostAfter` of silence; the guest is unresponsive once its screen also stood still
    // for `unresponsiveAfter`, which a display macOS does not draw cannot tell (ADR-0071).
    private func noticeSilence(of machine: any RunningMachine) async {
        guard observation.connected else { return }
        let now = SuspendingClock.now
        let shown = try? await machine.displayState()
        let frame = shown?.frame
        guard let silentSince = observation.silentSince else {
            observation.silentSince = now
            observation.stillSince = shown?.undrawn == nil ? now : nil
            observation.frameWhenSilent = frame
            return
        }
        if !observation.reportedLost, now - silentSince >= timing.agentLostAfter {
            observation.reportedLost = true
            await record(.agentLost)
        }
        guard shown?.undrawn == nil else {
            observation.stillSince = nil
            return
        }
        if frame != observation.frameWhenSilent || observation.stillSince == nil {
            observation.stillSince = now
            observation.frameWhenSilent = frame
        } else if !observation.reportedUnresponsive, let stillSince = observation.stillSince,
            now - stillSince >= timing.unresponsiveAfter
        {
            observation.reportedUnresponsive = true
            await record(.guestUnresponsive)
        }
    }

    static func changes(from previous: GuestSessionState?, to current: GuestSessionState)
        -> [VirtualMachineEvent.Kind]
    {
        guard current.isGraphical else { return [] }
        var events: [VirtualMachineEvent.Kind] = []
        if current.showsLoginScreen, previous?.showsLoginScreen != true {
            events.append(.loginScreen)
        }
        if let user = current.user, !current.showsLoginScreen,
            previous?.user != user || previous?.showsLoginScreen == true
        {
            events.append(.signedIn(user: user))
        }
        if current.isLocked == true, previous?.isLocked != true {
            events.append(.locked)
        } else if current.isLocked == false, previous?.isLocked == true {
            events.append(.unlocked)
        }
        let before = Set(previous?.dialogs ?? [])
        events += current.dialogs.filter { !before.contains($0) }.map { .dialogShown($0) }
        events += (previous?.dialogs ?? []).filter { !current.dialogs.contains($0) }.map { .dialogClosed($0) }
        return events
    }

    static func withTimeout<Result: Sendable>(
        _ timeout: Duration, _ body: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try await withTimeout(timeout, on: SuspendingClock(), body)
    }

    static func withTimeout<Result: Sendable>(
        _ timeout: Duration, on clock: some Clock<Duration>, _ body: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try await withThrowingTaskGroup(of: Result.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await clock.sleep(for: timeout)
                throw ServiceError.guestAgentUnavailable("The agent did not answer within \(timeout.spoken).")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }
}

extension VirtualMachineRunner: MachineControl {
    public func screenshot(display: Int, maxPixelSize: Int?) async throws -> Screenshot {
        try checkDisplay(display)
        return try await withRunningMachine { try await $0.screenshot(display: display, maxPixelSize: maxPixelSize) }
    }

    // A pointer that goes back after a change is where the next input finds it, also while it moves there; the pointer
    // is the first display's (ADR-0188).
    public func displayState(display: Int) async throws -> DisplayState {
        try checkDisplay(display)
        let place = pointerPlace
        var shown = try await withRunningMachine { try await $0.displayState(display: display) }
        if display == 0 {
            shown.pointer = pointerPlace ?? shown.pointer ?? place
        }
        return shown
    }

    public func waitForDisplay(_ condition: DisplayCondition, timeout: Duration, display: Int) async throws
        -> DisplayWait
    {
        try refuseWhilePaused()
        try checkDisplay(display)
        return try await withRunningMachine {
            try await $0.waitForDisplay(condition, timeout: timeout, display: display)
        }
    }

    // Displays count from 0; the run's spec says how many there are (ADR-0188).
    private func checkDisplay(_ display: Int) throws {
        guard let spec = assignment?.spec else { return }
        do {
            try spec.checkDisplay(display)
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
    }

    // For the Dock tile, which only the worker shows: nil also without a running machine (ADR-0009).
    public func countedFrame() async -> FrameID? {
        try? await withRunningMachine { await $0.countedFrame }
    }

    // A snapshot holds the guest a second before its report says so (ADR-0009, ADR-0053).
    public func tileScreenshot(maxPixelSize: Int) async throws -> Screenshot? {
        guard state == .running, !isGuestHeld, !isPausing, !isShuttingDown else { return nil }
        return try await screenshot(maxPixelSize: maxPixelSize)
    }

    // One caller's actions at a time, in the order the callers came: a click of one must not land between another's
    // shift down and shift up.
    private func takeInputTurn() async {
        guard isPerformingInput else {
            isPerformingInput = true
            return
        }
        await withCheckedContinuation { inputWaiters.append($0) }
    }

    private func passInputTurn() {
        if inputWaiters.isEmpty {
            isPerformingInput = false
        } else {
            inputWaiters.removeFirst().resume()
        }
    }

    func withInputTurn<Result: Sendable>(_ body: () async throws -> Result) async rethrows -> Result {
        await takeInputTurn()
        defer { passInputTurn() }
        return try await body()
    }

    // A pause that began while the caller waited for its turn refuses it too (ADR-0046).
    func withInputTurnWhileRunning<Result: Sendable>(_ body: () async throws -> Result) async throws -> Result {
        try refuseWhilePaused()
        return try await withInputTurn {
            try refuseWhilePaused()
            return try await body()
        }
    }

    // Pasting goes through the guest agent; everything else to the machine's keyboard and pointer. An agent's actions
    // go one at a time, each after the window showed its pointer at the target, and the person's touch stops the one in
    // flight and the rest (ADR-0077 point 9, ADR-0085).
    // The guest's layout is asked before the turn, and text and shortcuts are mapped on it in the turn (ADR-0115,
    // ADR-0125).
    public func perform(
        _ actions: [InputAction], by caller: InputCaller, origin: InputOrigin, frame: FrameID?
    ) async throws {
        let layout = await guestLayout(for: actions, by: caller)
        guard origin == .agent else {
            try await withInputTurnWhileRunning {
                let actions = try mapped(actions, on: layout, by: caller)
                try await perform(inTurn: actions, by: caller, origin: origin, frame: frame, layout: layout)
            }
            return
        }
        try refuseAgentInput()
        try await runAgentInput { try await self.performAgent(actions, by: caller, layout: layout, frame: frame) }
    }

    // In the next input turn, so that the input the caller queued before its end has gone (ADR-0074).
    public func callerEnded(_ caller: InputCaller) async {
        await withInputTurn {
            shortcutKeys[caller] = nil
            await letGo(of: heldByCallers.end(caller))
        }
    }

    public func showWindow() async {
        await showWindowForThePerson()
    }

    // The display's size the points are checked against, nil for actions without points. A frame the display left
    // is refused first, so that a smaller display says so rather than that a point is outside it (ADR-0108).
    private func checkPoints(of actions: [InputAction], frame: FrameID?) async throws -> DisplayState? {
        guard actions.contains(where: { !$0.points.isEmpty }) else { return nil }
        let shown = try await withRunningMachine { try await $0.displayState() }
        try await Self.refusingOutdated { try InputAction.check(actions, against: frame, shown: shown) }
        do {
            for action in actions {
                try action.validate(width: shown.width, height: shown.height)
            }
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
        return shown
    }

    // Presses and releases are noted as each goes, so a stop or a refused frame leaves no key held (ADR-0108).
    private func performAgent(
        _ actions: [InputAction], by caller: InputCaller, layout: GuestTyping?, frame: FrameID?
    ) async throws {
        let sent = actions
        let actions = try mapped(actions, on: layout, by: caller)
        let shown = try await checkPoints(of: actions, frame: frame)
        var pressed = HeldInput()
        for (index, action) in actions.enumerated() {
            try Task.checkCancellation()
            try refuseAgentInput()
            let isRelease =
                switch action {
                case .keyUp, .buttonUp: true
                default: false
                }
            if !isRelease {
                heldByCallers.note(action, by: caller)
            }
            let cue = shown.flatMap {
                AgentPointerCue(action: action, width: $0.width, height: $0.height, epoch: $0.frame.epoch)
            }
            await approach(cue)
            try Task.checkCancellation()
            await performed(cue)
            let started = ContinuousClock.now
            if case .paste(let text) = action {
                try await pasteText(text)
                try Task.checkCancellation()
                try await pressPasteShortcut(on: layout)
            } else {
                do {
                    try await send([action], frame: frame)
                } catch let error as ServiceError {
                    if case .frameOutdated = error {
                        for release in pressed.releases(at: pointer ?? DisplayPoint(x: 0, y: 0)) {
                            heldByCallers.note(release, by: caller)
                        }
                        await letGo(of: pressed)
                    }
                    throw error
                }
            }
            // Each input of the session's video as the agent sent it, typed text as its text (ADR-0203).
            if case .agent(let session) = caller, let video = videos[session]?.recording,
                let input = TrajectoryInput(action: index < sent.count ? sent[index] : action)
            {
                await video.note(input, seq: AuditContext.seq, from: started, to: .now)
            }
            if isRelease {
                heldByCallers.note(action, by: caller)
            }
            pressed.note(action)
        }
    }

    private func perform(
        inTurn actions: [InputAction], by caller: InputCaller, origin: InputOrigin, frame: FrameID?,
        layout: GuestTyping?
    ) async throws {
        _ = try await checkPoints(of: actions, frame: frame)
        // Before they go: of a list that fails part way, any may have.
        for action in actions {
            heldByCallers.note(action, by: caller)
        }
        var pending: [InputAction] = []
        for action in actions {
            guard case .paste(let text) = action else {
                pending.append(action)
                continue
            }
            if !pending.isEmpty {
                try await send(pending, frame: frame)
                pending = []
            }
            try await pasteText(text)
            try await pressPasteShortcut(on: layout)
        }
        if !pending.isEmpty {
            try await send(pending, frame: frame)
        }
    }

    // In the caller's input turn. The machine compares the frame once more, with the size it scales the points by.
    func send(_ actions: [InputAction], frame: FrameID? = nil) async throws {
        await placePendingPointer()
        try await withRunningMachine { machine in
            try await Self.refusingOutdated { try await machine.perform(actions, shown: frame) }
        }
        if let point = actions.last(where: { !$0.points.isEmpty })?.points.last {
            pointer = point
        }
    }

    // osmatesd names the machine (ADR-0104).
    private static func refusingOutdated<Result>(_ body: () async throws -> Result) async throws -> Result {
        do {
            return try await body()
        } catch InputError.frameOutdated(let frame, let width, let height, let isResizing) {
            throw ServiceError.frameOutdated(
                machine: nil, frame: frame, width: width, height: height, isResizing: isResizing)
        }
    }

    // In the input turn. The window's own keys are the person's, which capture's end lets go.
    private func letGoOfCallersInput() async {
        shortcutKeys = [:]
        await letGo(of: heldByCallers.endAll())
    }

    // In the input turn. Each goes on its own, as a key the machine lacks went nowhere.
    private func letGo(of held: HeldInput) async {
        // A button goes down at a point, so the pointer is known once one is down.
        for release in held.releases(at: pointer ?? DisplayPoint(x: 0, y: 0)) {
            try? await send([await fitted(release)])
        }
    }

    // Once the input in its turn, if any, is done, so that what it presses goes up too.
    func letGoOfCallersInputAfterTheTurn() {
        Task { await withInputTurn { await letGoOfCallersInput() } }
    }

    private func readWindowInputs(from machine: any RunningMachine) async {
        for await input in machine.windowInputs {
            windowInput(input)
        }
    }

    // As any caller's input, so that the pointer it moves is where a resize puts it back (ADR-0044); each turn takes
    // what came while it waited, which a drop can make seconds of: moves in a row as the last of them, and scrolls in a
    // row as one. A point the display left behind as it changed size is dropped.
    // A paused guest takes none of it, and no error says so; a release still goes, so that nothing stays pressed once
    // the guest runs again, a button's where the pointer was before the pause, so that a drag ends there (ADR-0046).
    // The held pointer's mouse reports in a row with the same buttons merge, and a pinch's steps in a row merge; while
    // paused only a mouse report that lets buttons go and a pinch's end go, without motion, wheel or notches
    // (ADR-0113).
    private func windowInput(_ input: WindowInput) {
        guard let input = pauseReason == nil ? input : whilePaused(input) else { return }
        switch (windowInputs.last, input) {
        case (.action(.move)?, .action(.move)):
            windowInputs[windowInputs.count - 1] = input
        case (
            .action(.scroll(_, let waitingX, let waitingY, let waitingModifiers))?,
            .action(.scroll(let point, let x, let y, let modifiers))
        )
        where waitingModifiers == modifiers:
            windowInputs[windowInputs.count - 1] = .action(
                .scroll(at: point, deltaX: waitingX + x, deltaY: waitingY + y, modifiers: modifiers))
        case (.pointer(.mouse(let waiting))?, .pointer(.mouse(let report))) where waiting.buttons == report.buttons:
            windowInputs[windowInputs.count - 1] = .pointer(
                .mouse(
                    MouseReport(
                        deltaX: waiting.deltaX + report.deltaX, deltaY: waiting.deltaY + report.deltaY,
                        buttons: report.buttons, wheelX: waiting.wheelX + report.wheelX,
                        wheelY: waiting.wheelY + report.wheelY)))
        case (.pointer(.zoom(_, let waiting, false))?, .pointer(.zoom(let point, let notches, let ends))):
            windowInputs[windowInputs.count - 1] = .pointer(.zoom(at: point, notches: waiting + notches, ends: ends))
        default:
            windowInputs.append(input)
        }
        guard !isSendingWindowInput else { return }
        isSendingWindowInput = true
        Task { await sendWindowInputs() }
    }

    private func whilePaused(_ input: WindowInput) -> WindowInput? {
        switch input {
        case .action(.keyUp):
            return input
        case .action(.buttonUp(let button, let point)):
            let seen = windowInputs.last(where: { !$0.points.isEmpty })?.points.last ?? pointer
            return .action(.buttonUp(button, at: seen ?? point))
        case .pointer(.mouse(let report)):
            let before = windowInputs.compactMap(\.mouseButtons).last ?? mouseButtons
            guard !report.moves, !report.turnsTheWheel, report.buttons.isSubset(of: before),
                report.buttons != before
            else { return nil }
            return input
        case .pointer(.zoom(let point, _, true)):
            return .pointer(.zoom(at: point, notches: 0, ends: true))
        default:
            return nil
        }
    }

    private func sendWindowInputs() async {
        while !windowInputs.isEmpty {
            await withInputTurn {
                let inputs = windowInputs
                windowInputs = []
                for input in inputs {
                    switch input {
                    case .action(let action):
                        let action = await fitted(action)
                        heldByCallers.note(action, by: .window)
                        try? await send([action])
                    case .pointer(.mouse(let report)):
                        mouseButtons = report.buttons
                        try? await performWindowPointer(.mouse(report))
                        if report.moves {
                            pointer = nil
                        }
                    case .pointer(let windowPointer):
                        try? await performWindowPointer(windowPointer)
                    }
                }
            }
        }
        isSendingWindowInput = false
    }

    private func performWindowPointer(_ windowPointer: WindowPointer) async throws {
        try await withRunningMachine { machine in try await machine.perform(windowPointer) }
    }

    // The view has let the button go, so the guest's goes up too, at the display's edge if the display shrank while
    // it waited.
    func fitted(_ action: InputAction) async -> InputAction {
        guard case .buttonUp(let button, let point) = action,
            let shown = try? await withRunningMachine({ try await $0.displayState() })
        else { return action }
        return .buttonUp(button, at: DisplayPoint(x: min(point.x, shown.width - 1), y: min(point.y, shown.height - 1)))
    }

    // Before any later input, without waiting for a paste that holds the input turn (ADR-0044). An input still running
    // sets `pointer` only when it ends.
    func placePointer(on display: DisplaySpec) async {
        let isQueued = pointerReturnsInto != nil
        pointerReturnsInto = display
        guard isPerformingInput else {
            isPerformingInput = true
            defer { passInputTurn() }
            await placePendingPointer()
            return
        }
        guard !isQueued else { return }
        Task { await withInputTurn { await placePendingPointer() } }
    }

    private var pointerPlace: DisplayPoint? {
        guard let pointer, let display = pointerReturnsInto else { return nil }
        return DisplayPoint(x: min(pointer.x, display.width - 1), y: min(pointer.y, display.height - 1))
    }

    // In the input turn.
    private func placePendingPointer() async {
        while let display = pointerReturnsInto {
            if let point = pointerPlace,
                (try? await withRunningMachine({ try await $0.perform([.move(to: point)]) })) != nil
            {
                pointer = point
            }
            if pointerReturnsInto == display {
                pointerReturnsInto = nil
            }
        }
    }

    // One change at a time, each from the spec the one before left: a share change starts from the list the guest
    // has.
    public func apply(_ change: MachineSettingChange) async throws {
        if isApplyingChange {
            await withCheckedContinuation { changeWaiters.append($0) }
        } else {
            isApplyingChange = true
        }
        defer {
            if changeWaiters.isEmpty {
                isApplyingChange = false
            } else {
                changeWaiters.removeFirst().resume()
            }
        }
        guard let current = assignment else { throw ServiceError.workerNotReady(id) }
        switch change {
        case .clipboard(let sharing): await clipboardSync()?.apply(sharing)
        case .share, .unshare, .shareReadOnly:
            try await applyShares(change, to: current.spec.shares ?? [], outside: current.protectedFolders)
        case .shortcuts(let profile):
            publish { $0.shortcuts = ShortcutProfile.effective(profile, for: current.spec.system) }
        case .forward, .unforward:
            try await applyForwards(change)
        case .mute, .microphone:
            try await applySound(change, to: current.spec)
        case .camera, .cameraDevice:
            try await applyCamera(change, to: current.spec)
        case .keepsMacAwake:
            break
        case .egress(let edit):
            _ = try await applyEgress(edit)
            return
        case .disc(let change):
            // applyDisc records what each drive holds, which a guest's eject can change before it returns.
            try await applyDisc(change)
            return
        case .cpuCount, .memorySize, .network, .processorName, .snapshotPolicy, .recording, .startsAtLogin, .watchdog,
            .rosetta, .acceleratedGraphics, .displayCount, .highDynamicRange, .secureBoot, .securityKey,
            .nestedVirtualization, .grantCredential, .revokeCredential, .endCredential:
            throw ServiceError.invalidInput("A running machine does not take \(change); osmatesd records it.")
        }
        if var spec = assignment?.spec {
            change.apply(to: &spec)
            assignment?.spec = spec
        }
        keepMacAwake()
    }

    // The policy the run took, which a rejoin brings to a restarted osmatesd (ADR-0086).
    func recordEgress(_ policy: EgressPolicy) {
        assignment?.spec.egress = policy == .open ? nil : policy
    }

    // The USB devices the run remembers, which a rejoin brings to a restarted osmatesd (ADR-0191).
    func recordUSB(_ keys: [USBDeviceKey]) {
        assignment?.spec.usbDevices = keys.isEmpty ? nil : keys
    }

    // The disc a drive has now, which a rejoin brings to a restarted osmatesd (ADR-0152).
    func recordDisc(_ disc: URL?, inDrive index: Int) {
        guard assignment?.spec.discDrives?.indices.contains(index) == true else { return }
        assignment?.spec.discDrives?[index].disc = disc
    }

    public func resizeDisplay(_ requested: DisplaySpec) async throws -> DisplayResizeResult {
        guard let machine, await machine.isRunning else { throw ServiceError.workerNotReady(id) }
        try refuseWhilePaused()
        if assignment?.spec.basicDisplay == true {
            throw ServiceError.invalidInput(
                "\(machineName) runs on its basic display, which keeps the firmware's size; start it again without the "
                    + "basic display to change the size.")
        }
        guard let resizing else { throw ServiceError.displayUnavailable(id) }
        do {
            try await resizing.validate(requested)
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
        let result = await resizing.resize(to: requested)
        // A display the machine shows or waits to show is its own, as the daemon has it.
        if case .failed = result.outcome {
            return result
        }
        assignment?.spec.display = requested
        return result
    }

    // A guest the person paused writes nothing, so its snapshot without memory is crash-consistent (ADR-0048). The
    // hold can last seconds, which a running machine says, and the guest's clock is set after it (ADR-0053).
    public func snapshot(into directory: URL, includingMemory: Bool) async throws -> SnapshotTaken {
        try await withLifecycleTurn {
            // Asked first, so that a stop or a hold that comes while the guest answers meets the checks below.
            let refusal = includingMemory ? await savedMemoryRefusal() : nil
            // The guest's grace has started, and a hold would take from it.
            guard !isShuttingDown else { throw ServiceError.workerNotReady(id) }
            if let pauseReason, pauseReason != .person {
                throw ServiceError.machinePaused(id, pauseReason.description, reason: pauseReason)
            }
            if includingMemory {
                // An engine that cannot save this run's memory, such as a run on the basic display (ADR-0114).
                if case .unsupported(let reason) = memorySaving {
                    throw ServiceError.memoryNotSaved(machineName, reason: reason)
                }
                try checkRoomForMemory(in: directory)
                if let refusal {
                    throw ServiceError.memoryNotSaved(machineName, reason: "\(refusal)")
                }
            }
            let wasRunning = pauseReason == nil
            isTakingSnapshot = true
            // A request in flight would time out in the hold and read as the guest's own failure.
            let heldCheck = wasRunning && holdReadinessCheck()
            if wasRunning {
                quiet.hold(Self.takingSnapshot, at: guestNow)
                showSnapshotLater()
            }
            // With memory too: its disks then boot on their own should the memory not load (ADR-0079).
            let flushed = wasRunning ? await flushGuestDisks(within: timing.snapshotFlush) : false
            let isWhole = includingMemory || flushed
            let networkPath = includingMemory ? savedNetworkPath : nil
            let disc = includingMemory ? assignment?.spec.discDrives?.first?.disc : nil
            if wasRunning {
                await resizing?.guestPaused()
            }
            let outcome = await Result {
                try await withRunningMachine {
                    try await $0.snapshot(into: directory, includingMemory: includingMemory)
                }
            }
            isTakingSnapshot = false
            quiet.hold(pauseReason?.description, at: guestNow)
            await endSnapshotNotice()
            if wasRunning {
                // A clock step that began before the hold and ends after it leaves the clock to be set again.
                clockFellBehind()
                startClockStep()
                if pauseReason == nil, !isShuttingDown {
                    await resizing?.guestResumed()
                    await takeUpHeldDisplay()
                    if heldCheck {
                        resumeReadinessCheck()
                    }
                }
            }
            try outcome.get()
            return SnapshotTaken(isWhole: isWhole, networkPath: networkPath, disc: disc)
        }
    }

    static let takingSnapshot = "Taking a snapshot."

    // The space for important use, as Apple asks for data a person asked to store.
    func checkRoomForMemory(in directory: URL) throws {
        guard let memorySize = assignment?.spec.memorySize, let capacity else { return }
        let volume: LibraryVolume
        do {
            volume = try capacity(directory)
        } catch {
            log("The room for the snapshot's memory cannot be read, so the save goes ahead: \(error)")
            return
        }
        let needed = SavedStateFiles.spaceNeeded(forMemory: memorySize)
        guard volume.available >= needed else {
            throw ServiceError.insufficientSpace(
                needed: needed, available: volume.available, volume: volume.name, purpose: .memory)
        }
    }

    private func showSnapshotLater() {
        let delay = timing.snapshotShownAfter
        snapshotNotice = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.showSnapshot()
        }
    }

    private func showSnapshot() async {
        guard isTakingSnapshot, state == .running, pauseReason == nil, !isShuttingDown else { return }
        isSnapshotShown = true
        publish { $0.isTakingSnapshot = true }
        await report(.running, detail: Self.takingSnapshot)
    }

    private func endSnapshotNotice() async {
        snapshotNotice?.cancel()
        snapshotNotice = nil
        guard isSnapshotShown else { return }
        isSnapshotShown = false
        publish { $0.isTakingSnapshot = false }
        if state == .running, pauseReason == nil {
            await report(.running, detail: shutDownRequest == nil ? nil : Self.shutDownRequested)
        }
    }

    // The machine reports the pause before this returns, so that no input lands after it. With no input running, what
    // callers hold goes up first, while the guest takes it: Virtualization.framework lets go of the keyboard at a pause
    // but not of the pointer (ADR-0054).
    public func pause() async throws {
        try await withLifecycleTurn {
            guard let machine, await machine.isRunning, !isShuttingDown else { throw ServiceError.workerNotReady(id) }
            guard pauseReason != .person else { return }
            isPausing = true
            defer { isPausing = false }
            if !isPerformingInput {
                isPerformingInput = true
                await letGoOfCallersInput()
                passInputTurn()
            }
            try await withRunningMachine { try await $0.pause() }
            if pauseReason == nil {
                await enterPause(.person)
            }
        }
    }

    // Ends the person's pause and a hold for the Mac's sleep, whichever stand (ADR-0109).
    public func resume() async throws {
        try await withLifecycleTurn {
            guard !isShuttingDown else { throw ServiceError.workerNotReady(id) }
            try await liftPersonsPause(endingSleepHold: true)
        }
    }

    // Inside a lifecycle turn: the host's other holds stay. The sleep's hold goes first, so that the person's resume
    // reports the machine running at once.
    func liftPersonsPause(endingSleepHold: Bool) async throws {
        guard let machine, await machine.isRunning else { throw ServiceError.workerNotReady(id) }
        guard let reason = pauseReason else { throw ServiceError.notPaused(id) }
        let lifts: Set<PauseReason> = endingSleepHold ? [.person, .hostAsleep] : [.person]
        guard lifts.contains(reason) else { throw ServiceError.notPausedByPerson(id, reason.description) }
        if endingSleepHold {
            await releaseSleepHold(of: machine)
        }
        if reason == .person {
            try await withRunningMachine { try await $0.resume() }
        }
        if let reason = pauseReason, lifts.contains(reason) {
            await leavePause()
        }
    }

    // Snapshots, pauses and resumes one at a time: a resume during a snapshot that saves a paused machine would find
    // nothing to resume.
    func withLifecycleTurn<Result: Sendable>(_ body: () async throws -> Result) async rethrows -> Result {
        if isChangingLifecycle {
            await withCheckedContinuation { lifecycleWaiters.append($0) }
        } else {
            isChangingLifecycle = true
        }
        defer {
            if lifecycleWaiters.isEmpty {
                isChangingLifecycle = false
            } else {
                lifecycleWaiters.removeFirst().resume()
            }
        }
        return try await body()
    }

    // At once: a guest whose agent is not connected, or is being updated, gets crash-consistent disks, as one whose
    // flush outlasts `limit`.
    func flushGuestDisks(within limit: Duration) async -> Bool {
        guard case .ready(let agent, _) = agent, agent.isConnected else { return false }
        return (try? await Self.withTimeout(limit) { try await agent.flushDisks() }) != nil
    }

    public func guest(_ request: GuestRequest) async throws -> GuestReply {
        try refuseWithoutGuestAgent()
        if !request.continuesAProcess {
            try refuseWhilePaused()
        }
        // After the input already queued, but outside the input turn: UI Automation sends no input, and a guest that
        // stalls must not hold the person's mouse and keys.
        if case .elementAction(let action) = request {
            await withInputTurn {}
            try refuseWhilePaused()
            try await approachElement(action.ref)
        }
        if request.isRepeatable {
            return try await followUp(request)
        }
        return try await withGuestAgent(throughUpdates: true) { agent in
            do {
                return try await oneShot(request, with: agent)
            } catch ServiceError.guestAgentUnavailable(let reason) {
                throw ServiceError.guestAgentUnavailable("\(reason) \(silence())")
            }
        }
    }

    private func oneShot(_ request: GuestRequest, with agent: any GuestAgent) async throws -> GuestReply {
        switch request {
        case .signalProcess(let process, let signal):
            do {
                try await agent.signalProcess(process, with: signal)
            } catch ServiceError.noSuchGuestProcess {
                throw ServiceError.guestProcessLost(lostReason(of: process))
            }
        case .readFile(let path, let offset, let length):
            return .fileChunk(try await agent.read(path, offset: offset, length: length))
        case .writeFile(let chunk):
            try await agent.write(chunk)
        case .fileStatus(let path):
            return .fileStatus(try await agent.status(ofFile: path))
        case .fileDigest(let path):
            return .fileDigest(try await agent.digest(ofFile: path))
        case .info:
            return .info(try await agent.info())
        case .sessionState:
            return .session(try await agent.sessionState())
        case .loginFocus(let wait):
            return .loginFocus(try await agent.loginFocus(waiting: wait))
        case .clipboardState, .readClipboard, .stageClipboard, .setClipboard:
            return try await serveClipboard(request, with: agent)
        case .accessibilityTree(let request):
            return .accessibilityTree(try await readElements(request, with: agent))
        case .elementAction(let action):
            return .elementAction(try await act(action, with: agent))
        case .startProcess, .writeInput, .readOutput, .waitForProcess, .releaseProcess:
            throw ServiceError.invalidGuestRequest("\(request) can be sent again.")
        }
        return .done
    }

    // A request about a program goes only to an agent that answers: while the agent does not, it waits up to 10 s and
    // then says what the guest does, for its follower to ask again; a reply deadline or a closed connection after the
    // send says the same (ADR-0071).
    private func followUp(_ request: GuestRequest) async throws -> GuestReply {
        let now = timing.programClock()
        startedProcesses = startedProcesses.filter { now - $0.value.askedAt < timing.startedProcessKept }
        switch request {
        case .startProcess(let process, let id, let again):
            return .process(try await start(process, id: id, again: again))
        case .writeInput(let process, let data, let offset, let closing, let wait):
            return .taken(
                try await aboutProcess(process) {
                    try await $0.writeInput(data, at: offset, closing: closing, to: process, waiting: wait)
                })
        case .readOutput(let process, let stream, let offset, let length, let wait):
            return .output(
                try await aboutProcess(process) {
                    try await $0.readOutput(stream, of: process, at: offset, length: length, waiting: wait)
                })
        case .waitForProcess(let process, let wait):
            return .processState(try await aboutProcess(process) { try await $0.waitForProcess(process, upTo: wait) })
        case .releaseProcess(let process):
            // A program the agent no longer holds has nothing left to release.
            do {
                try await aboutProcess(process) { try await $0.releaseProcess(process) }
            } catch ServiceError.guestProcessLost {}
            startedProcesses[process] = nil
            return .done
        default:
            throw ServiceError.invalidGuestRequest("\(request) is sent once.")
        }
    }

    private func aboutProcess<Result: Sendable>(
        _ process: String, _ body: (any GuestAgent) async throws -> Result
    ) async throws -> Result {
        startedProcesses[process]?.askedAt = timing.programClock()
        do {
            return try await withAnsweringAgent(isAboutAProgram: true, body)
        } catch ServiceError.noSuchGuestProcess {
            throw ServiceError.guestProcessLost(lostReason(of: process))
        }
    }

    // A first start goes once. A start sent again goes as the first when the first never left this worker, and
    // otherwise asks the agent for the program the first started (ADR-0071). Only one that goes as the first is
    // refused by a hold of the host's: the other may have started a program (ADR-0073 point 2).
    private func start(_ request: GuestProcessRequest, id: String, again: Bool) async throws -> GuestProcessStart {
        if let started = startedProcesses[id] {
            startedProcesses[id]?.askedAt = timing.programClock()
            guard started.request == request else {
                throw ServiceError.invalidGuestRequest("Program \(id) was started with another request.")
            }
            guard again else { throw ServiceError.invalidGuestRequest("Program id \(id) is in use.") }
            if let lost = started.lost { throw ServiceError.guestProcessLost(lost) }
            if let pid = started.pid { return GuestProcessStart(process: id, pid: pid) }
        }
        let isNew = startedProcesses[id] == nil
        if isNew {
            await waitForTrust()
        }
        return try await withAnsweringAgent(isAboutAProgram: false, refusingHostHolds: isNew) { agent in
            let sentBefore = startedProcesses[id] != nil
            if !sentBefore {
                startedProcesses[id] = StartedProcess(
                    request: request, connection: connections, at: .now, askedAt: timing.programClock())
            }
            let started: GuestProcessStart
            do {
                started = try await agent.startProcess(request, id: id, again: sentBefore)
            } catch ServiceError.noSuchGuestProcess where sentBefore {
                let reason =
                    "The guest agent does not hold \(Self.program(of: request)): the start did not reach it, failed "
                    + "with an answer that was lost, or the agent restarted since; nothing was started twice."
                startedProcesses[id]?.lost = reason
                throw ServiceError.guestProcessLost(reason)
            } catch {
                if !sentBefore, Self.isAnswer(error) {
                    startedProcesses[id] = nil
                }
                throw error
            }
            startedProcesses[id]?.pid = started.pid
            return started
        }
    }

    // An error the agent answered with, after which nothing runs under the id.
    private static func isAnswer(_ error: any Error) -> Bool {
        switch error as? ServiceError {
        case .guestAgentUnavailable?, nil: false
        default: true
        }
    }

    private static func program(of request: GuestProcessRequest) -> String {
        GuestText.printable(request.arguments.first ?? "the program")
    }

    private static func notServed(_ problem: String) -> String {
        "The guest agent serves no requests, so OSMates cannot follow the program: \(problem)"
    }

    private static func clock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .standard)
    }

    // Why the agent no longer holds a program started through this worker.
    private func lostReason(of process: String) -> String {
        guard let started = startedProcesses[process] else {
            return "The guest agent no longer holds program \(process)."
        }
        let program = Self.program(of: started.request) + (started.pid.map { " (PID \($0))" } ?? "")
        if let restartedAt, restartedAt > started.at {
            return "The guest restarted at \(Self.clock(restartedAt)), which ended \(program)."
        }
        if connections > started.connection, let connectedAt {
            let isLinux = assignment?.spec.guestSystem == .linux
            // Virtualization.framework does not say when the guest restarts itself.
            guard assignment?.spec.boot.engine == .hypervisor else {
                let fate =
                    isLinux
                    ? "either of which ends \(program)." : "so \(program) may have ended, and no agent follows it."
                return
                    "The guest agent connected again at \(Self.clock(connectedAt)): it or the guest restarted, \(fate)"
            }
            let fate =
                isLinux
                ? "and systemd ends its programs with it, \(program) included."
                : "so \(program) may still run, but no agent follows it."
            return "The guest agent connected again at \(Self.clock(connectedAt)): it restarted, \(fate)"
        }
        return "The guest agent no longer holds \(program)."
    }

    // An agent that serves no requests loses a program it was asked about.
    private func withAnsweringAgent<Result: Sendable>(
        isAboutAProgram: Bool, refusingHostHolds: Bool = false, _ body: (any GuestAgent) async throws -> Result
    ) async throws -> Result {
        let answering = try await answeringAgent(
            within: timing.answerWait, stopped: ServiceError.guestProcessLost,
            refused: { isAboutAProgram ? .guestProcessLost(Self.notServed($0)) : .guestAgentUnavailable($0) },
            refusingHostHolds: refusingHostHolds)
        guard let answering else { throw ServiceError.guestAgentSilent(silence()) }
        do {
            return try await body(answering.agent)
        } catch ServiceError.guestAgentUnavailable {
            throw ServiceError.guestAgentSilent(silence())
        }
    }

    // The agent for the machine's tunnels once it answers, within `wait` of the guest's running time: a pause, a
    // snapshot's hold and the Mac's sleep do not count (ADR-0084, ADR-0109).
    func tunnelAgent(waiting wait: Duration = .seconds(10)) async throws -> any GuestAgent {
        let started = guestNow
        while true {
            let left = wait - guestTime(since: started)
            guard left > .zero else { throw ServiceError.guestAgentSilent(silence()) }
            let answering = try await answeringAgent(
                within: min(left, .seconds(1)), stopped: { _ in .workerNotReady(self.id) },
                refused: ServiceError.guestFeatureUnavailable)
            if let answering { return answering.agent }
        }
    }

    // How often a wait for an agent that answers looks at what the connection heard.
    static let answerPoll = Duration.milliseconds(250)
    public static let longestAgentWait = Duration.seconds(30)

    public func waitForAgent(upTo wait: Duration) async throws -> GuestAgentWait {
        let answering = try await answeringAgent(
            within: min(wait, Self.longestAgentWait), stopped: ServiceError.guestAgentUnavailable,
            refused: ServiceError.guestAgentUnavailable, refusingHostHolds: true)
        return GuestAgentWait(agent: answering?.identity, silence: silence())
    }

    // The agent once it answers, connecting as needed, or nil after `wait`. `stopped` and `refused` make the error for
    // a machine that stopped and for an agent that serves no requests, from their reason. With `refusingHostHolds`, a
    // hold of the host's ends the wait with its reason (ADR-0073 point 2). The wait counts the suspending clock, not the
    // guest's time: its end tells a follower that the guest is held (ADR-0071), and the Mac's sleep does not count
    // (ADR-0109).
    private func answeringAgent(
        within wait: Duration, stopped: (String) -> ServiceError,
        refused: (String) -> ServiceError, refusingHostHolds: Bool = false
    ) async throws -> (agent: any GuestAgent, identity: GuestAgentIdentity)? {
        guard let machine else { throw ServiceError.workerNotReady(id) }
        guard hasGuestAgent else { throw refused(GuestOperatingSystem.noGuestAgentReason) }
        let deadline = SuspendingClock.now + wait
        let steps = finishedConnectSteps
        while true {
            guard await machine.isRunning else {
                throw stopped("\(assignment?.spec.name ?? id.description) has stopped.")
            }
            if refusingHostHolds, let pauseReason, pauseReason.refusesWaitsForTheGuest {
                throw ServiceError.machinePaused(id, pauseReason.description, reason: pauseReason)
            }
            hearAgent()
            switch agent {
            case .ready(let agent, let identity) where agent.isConnected && !isGuestHeld && isAgentAnswering:
                return (agent, identity)
            case .refused(let refusal):
                if refusal.connection?.isConnected == true || finishedConnectSteps > steps {
                    throw refused(refusal.problem.description)
                }
                startConnectStep()
            case .ready(let agent, _) where !agent.isConnected:
                startConnectStep()
            case .unavailable:
                startConnectStep()
            case .ready, .updating, .installingDrivers:
                break
            }
            let left = deadline - .now
            guard left > .zero else { return nil }
            await waitForAgentChange(within: min(left, Self.answerPoll))
            try Task.checkCancellation()
        }
    }

    // MARK: - Accessibility (ADR-0058)

    // A connection to the agent, and a restore of the machine's memory, which replays the guest's session helper.
    func renewAccessibilityEpoch() {
        accessibilityEpoch = UInt64.random(in: .min ... .max)
        elementBoxes = nil
        elementReads.reset()
    }

    // While an agent drives, its pointer goes to the element the guest listed, as an action of the agent's that a stop
    // ends before the request; once the request is with the guest agent it completes there (ADR-0085).
    private func approachElement(_ ref: String) async throws {
        guard control.map({ !$0.isPaused }) == true, pointerPresenter != nil || !views.isEmpty,
            let listed = elementBoxes, let box = listed.boxes[ref],
            let cue = AgentPointerCue(element: box, width: listed.width, height: listed.height, epoch: listed.epoch)
        else { return }
        try await runAgentInput {
            await self.approach(cue)
            try Task.checkCancellation()
            await self.performed(cue)
        }
        // A stop that came as the approach ended keeps the request from the guest too.
        if let agentStop, control.map({ !$0.isPaused }) != true {
            throw agentStop.error
        }
    }

    // The boxes are pixels of the display the guest shows, which a resize can change while the tree is read: it is
    // read once more in the time left. A tree without screen positions takes the size shown before it was asked for
    // (ADR-0146). A machine without a display asks its agent all the same, whose answer says why there is no tree, or
    // gives one at the size of the guest's own screen. The pointer takes every element the guest listed, also by the
    // earlier ref of each element a read of changes paired, which an agent may still act on.
    private func readElements(_ read: AccessibilityReadRequest, with agent: any GuestAgent) async throws
        -> AccessibilityRead
    {
        let started = ContinuousClock.now
        let pending = try elementReads.begin(read, now: timing.programClock())
        var request = pending.request
        let kind: String =
            switch read {
            case .tree(_, let mode): "mode \(mode.rawValue)"
            case .changes(let since, _): "since \(since)"
            }
        let hasDisplay = assignment?.spec.display != nil
        for attempt in 1...2 {
            let before = hasDisplay ? try await withRunningMachine { try await $0.displayState() } : nil
            let tree = try await agent.accessibilityTree(
                request, epoch: accessibilityEpoch, display: before.map { ($0.width, $0.height) })
            let shown = hasDisplay ? try await withRunningMachine { try await $0.displayState() } : nil
            let took = ContinuousClock.now - started
            log(
                "Accessibility tree, scope \(request.scope.rawValue), \(kind): \(tree.listed) listed of "
                    + "\(tree.walked) walked, truncated \(tree.truncation?.rawValue ?? "no"), in \(tree.elapsed) in the "
                    + "guest and \(took) in all.")
            if shown.map({ tree.displayWidth == $0.width && tree.displayHeight == $0.height }) ?? true {
                let finished = try elementReads.finish(pending, tree: tree, now: timing.programClock())
                var boxes: [String: ElementBox] = [:]
                for element in tree.elements {
                    boxes[element.ref] = element.box
                }
                for (earlier, now) in finished.earlierRefs {
                    boxes[earlier] = boxes[now]
                }
                elementBoxes = (tree.displayWidth, tree.displayHeight, shown?.frame.epoch, boxes)
                return finished.read
            }
            let left = request.timeout - took
            guard attempt == 1, left >= AccessibilityLimits.timeouts.lowerBound else { break }
            request.timeout = left
        }
        throw ServiceError.displayChangedSize
    }

    private func act(_ action: ElementAction, with agent: any GuestAgent) async throws -> ElementActionResult {
        let started = ContinuousClock.now
        elementReads.touch(now: timing.programClock())
        let result = try await agent.act(action, epoch: accessibilityEpoch)
        log(
            "Accessibility \(action.kind.rawValue) on \(action.ref): \(result.pattern.rawValue), "
                + "\(result.isAnswered ? "answered" : "not answered in time"), \(result.effect.rawValue), in "
                + "\(ContinuousClock.now - started).")
        return result
    }

    public func agentStatus() async -> GuestAgentStatus {
        guard let machine, await machine.isRunning else { return GuestAgentStatus(problem: "The machine is off.") }
        if let pauseReason {
            var identity: GuestAgentIdentity?
            if case .ready(_, let ready) = agent { identity = ready }
            return GuestAgentStatus(
                identity: identity, problem: "The machine is paused: \(host: pauseReason.description).",
                readiness: currentReadiness)
        }
        switch agent {
        case .ready(let agent, let identity) where agent.isConnected:
            let timeout = timing.heartbeatTimeout
            let guestDisplay = await resizing?.guestDisplay
            let readiness = currentReadiness
            do {
                var status = try await Self.withTimeout(timeout) {
                    GuestAgentStatus(
                        identity: identity, guest: try await agent.info(), session: try await agent.sessionState(),
                        display: guestDisplay, readiness: readiness)
                }
                // Read when asked, within its own wait; an agent without the method has none (ADR-0125, ADR-0165).
                if assignment?.spec.guestSystem == .linux {
                    status.locale = try? await Self.withTimeout(InputAction.layoutWait) { try await agent.locale() }
                }
                if assignment?.spec.guestSystem == .macOS {
                    status.locale = try? await Self.withTimeout(InputAction.layoutWait) { try await agent.locale() }
                    if let locale = status.locale, let layout = locale.layout, let hostLocale {
                        if MacKeyMap.typesAsUS(layout) {
                            status.layoutOnThisMac = true
                        } else if MacKeyMap.isLayoutID(layout) {
                            let map = await hostLocale.keyMap(of: layout, keyboardType: locale.keyboardType)
                            status.layoutOnThisMac = map != nil
                        } else {
                            status.layoutOnThisMac = false
                        }
                    }
                }
                status.trust = credentialState.trust
                return status
            } catch {
                var status = GuestAgentStatus(
                    identity: identity, problem: ServiceError.text(of: error), readiness: readiness)
                status.trust = credentialState.trust
                return status
            }
        case .updating(let from, let to, _):
            return GuestAgentStatus(
                identity: from, update: .updating(to: to.description),
                problem: "The guest agent is being updated from \(from) to \(host: to.description).")
        case .installingDrivers(_, let identity, _):
            return GuestAgentStatus(identity: identity, problem: HostText(host: installingDriversText + "."))
        case .refused(let refusal):
            return GuestAgentStatus(
                identity: refusal.identity, update: refusal.failedUpdate.map { .failed(reason: $0) },
                problem: refusal.problem)
        case .unavailable(let problem):
            startConnectStep()
            return GuestAgentStatus(problem: problem ?? HostText(host: "The guest agent has not answered yet."))
        case .ready(_, let identity):
            startConnectStep()
            return GuestAgentStatus(identity: identity, problem: "The connection to the guest agent closed.")
        }
    }

    public func workerLog() async throws -> String {
        try await readWorkerLog()
    }

    // A paused machine's state says why its guest does nothing (ADR-0076).
    public func activity() async throws -> MachineActivity? {
        guard pauseReason == nil else { return nil }
        return try await withRunningMachine { await $0.activity }
    }

    // ServiceError is the only error type that crosses processes.
    func withRunningMachine<Result: Sendable>(
        _ body: (any RunningMachine) async throws -> Result
    ) async throws -> Result {
        guard let machine, await machine.isRunning else { throw ServiceError.workerNotReady(id) }
        do {
            return try await body(machine)
        } catch let error as ServiceError {
            throw error
        } catch {
            throw ServiceError.controlFailed(String(describing: error))
        }
    }
}

extension WindowInput {
    fileprivate var points: [DisplayPoint] {
        if case .action(let action) = self { action.points } else { [] }
    }

    fileprivate var mouseButtons: Set<MouseButton>? {
        if case .pointer(.mouse(let report)) = self { report.buttons } else { nil }
    }
}
