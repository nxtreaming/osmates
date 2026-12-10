import Foundation
import OSMatesDomain

// The guest is untrusted: implementations check every reply against its request.
public protocol GuestAgent: Sendable {
    // A closed connection fails every request; connect again instead.
    var isConnected: Bool { get }
    // When the agent last sent anything, a reply to a request given up on included (ADR-0071).
    var lastHeard: SuspendingClock.Instant? { get }

    // Processes outlive the connection. The host picks each one's id, and requests about a program can be sent again:
    // a start sent `again` answers for the program started under the id and never starts another (ADR-0071).
    func startProcess(_ request: GuestProcessRequest, id: String, again: Bool) async throws -> GuestProcessStart
    // Takes what fits of `data`, which starts at `offset` of the program's input, waiting up to `wait` for room, and
    // returns the bytes the input took in all; what it took before is skipped. Closing applies once the end is taken.
    func writeInput(_ data: Data, at offset: UInt64, closing: Bool, to process: String, waiting wait: Duration)
        async throws -> UInt64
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
    // Has the guest shut itself down and power off; answers once it has begun (ADR-0049).
    func powerOff() async throws
    func info() async throws -> GuestInfo
    // Connects to each target ("a.b.c.d:port") and closes without data, at once, each within `timeout`; with `lookup`,
    // also asks up to three of the guest's own name servers for the root zone's name servers (ADR-0078).
    func checkNetwork(_ targets: [String], lookup: Bool, timeout: Duration) async throws -> NetworkCheck
    func sessionState() async throws -> GuestSessionState
    // The heartbeat, whose reply may come up to `timeout` late (ADR-0071).
    func sessionState(within timeout: Duration) async throws -> GuestSessionState
    // Answers once Windows' password box has the keyboard, or after `wait` with what has it (ADR-0145).
    func loginFocus(waiting wait: Duration) async throws -> LoginFocus
    // Answers once the sequence is other than `after`, or `wait` has passed (ADR-0045).
    func watchClipboard(after sequence: UInt64?, waiting wait: Duration) async throws -> GuestClipboardState
    // A whole part, of the sequence `state` names: text, an image as a PNG, or the paths of files.
    func readClipboard(_ part: ClipboardPart, of state: GuestClipboardState) async throws -> ClipboardContent
    // Returns the clipboard's new sequence.
    func setClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, concealed: Bool) async throws -> UInt64
    // Has the guest show the display at this size, alone, and its user's session take the scale (ADR-0044). A Linux
    // desktop may answer with the mode it keeps, `mayShowAnotherSize`, at the scale it draws at (ADR-0136, ADR-0157).
    // `index` is the machine's display, from 0, whose output a Linux desktop finds by its port (ADR-0226).
    func setDisplay(_ display: DisplaySpec, on index: Int, mayShowAnotherSize: Bool) async throws -> GuestDisplayState
    // The desktop's layout: each output matched to a port by its EDID serial, at its place in the space the desktop
    // spreads the pointer over. A greeter or a desktop still starting is `ServiceError.guestNotSignedIn`, a desktop the
    // agent can't read `guestFeatureUnavailable` (ADR-0226).
    func displayLayout() async throws -> DesktopLayout
    // Answers once the layout's generation is other than `after`, or `wait` has passed, with the layout then.
    func watchDisplayLayout(after generation: UInt64?, waiting wait: Duration) async throws -> DesktopLayout
    // Places displays on the desktop, and the primary, in the layout's units; answers with what the desktop applied.
    func arrangeDisplays(_ places: [DesktopPlace], primary: Int?, units: DesktopLayout.Units) async throws
        -> DesktopLayout
    // Drops files, by the guest's paths, at a point of the display, as the user's own drag would (ADR-0043).
    func dropFiles(_ paths: [String], at point: DisplayPoint) async throws -> DropEffect
    // The files of the drag the user carried off the window, where the pointer stays at the display's edge, ended
    // there with nothing dropped; none when nothing drags files (ADR-0043).
    func takeDraggedFiles(at point: DisplayPoint) async throws -> [GuestDraggedFile]
    // Once the session helper's window for the drop or the drag in flight waits under its point. A macOS guest's drag
    // begins only at a press and finds a window only as the pointer moves, both of which the host sends (ADR-0043).
    func dragWindowReady() async throws
    // The controls of the user's windows; `epoch` is the worker's, so refs of an earlier one are stale (ADR-0058). A
    // desktop without screen positions answers without a display and boxes; its tree takes `display`, the size the
    // worker shows, and fails with ServiceError.elementsWithoutAScreen on a machine without a display (ADR-0146).
    func accessibilityTree(
        _ request: AccessibilityTreeRequest, epoch: UInt64, display: (width: Int, height: Int)?
    ) async throws -> AccessibilityTree
    // An action on a ref of an accessibility tree read with the same epoch.
    func act(_ action: ElementAction, epoch: UInt64) async throws -> ElementActionResult

    // Tunnels to the guest itself outlive the connection, and every request about one can be sent again (ADR-0084).
    // An open sent `again` answers for the tunnel the agent holds and opens none. Fails with .guestConnectFailed.
    func openTunnel(_ request: GuestTunnelRequest) async throws -> IPAddress
    // Takes what fits now of `data`, which starts at `offset`, skipping what it took before, and returns the bytes
    // taken in all and the room left; it never waits. Closing applies once the end is taken. A UDP tunnel takes whole
    // frames.
    func sendTunnel(_ data: Data, at offset: UInt64, closing: Bool, to tunnel: String) async throws
        -> GuestTunnelTaken
    // Lets go of what came before `offset` and answers what the guest's side sent from there, waiting up to `wait`
    // for bytes or the end, and with `room` also for room to send.
    func readTunnel(
        _ tunnel: String, _ transport: ForwardTransport, at offset: UInt64, length: Int, waiting wait: Duration,
        room: Bool
    ) async throws -> GuestTunnelChunk
    // A tunnel the agent no longer holds is closed already.
    func closeTunnel(_ tunnel: String, reset: Bool) async throws

    // Mounts the share device where the guest sees the shares, again when `generation` differs from the one it
    // mounted with or `force` says so (ADR-0082). A mount something in the guest uses takes a new generation without
    // `force` when it lists `names`, the served shares'. Windows answers with its drive and changes nothing.
    func mountShares(generation: String, names: [String], force: Bool) async throws -> ShareMount
    // Has the guest's watchers hear of the Mac's changes at these paths, below the shares' root.
    func replayShareChanges(_ items: [ShareReplay]) async throws -> ShareReplayResult

    // Grows the guest's system volume to fill a disk of `size`, one growth at a time, and says how far it is (ADR-0088).
    func growDisk(to size: UInt64) async throws -> GuestDiskGrowth

    // The USB controllers on a Linux guest's PCI bus, each with the driver bound to it, by address (ADR-0079).
    func usbControllers() async throws -> [GuestUSBController]

    // The keyboard layout a Windows guest's typed keys go through now; any failure means the guest cannot tell
    // (ADR-0115).
    func keyboardLayout() async throws -> GuestKeyboardLayout

    // Has a Linux guest mount Rosetta's share and register it with binfmt_misc, `again` after a restore; true when an
    // entry the guest registered itself serves (ADR-0134).
    func registerRosetta(again: Bool) async throws -> Bool
    // A program's request the agent queued, waiting up to `wait`, at most 10 seconds; nil when none came. A call out
    // of shape closes the connection (ADR-0131).
    func nextHostCall(waiting wait: Duration) async throws -> GuestHostCall?
    // Hands OSMates' answer to the program that asked; false once it had gone.
    func answerHostCall(_ id: GuestHostCallID, _ answer: GuestHostAnswer) async throws -> Bool
    // The machine's latest revert and restart; a newer revert that brought memory back ends the requests waiting in
    // the agent.
    func sendNotice(_ notice: GuestNotice) async throws
    // A macOS guest's time zone and, with a user signed in, the account's languages, region and keyboard, read in a
    // new process (ADR-0125).
    func locale() async throws -> GuestLocaleState
    // Sets what the set-up chose, skipping what the guest lacks, which the answer names.
    func setLocale(_ locale: MacOSLocale) async throws -> GuestLocaleSetting
    // Puts the Mac's credential authority in the guest's trust, or takes it out; a macOS guest asks an administrator
    // only with `approve` (ADR-0160 point 7).
    func setTrust(_ request: GuestTrustRequest) async throws -> GuestTrustState
    // The Windows system volume's BitLocker through WMI: its status, a suspension for a number of restarts when the
    // volume needs one, or the resume that reseals it to this start (ADR-0172).
    func bitLocker(_ request: BitLockerRequest) async throws -> BitLockerAnswer
    // Windows' device instances, present or not, that have `id` among their hardware and compatible IDs, each with its
    // driver's published INF and version (ADR-0193).
    func deviceDrivers(matching id: String) async throws -> [GuestDeviceDriver]
    // Installs the INF's driver on the present devices that have `id` among their IDs, whether Windows ranks it first
    // or not; true when Windows finishes at its next restart (ADR-0193).
    func installDriver(_ inf: String, on id: String) async throws -> Bool
    // Stops the started devices that have `id` among their IDs until `startDevices` or Windows' next restart, and names
    // them; their drivers let them go first (ADR-0248).
    func stopDevices(matching id: String) async throws -> [String]
    // Starts the present devices of `id` that such a stop left disabled, and names them.
    func startDevices(matching id: String) async throws -> [String]

    // A Windows guest's desktop for the apps-only view (ADR-0249 point 5); other agents answer
    // `guestFeatureUnavailable`, as these methods do by default. A locked screen, the elevation prompt or nobody signed
    // in is `guestScreenLocked`, `guestPromptShows` or `guestNotSignedIn`.
    // The windows once their generation is other than `after`, or `wait` has passed, at most 10 seconds.
    func watchWindows(after generation: UInt64?, waiting wait: Duration) async throws -> GuestWindowList
    // Orders listed windows front to back without activating them; answers the generation after.
    func arrangeWindows(_ order: [UInt64]) async throws -> UInt64
    func act(on window: UInt64, _ action: GuestWindowAction) async throws -> GuestWindowActResult
    // The Start menu's apps once their digest is other than `after`, or `wait` has passed, at most 10 seconds.
    func listApps(after digest: String?, waiting wait: Duration) async throws -> GuestAppList
    func icon(ofApp id: String) async throws -> GuestAppIcon
    func openApp(_ id: String) async throws
}

// A connection to the guest's agent, of whatever build. Only an agent of the app's build serves requests; any other is
// replaced first (ADR-0040).
public struct GuestAgentConnection: Sendable {
    public var identity: GuestAgentIdentity
    // Set when the agent speaks the host's protocol.
    public var agent: (any GuestAgent)?
    public var updater: any GuestAgentUpdater

    public init(identity: GuestAgentIdentity, agent: (any GuestAgent)?, updater: any GuestAgentUpdater) {
        self.identity = identity
        self.agent = agent
        self.updater = updater
    }
}

// What every build of the agent keeps of its protocol: being replaced by another build.
public protocol GuestAgentUpdater: Sendable {
    var isConnected: Bool { get }
    // Writes the package's payload beside the agent. An error the agent answered with is a ServiceError of
    // .guestRequestFailed, or .guestAgentBusy while another connection's update has not ended; any other means the
    // connection was lost.
    func send(_ package: GuestAgentPackage) async throws
    // Has the agent check what `send` wrote and put it in its own place, after which it ends the connection.
    func apply(_ package: GuestAgentPackage) async throws
    func close()
}

extension GuestAgent {
    public func setDisplay(_ display: DisplaySpec, mayShowAnotherSize: Bool) async throws -> GuestDisplayState {
        try await setDisplay(display, on: 0, mayShowAnotherSize: mayShowAnotherSize)
    }
}

extension GuestAgent {
    public func watchWindows(after generation: UInt64?, waiting wait: Duration) async throws -> GuestWindowList {
        throw Self.noDesktop
    }

    public func arrangeWindows(_ order: [UInt64]) async throws -> UInt64 {
        throw Self.noDesktop
    }

    public func act(on window: UInt64, _ action: GuestWindowAction) async throws -> GuestWindowActResult {
        throw Self.noDesktop
    }

    public func listApps(after digest: String?, waiting wait: Duration) async throws -> GuestAppList {
        throw Self.noDesktop
    }

    public func icon(ofApp id: String) async throws -> GuestAppIcon {
        throw Self.noDesktop
    }

    public func openApp(_ id: String) async throws {
        throw Self.noDesktop
    }

    private static var noDesktop: ServiceError {
        .guestFeatureUnavailable("only a Windows guest's agent lists its windows and apps")
    }
}
