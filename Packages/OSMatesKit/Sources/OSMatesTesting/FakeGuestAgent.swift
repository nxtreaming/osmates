import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Runs a process by handing its command and input to `respond` once the input closes, as a program that reads all of
// its input before it writes does. A program named in `endless` runs until it is signalled. Its identity says which
// build it is, and an update replaces it as `updateOutcomes` say (ADR-0040).
public final class FakeGuestAgent: GuestAgent, GuestAgentUpdater {
    // A responder may await, as a test that acts while the guest's program runs.
    public typealias Responder = @Sendable (GuestCommand) async -> GuestCommandResult

    // What an update leads to, one per update the host applies.
    public enum UpdateOutcome: Sendable {
        // The guest then runs the package's build.
        case replaced
        // update/apply answers with this error, and the agent stays.
        case refused(String)
        // update/write answers with this error, and the agent stays.
        case refusesTransfer(String)
        // update/write answers that another connection is writing an update, and the agent stays.
        case busy
        // The old agent comes back, saying why or not.
        case keepsItsBuild(reason: String?)
        // The guest restarts after update/apply: the old agent answers after the boot, naming no failure.
        case restarts
        // Another build comes back.
        case becomes(GuestAgentIdentity)
        // Nothing answers again.
        case vanishes
        // The connection drops while the payload goes, before update/apply; the guest then runs `then`, such as the
        // build its seed installed meanwhile, or the same agent.
        case dropsTransfer(then: GuestAgentIdentity? = nil)
    }

    // What power/off does (ADR-0049).
    public enum PowerOffOutcome: Sendable {
        // The guest powers off: `whenPoweredOff` runs.
        case powersOff
        // The agent answers with this error, as when Windows refuses.
        case refused(String)
        // The agent answers -32007, as Linux's does.
        case unavailable
        // No answer until the request is given up, or until `disconnect()` closes the connection.
        case hangs
        // The agent says yes, and the guest keeps running.
        case ignored
        // The guest powers off before the answer goes out: the connection closes, and the machine's stop event comes a
        // moment later, as on the engine.
        case powersOffUnanswered
    }

    private struct Process {
        var request: GuestProcessRequest
        var pid: UInt32
        var input = Data()
        var inputClosed: Bool
        var outputs: [GuestOutputStream: Data] = [:]
        var exit: GuestProcessState?
        var signals: [GuestSignal] = []
    }

    // What the agent does with its answers, as a guest that stalls it does (ADR-0071).
    public enum Answering: Sendable, Equatable {
        case atOnce
        // Every answer goes this late.
        case late(Duration)
        // No answer goes until `answerAgain()`; then those held go.
        case silent
    }

    public struct ClockSetting: Sendable {
        public var date: Date
        public var build: GuestAgentBuild
        // How many requests the agent had answered before, heartbeats left out.
        public var requestsBefore: Int
    }

    private struct State {
        var identity: GuestAgentIdentity
        var speaksProtocol = true
        var reachable = true
        var updateOutcomes: [UpdateOutcome] = []
        var sentPackages: [GuestAgentPackage] = []
        var appliedPackages: [GuestAgentPackage] = []
        var holdsUpdates = false
        var heldUpdates: [CheckedContinuation<Void, Never>] = []
        var connected = true
        var commands: [GuestCommand] = []
        var refusedPrograms: [String: String] = [:]
        var hostname = FakeGuestAgent.info.hostname
        var processes: [String: Process] = [:]
        var released: [String] = []
        var files: [String: Data] = [:]
        var owners: [String: String] = [:]
        var clockSettings: [ClockSetting] = []
        var refusedClockSettings = 0
        var clockRefusal = "The agent did not answer."
        var kernel = FakeGuestAgent.info.kernel
        var diskFlushes = 0
        // A Linux guest that drives Virtualization.framework's USB controller, or what `usbControllersFailure` throws.
        var usbControllersAnswer = [GuestUSBController(address: "0000:00:0b.0", driver: "xhci_hcd")]
        var usbControllersFailure: ServiceError?
        // keyboard/layout's answer: none, -32007, as Linux's agent and one that cannot tell answer (ADR-0115).
        var keyboardLayout: GuestKeyboardLayout?
        var keyboardLayoutFailure = ServiceError.guestFeatureUnavailable("keyboard/layout is not available here.")
        var keyboardLayoutDelay = Duration.zero
        var keyboardLayoutRequests = 0
        var loginFocusAnswers: [LoginFocus] = [.passwordBox]
        var loginFocusFailure: ServiceError?
        var loginFocusAtOnce = false
        var loginFocusWaits: [Duration] = []
        // rosetta/register: each request's `again`, and its answer (ADR-0134).
        var rosettaRequests: [Bool] = []
        var rosettaRefusal: ServiceError?
        var rosettaByGuest = false
        var rosettaDelay = Duration.zero
        // locale/get's answer, and what locale/set asked and the guest lacks: -32007 by default, as an agent outside
        // macOS answers (ADR-0125).
        var locale: GuestLocaleState?
        var localeFailure = ServiceError.guestFeatureUnavailable("the agent reads the locale in macOS guests only")
        var localeDelay = Duration.zero
        var localeRequests = 0
        var localeSettings: [MacOSLocale] = []
        var localeLacks = MacOSLocale.NotSet()
        var setLocaleFailure: ServiceError?
        // trust/set: each request, and the answer to an install (ADR-0160).
        var trustRequests: [GuestTrustRequest] = []
        var trustAnswer: GuestTrustState = .trusted
        var trustFailure: ServiceError?
        var trustDelay = Duration.zero
        // The system volume's BitLocker, as the Windows agent reads it, and each request; a failure for a request's
        // kind ends it as the agent's error (ADR-0172).
        var bitLocker = BitLockerStatus.absent
        var bitLockerRequests: [BitLockerRequest] = []
        var bitLockerFailures: [BitLockerRequestKind: ServiceError] = [:]
        var restartsAfterSuspending = false
        var suspensionFailureAfterRestart: ServiceError?
        // Windows' device instances with their drivers, which `installDriver` changes as Windows would; each install
        // as "<inf> on <id>", and a failure for either request (ADR-0193).
        var devices: [GuestDeviceDriver] = []
        var deviceDriverReads = 0
        var driverInstalls: [String] = []
        var installedDriverVersion = "100.6.101.58000"
        var publishedDriver = "oem9.inf"
        var devicesFailure: ServiceError?
        var installFailure: ServiceError?
        // Each stop and start as "stop <id>" and "start <id>", and a failure for either (ADR-0248).
        var deviceChanges: [String] = []
        var stopFailure: ServiceError?
        var startFailure: ServiceError?
        var diskGrowthAnswers: [GuestDiskGrowth] = []
        var diskGrowthRefusal: ServiceError?
        var diskGrowths: [UInt64] = []
        var diskGrowthsInFlight = 0
        var mostDiskGrowthsInFlight = 0
        var powerOffOutcome = PowerOffOutcome.powersOff
        var powerOffs = 0
        var hungPowerOffs: [UUID: CheckedContinuation<Void, Never>] = [:]
        var whenPoweredOff: (@Sendable (Duration) -> Void)?
        var clipboard = FakeClipboard()
        var displays: [DisplaySpec] = []
        var desktopLayout: DesktopLayout?
        var desktopLayoutRefusal: ServiceError?
        var arrangements: [[DesktopPlace]] = []
        var keepsItsLayout = false
        var widestLayout: Int?
        var layoutWatches = 0
        var shownDisplay: (width: Int, height: Int)?
        // What display/set had each display after the first show.
        var shownDisplays: [Int: (width: Int, height: Int)] = [:]
        var hasDisplaySet = true
        var displaySetHangs = false
        var displaySetRefusal: ServiceError?
        var displayKeepsItsSize = false
        var keptLinuxMode: (width: Int, height: Int)?
        var displaysMayShowAnotherSize: [Bool] = []
        // The display each display/set named.
        var displayIndices: [Int] = []
        var desktopRefusals = 0
        var displayScale = 1
        var sessionScale = 1
        var session = GuestSessionState(isGraphical: true, user: "me")
        var endless: Set<String> = []
        var nextProcess = 0
        var spawns = 0
        var started: [String] = []
        // Every signal a program got, kept after its release.
        var signalLog: [String: [GuestSignal]] = [:]
        var answered: [String] = []
        var lastHeard: SuspendingClock.Instant?
        var answering = Answering.atOnce
        var heldAnswers: [UUID: CheckedContinuation<Void, Never>] = [:]
        // Requests that came while the agent was silent, by method.
        var sentWhileSilent: [String] = []
        var heartbeatsInFlight = 0
        var mostHeartbeatsInFlight = 0
        // The next answers of these methods are lost on the way back, after the agent did the work.
        var losesAnswers: [String: Int] = [:]
        var sharesRoot: String?
        var operatingSystem = FakeGuestAgent.info.operatingSystem
        var shareMountPoint: String?
        var mountedGeneration: String?
        var shareMounts: [(generation: String, names: [String], force: Bool)] = []
        var shareMountRefusal: ServiceError?
        var shareMountInUse = false
        var replays: [[ShareReplay]] = []
        var replaysFresh = true
        var addresses = FakeGuestAgent.info.addresses
        var clockOffset = Duration.zero
        var macTime: @Sendable () -> Date = { .now }
        var probeOutcome = NetworkProbe.Outcome.connected
        var lookups = [NameLookup(server: "192.168.64.1", outcome: .answered, rcode: 0)]
        var networkChecks: [[String]] = []
        var networkCheckTimeouts: [Duration] = []
        var networkCheckDurations: [Duration] = []
        var networkLookupDelay: Duration = .zero
        var clock: any Clock<Duration> = ContinuousClock()
        var drops: [(paths: [String], point: DisplayPoint)] = []
        var dropEffect = DropEffect.copy
        var dropRefusal: ServiceError?
        var dragged: [GuestDraggedFile] = []
        var takes: [DisplayPoint] = []
        var readies = 0
        var readyFails = false
        var heldDrops = 0
        var accessibility = FakeAccessibility()
        // What runs a command in place of `respond`, the requests in order, and a start that cuts the agent off as a
        // guest restart or a lost connection does (ADR-0114).
        var responder: Responder?
        var journal: [String] = []
        var cuts: [(atStart: Int, restartsGuest: Bool)] = []
        var startsSeen = 0
        var whenGuestRestarts: (@Sendable () -> Void)?
        // Writes to these paths land with a byte more, as a disk that fails.
        var corrupted: Set<String> = []
    }

    private let state: Mutex<State>
    private let respond: Responder
    // The guest's services that tunnels reach.
    public let tunnels = FakeGuestTunnels()
    // Programs' requests the agent queued, and what the host told it of them (ADR-0131).
    public let hostCalls = FakeHostCalls()
    // A Windows guest's windows and Start menu apps for the apps-only view (ADR-0249).
    public let desktop = FakeGuestDesktop()

    public init(
        identity: GuestAgentIdentity = FakeGuestAgent.identity(),
        respond: @escaping Responder = { _ in GuestCommandResult(exitCode: 0) }
    ) {
        state = Mutex(State(identity: identity))
        self.respond = respond
    }

    // MARK: - Identity and updates

    public static func build(_ byte: UInt8) -> GuestAgentBuild {
        do {
            return try GuestAgentBuild(String(repeating: String(format: "%02x", byte), count: 32))
        } catch {
            preconditionFailure(String(describing: error))
        }
    }

    // The build of the agents the app carries in tests.
    public static let appBuild = build(0xAA)

    public static func identity(
        _ build: GuestAgentBuild = appBuild, system: GuestOperatingSystem = .linux,
        failedUpdate: GuestAgentFailedUpdate? = nil
    ) -> GuestAgentIdentity {
        GuestAgentIdentity(
            version: "0.2.0", build: build, system: system, architecture: "aarch64", failedUpdate: failedUpdate)
    }

    public static func package(for system: GuestOperatingSystem, build: GuestAgentBuild = appBuild)
        -> GuestAgentPackage
    {
        let payload = Data("osmates-agent \(system.rawValue) \(build.short)".utf8)
        return GuestAgentPackage(
            system: system, architecture: "aarch64", version: "0.2.0", agentBuild: build, payload: payload,
            payloadSHA256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined())
    }

    public static let packages: [GuestAgentPackage] = [.linux, .macOS, .windows].map { package(for: $0) }

    public var identity: GuestAgentIdentity {
        get { state.withLock { $0.identity } }
        set { state.withLock { $0.identity = newValue } }
    }

    // False for an agent of another protocol, which serves only updates.
    public var speaksProtocol: Bool {
        get { state.withLock { $0.speaksProtocol } }
        set { state.withLock { $0.speaksProtocol = newValue } }
    }

    public var isReachable: Bool {
        get { state.withLock { $0.reachable } }
        set { state.withLock { $0.reachable = newValue } }
    }

    public var updateOutcomes: [UpdateOutcome] {
        get { state.withLock { $0.updateOutcomes } }
        set { state.withLock { $0.updateOutcomes = newValue } }
    }

    public var sentPackages: [GuestAgentPackage] {
        state.withLock { $0.sentPackages }
    }

    public var appliedPackages: [GuestAgentPackage] {
        state.withLock { $0.appliedPackages }
    }

    public func holdUpdates() {
        state.withLock { $0.holdsUpdates = true }
    }

    public func releaseUpdates() {
        let held = state.withLock { state in
            state.holdsUpdates = false
            defer { state.heldUpdates = [] }
            return state.heldUpdates
        }
        for update in held {
            update.resume()
        }
    }

    public func send(_ package: GuestAgentPackage) async throws {
        try checkConnected()
        await withCheckedContinuation { continuation in
            let holds = state.withLock { state in
                if state.holdsUpdates {
                    state.heldUpdates.append(continuation)
                }
                return state.holdsUpdates
            }
            if !holds {
                continuation.resume()
            }
        }
        try state.withLock { state in
            state.sentPackages.append(package)
            switch state.updateOutcomes.first {
            case .refusesTransfer(let reason):
                state.updateOutcomes.removeFirst()
                throw ServiceError.guestRequestFailed(reason)
            case .busy:
                state.updateOutcomes.removeFirst()
                throw ServiceError.guestAgentBusy("another connection is writing an update")
            case .dropsTransfer(let then):
                state.updateOutcomes.removeFirst()
                if let then {
                    state.identity = then
                    state.speaksProtocol = true
                }
                state.connected = false
                throw ServiceError.guestAgentUnavailable("The guest closed the connection.")
            default:
                break
            }
        }
    }

    // The agent ends the connection after it answers.
    public func apply(_ package: GuestAgentPackage) async throws {
        try checkConnected()
        try state.withLock { state in
            let outcome = state.updateOutcomes.isEmpty ? .replaced : state.updateOutcomes.removeFirst()
            state.appliedPackages.append(package)
            switch outcome {
            case .refused(let reason):
                throw ServiceError.guestRequestFailed(reason)
            case .replaced, .dropsTransfer, .refusesTransfer, .busy:
                state.identity = Self.identity(package.agentBuild, system: package.system)
                state.speaksProtocol = true
            case .keepsItsBuild(let reason):
                state.identity.failedUpdate = reason.map {
                    GuestAgentFailedUpdate(build: package.agentBuild, reason: $0)
                }
            case .restarts:
                state.identity.failedUpdate = nil
                state.connected = false
                throw ServiceError.guestAgentUnavailable("The guest closed the connection.")
            case .becomes(let other):
                state.identity = other
                state.speaksProtocol = true
            case .vanishes:
                state.reachable = false
            }
            state.connected = false
        }
    }

    public func close() {
        disconnect()
    }

    public var isConnected: Bool {
        state.withLock { $0.connected }
    }

    public func disconnect() {
        let hung = state.withLock { state in
            state.connected = false
            defer { state.hungPowerOffs = [:] }
            return Array(state.hungPowerOffs.values)
        }
        for powerOff in hung {
            powerOff.resume()
        }
    }

    public func reconnect() {
        state.withLock { $0.connected = true }
    }

    public var endless: Set<String> {
        get { state.withLock { $0.endless } }
        set { state.withLock { $0.endless = newValue } }
    }

    public var commands: [GuestCommand] {
        state.withLock { $0.commands }
    }

    public var releasedProcesses: [String] {
        state.withLock { $0.released }
    }

    public func signals(of process: String) -> [GuestSignal] {
        state.withLock { $0.signalLog[process] ?? [] }
    }

    public var diskFlushes: Int {
        state.withLock { $0.diskFlushes }
    }

    public var clockSettings: [ClockSetting] {
        state.withLock { $0.clockSettings }
    }

    // The texts the host has put on the clipboard.
    public var clipboard: [String] {
        state.withLock { $0.clipboard.sets.compactMap(\.content.text) }
    }

    public var clipboardSets: [FakeClipboard.Set] {
        state.withLock { $0.clipboard.sets }
    }

    public func holdClipboardSets() {
        state.withLock { $0.clipboard.holdsSets = true }
    }

    public func releaseClipboardSets() {
        let held = state.withLock { state in
            state.clipboard.holdsSets = false
            defer { state.clipboard.heldSets = [] }
            return state.clipboard.heldSets
        }
        for continuation in held {
            continuation.resume()
        }
    }

    public var clipboardReads: [ClipboardPart] {
        state.withLock { $0.clipboard.reads }
    }

    public var clipboardWatches: Int {
        state.withLock { $0.clipboard.watches }
    }

    public var clipboardSequence: UInt64 {
        state.withLock { $0.clipboard.sequence }
    }

    // What the guest's clipboard answers to every request instead, such as -32007's error.
    public var clipboardRefusal: ServiceError? {
        get { state.withLock { $0.clipboard.refusal } }
        set { state.withLock { $0.clipboard.refusal = newValue } }
    }

    // The user's staging folder the agent names, a Windows one unless set, as a macOS agent's is.
    public var clipboardStagingFolder: String {
        get { state.withLock { $0.clipboard.folder } }
        set { state.withLock { $0.clipboard.folder = newValue } }
    }

    // What it answers to watches and reads only, as an agent that cannot read its clipboard.
    public var clipboardReadRefusal: ServiceError? {
        get { state.withLock { $0.clipboard.readRefusal } }
        set { state.withLock { $0.clipboard.readRefusal = newValue } }
    }

    // `fileBytes` and `textBytes` stand for what the helper measures, as for content over the limits.
    public func copyInGuest(
        _ content: ClipboardContent, concealed: Bool = false, fileBytes: UInt64 = 0, fileCount: Int? = nil,
        textBytes: UInt64? = nil
    ) {
        state.withLock { state in
            state.clipboard.sequence += 1
            state.clipboard.content = content
            state.clipboard.origin = .guest
            state.clipboard.concealed = concealed
            state.clipboard.fileBytes = fileBytes
            state.clipboard.fileCount = fileCount
            state.clipboard.textBytes = textBytes
        }
    }

    // Another program renders what it copied, which starts a new sequence with the same content.
    public func renderInGuest() {
        state.withLock { $0.clipboard.sequence += 1 }
    }

    // Other content at a sequence the host has seen, which the host must not take as the same.
    public func replaceClipboard(with content: ClipboardContent, origin: ClipboardOrigin, at sequence: UInt64) {
        state.withLock { state in
            state.clipboard.sequence = sequence
            state.clipboard.content = content
            state.clipboard.origin = origin
        }
    }

    public var session: GuestSessionState {
        get { state.withLock { $0.session } }
        set { state.withLock { $0.session = newValue } }
    }

    // The displays display/set was asked for, in order.
    public var displays: [DisplaySpec] {
        state.withLock { $0.displays }
    }

    // What display/layout and display/watch answer; a new one takes the next generation. Nil answers as a greeter does.
    public var desktopLayout: DesktopLayout? {
        get { state.withLock { $0.desktopLayout } }
        set {
            state.withLock { state in
                let generation = (state.desktopLayout?.generation ?? 0) + 1
                state.desktopLayout = newValue.map { layout in
                    var layout = layout
                    layout.generation = generation
                    return layout
                }
            }
        }
    }

    // What display/layout and display/watch throw instead, as a desktop the agent can't read.
    public var desktopLayoutRefusal: ServiceError? {
        get { state.withLock { $0.desktopLayoutRefusal } }
        set { state.withLock { $0.desktopLayoutRefusal = newValue } }
    }

    // Each display/arrange's places, in order.
    public var arrangements: [[DesktopPlace]] {
        state.withLock { $0.arrangements }
    }

    // display/arrange answers with the layout as it was, as a desktop that keeps its own.
    public var keepsItsLayout: Bool {
        get { state.withLock { $0.keepsItsLayout } }
        set { state.withLock { $0.keepsItsLayout = newValue } }
    }

    // display/arrange refuses a layout wider than this, as X11's screen of at most 8192 pixels does.
    public var widestLayout: Int? {
        get { state.withLock { $0.widestLayout } }
        set { state.withLock { $0.widestLayout = newValue } }
    }

    public var layoutWatches: Int {
        state.withLock { $0.layoutWatches }
    }

    // The mode Windows shows, which a machine's display shows too; nil before display/set.
    public var shownDisplay: (width: Int, height: Int)? {
        get { state.withLock { $0.shownDisplay } }
        set { state.withLock { $0.shownDisplay = newValue } }
    }

    public var shownDisplays: [Int: (width: Int, height: Int)] {
        state.withLock { $0.shownDisplays }
    }

    // False for a system without display/set, as Linux and macOS are.
    public var hasDisplaySet: Bool {
        get { state.withLock { $0.hasDisplaySet } }
        set { state.withLock { $0.hasDisplaySet = newValue } }
    }

    // display/set does not answer until it is cancelled.
    public var displaySetHangs: Bool {
        get { state.withLock { $0.displaySetHangs } }
        set { state.withLock { $0.displaySetHangs = newValue } }
    }

    // What display/set answers with instead of setting the mode, as an agent's own error.
    public var displaySetRefusal: ServiceError? {
        get { state.withLock { $0.displaySetRefusal } }
        set { state.withLock { $0.displaySetRefusal = newValue } }
    }

    // Windows answers display/set, but the display keeps the size it shows.
    public var displayKeepsItsSize: Bool {
        get { state.withLock { $0.displayKeepsItsSize } }
        set { state.withLock { $0.displayKeepsItsSize = newValue } }
    }

    // A Linux desktop answers display/set with this mode instead of the size, as Xfce that does not take it (ADR-0136).
    public var keptLinuxMode: (width: Int, height: Int)? {
        get { state.withLock { $0.keptLinuxMode } }
        set { state.withLock { $0.keptLinuxMode = newValue } }
    }

    public var displaysMayShowAnotherSize: [Bool] {
        state.withLock { $0.displaysMayShowAnotherSize }
    }

    public var displayIndices: [Int] {
        state.withLock { $0.displayIndices }
    }

    // display/set answers that a secure desktop shows this many times more, as Windows' welcome screen makes it do for
    // a moment after a sign-in.
    public var desktopRefusals: Int {
        get { state.withLock { $0.desktopRefusals } }
        set { state.withLock { $0.desktopRefusals = newValue } }
    }

    // A user takes the scale display/set last set when they sign in.
    public func signIn(_ user: String) {
        state.withLock { state in
            state.session = GuestSessionState(isGraphical: true, user: user)
            state.sessionScale = state.displayScale
        }
    }

    // Replaces the responder the agent was made with.
    public var responder: Responder? {
        get { state.withLock { $0.responder } }
        set { state.withLock { $0.responder = newValue } }
    }

    // File writes, digests and program starts, in the order the agent took them: "write <path> <offset>",
    // "digest <path>", "start <arguments>".
    public var journal: [String] {
        state.withLock { $0.journal }
    }

    // The `number`th program start from now on loses the connection, and with `restartsGuest` the machine reports a
    // restart of its guest first; each call adds a cut.
    public func cut(atStart number: Int, restartsGuest: Bool) {
        state.withLock { state in
            state.cuts.append((state.startsSeen + number, restartsGuest))
        }
    }

    public func corrupt(writesTo path: String) {
        state.withLock { _ = $0.corrupted.insert(path) }
    }

    public var whenGuestRestarts: (@Sendable () -> Void)? {
        get { state.withLock { $0.whenGuestRestarts } }
        set { state.withLock { $0.whenGuestRestarts = newValue } }
    }

    private func note(_ entry: String) {
        state.withLock { $0.journal.append(entry) }
    }

    public func owner(of path: String) -> String? {
        state.withLock { $0.owners[path] }
    }

    public subscript(file path: String) -> Data? {
        get { state.withLock { $0.files[path] } }
        set { state.withLock { $0.files[path] = newValue } }
    }

    // A program on the desktop needs the account it names, or anyone, signed in at the screen. A start sent again
    // answers for the program the id names and starts none (ADR-0071).
    public func startProcess(_ request: GuestProcessRequest, id: String, again: Bool) async throws
        -> GuestProcessStart
    {
        try await answer("process/start")
        let cut = state.withLock { state -> (atStart: Int, restartsGuest: Bool)? in
            guard !again else { return nil }
            state.startsSeen += 1
            guard let index = state.cuts.firstIndex(where: { $0.atStart == state.startsSeen }) else { return nil }
            return state.cuts.remove(at: index)
        }
        if let cut {
            if cut.restartsGuest {
                whenGuestRestarts?()
            }
            restartAgent()
            try checkConnected()
        }
        if !again {
            note("start " + request.arguments.joined(separator: " "))
        }
        if let reason = state.withLock({ $0.refusedPrograms[request.arguments.first ?? ""] }) {
            throw ServiceError.guestRequestFailed(reason)
        }
        if again {
            return try state.withLock { state in
                guard let record = state.processes[id] else { throw ServiceError.noSuchGuestProcess(id) }
                return GuestProcessStart(process: id, pid: record.pid)
            }
        }
        if request.runsOnDesktop {
            let session = session
            guard let user = session.user, !session.showsLoginScreen else {
                throw ServiceError.guestNotSignedIn(machine: nil, atScreen: nil)
            }
            if let expected = request.user, expected != user {
                throw ServiceError.guestNotSignedIn(machine: nil, atScreen: user)
            }
        }
        let pid = try state.withLock { state in
            guard state.processes[id] == nil else {
                throw ServiceError.guestRequestFailed("process id \(id) is in use")
            }
            state.nextProcess += 1
            state.spawns += 1
            state.started.append(id)
            let pid = UInt32(1000 + state.nextProcess)
            state.processes[id] = Process(request: request, pid: pid, inputClosed: !request.takesInput)
            return pid
        }
        await finishIfReady(id)
        try loseAnswer("process/start")
        return GuestProcessStart(process: id, pid: pid)
    }

    // Takes what it was not given before, from where the program's input ends.
    public func writeInput(
        _ data: Data, at offset: UInt64, closing: Bool, to process: String, waiting wait: Duration
    ) async throws -> UInt64 {
        try await answer("process/input")
        let taken = try state.withLock { state in
            guard var record = state.processes[process] else { throw ServiceError.noSuchGuestProcess(process) }
            let taken = UInt64(record.input.count)
            guard offset <= taken else {
                throw ServiceError.guestRequestFailed("offset \(offset) is beyond the \(taken) bytes taken")
            }
            let end = offset + UInt64(data.count)
            if end > taken {
                guard !record.inputClosed else { throw ServiceError.guestInputClosed }
                record.input.append(data.dropFirst(Int(taken - offset)))
            }
            if closing {
                record.inputClosed = true
            }
            state.processes[process] = record
            return UInt64(record.input.count)
        }
        await finishIfReady(process)
        try loseAnswer("process/input")
        return taken
    }

    // A command run to its end through the agent's process methods, as a follower runs one.
    public func run(_ command: GuestCommand) async throws -> GuestCommandResult {
        let started = try await startProcess(command.process, id: GuestProcessID.makeProcess(), again: false)
        let channel = AgentProcessChannel(agent: self, process: started.process)
        let result = try await channel.complete(input: command.standardInput, outputLimit: command.outputLimit)
        await channel.releaseWhenAnswered()
        return result
    }

    // Ends a program that runs until it is told, with what it wrote.
    public func end(_ process: String, exitCode: Int32, output: Data = Data()) {
        state.withLock { state in
            state.processes[process]?.outputs[.standardOutput, default: Data()].append(output)
            state.processes[process]?.exit = GuestProcessState(isRunning: false, exitCode: exitCode)
        }
    }

    // Adds to what a running program wrote.
    public func write(_ output: Data, from process: String) {
        state.withLock { $0.processes[process]?.outputs[.standardOutput, default: Data()].append(output) }
    }

    // The ids of the programs started, in order.
    public var startedProcesses: [String] {
        state.withLock { $0.started }
    }

    // The request a program the agent holds was started with.
    public func request(of process: String) -> GuestProcessRequest? {
        state.withLock { $0.processes[process]?.request }
    }

    // How many programs started; a start sent again starts none.
    public var spawns: Int {
        state.withLock { $0.spawns }
    }

    public var lastHeard: SuspendingClock.Instant? {
        state.withLock { $0.lastHeard }
    }

    public var answering: Answering {
        get { state.withLock { $0.answering } }
        set {
            let held = state.withLock { state in
                state.answering = newValue
                guard newValue != .silent else { return [CheckedContinuation<Void, Never>]() }
                defer { state.heldAnswers = [:] }
                return Array(state.heldAnswers.values)
            }
            for answer in held {
                answer.resume()
            }
        }
    }

    public func answerAgain() {
        answering = .atOnce
    }

    // The answers held while silent go, and the agent stays silent.
    public func answerHeld() {
        let held = state.withLock { state in
            defer { state.heldAnswers = [:] }
            return Array(state.heldAnswers.values)
        }
        for answer in held {
            answer.resume()
        }
    }

    // How many requests wait now for `answerHeld()` or `answerAgain()`.
    public var heldAnswers: Int {
        state.withLock { $0.heldAnswers.count }
    }

    // The methods of the requests that came while the agent was silent.
    public var sentWhileSilent: [String] {
        state.withLock { $0.sentWhileSilent }
    }

    public var mostHeartbeatsInFlight: Int {
        state.withLock { $0.mostHeartbeatsInFlight }
    }

    // The next `count` answers of `method` are lost after the agent did the work, as when the connection drops.
    public func loseAnswers(of method: String, count: Int = 1) {
        state.withLock { $0.losesAnswers[method, default: 0] += count }
    }

    // A new agent, as after its restart: it holds no program and no tunnel, and the host connects again.
    public func restartAgent() {
        state.withLock { state in
            state.processes = [:]
            state.connected = false
        }
        tunnels.forgetAll()
    }

    // Each request waits for the agent's answer, as the scripted agent gives it, and is heard when it answers.
    func answer(_ method: String) async throws {
        try checkConnected()
        let answering = state.withLock { state in
            if state.answering == .silent {
                state.sentWhileSilent.append(method)
            }
            return state.answering
        }
        switch answering {
        case .atOnce:
            break
        case .late(let delay):
            try await clock.sleep(for: delay)
        case .silent:
            // A request the host gives up on ends, as the channel abandons it.
            let token = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let waits = state.withLock { state in
                        let waits = state.answering == .silent && !Task.isCancelled
                        if waits { state.heldAnswers[token] = continuation }
                        return waits
                    }
                    if !waits { continuation.resume() }
                }
            } onCancel: {
                state.withLock { $0.heldAnswers.removeValue(forKey: token) }?.resume()
            }
            try Task.checkCancellation()
        }
        try checkConnected()
        state.withLock { state in
            state.lastHeard = .now
            state.answered.append(method)
        }
    }

    // The methods the agent answered, in order.
    public var answered: [String] {
        state.withLock { $0.answered }
    }

    public var infoRequests: Int {
        answered.filter { $0 == "guest/info" }.count
    }

    private func loseAnswer(_ method: String) throws {
        let loses = state.withLock { state in
            guard let count = state.losesAnswers[method], count > 0 else { return false }
            state.losesAnswers[method] = count - 1
            return true
        }
        if loses {
            throw ServiceError.guestAgentUnavailable("The agent did not answer \(method) within 1 minute.")
        }
    }

    public func readOutput(
        _ stream: GuestOutputStream, of process: String, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        try await answer("process/output")
        func chunk() throws -> GuestOutputChunk {
            try state.withLock { state in
                guard let record = state.processes[process] else { throw ServiceError.noSuchGuestProcess(process) }
                let output = record.outputs[stream] ?? Data()
                let start = min(Int(offset), output.count)
                let end = min(start + length, output.count)
                return GuestOutputChunk(
                    data: output.subdata(in: start..<end), offset: offset,
                    isEnd: record.exit != nil && end == output.count)
            }
        }
        let first = try chunk()
        guard first.data.isEmpty, !first.isEnd, wait > .zero else { return first }
        try await Task.sleep(for: min(wait, Self.pollInterval))
        return try chunk()
    }

    public func waitForProcess(_ process: String, upTo wait: Duration) async throws -> GuestProcessState {
        try await answer("process/wait")
        func current() throws -> GuestProcessState {
            try state.withLock { state in
                guard let record = state.processes[process] else { throw ServiceError.noSuchGuestProcess(process) }
                return record.exit ?? GuestProcessState(isRunning: true)
            }
        }
        let first = try current()
        guard first.isRunning, wait > .zero else { return first }
        try await Task.sleep(for: min(wait, Self.pollInterval))
        return try current()
    }

    // How long a wait for a running process lasts here, however long the caller would wait.
    static let pollInterval = Duration.milliseconds(2)

    public func signalProcess(_ process: String, with signal: GuestSignal) async throws {
        try await answer("process/signal")
        try state.withLock { state in
            guard state.processes[process] != nil else { throw ServiceError.noSuchGuestProcess(process) }
            state.processes[process]?.signals.append(signal)
            state.signalLog[process, default: []].append(signal)
            if state.processes[process]?.exit == nil {
                state.processes[process]?.exit = GuestProcessState(isRunning: false, signal: 9)
            }
        }
    }

    public func releaseProcess(_ process: String) async throws {
        try await answer("process/release")
        try state.withLock { state in
            guard state.processes.removeValue(forKey: process) != nil else {
                throw ServiceError.noSuchGuestProcess(process)
            }
            state.released.append(process)
        }
    }

    // The process's command runs once its input is complete.
    private func finishIfReady(_ process: String) async {
        guard
            let command = state.withLock({ state -> GuestCommand? in
                guard let record = state.processes[process], record.inputClosed, record.exit == nil else { return nil }
                let request = record.request
                guard !state.endless.contains(request.arguments[0]) else { return nil }
                return GuestCommand(
                    request.arguments, environment: request.environment, workingDirectory: request.workingDirectory,
                    user: request.user, standardInput: request.takesInput ? record.input : nil,
                    timeout: request.timeout ?? GuestCommand.defaultTimeout, runsOnDesktop: request.runsOnDesktop,
                    architecture: request.architecture)
            })
        else { return }
        let result = await (responder ?? respond)(command)
        state.withLock { state in
            state.commands.append(command)
            state.processes[process]?.outputs = [
                .standardOutput: result.standardOutput, .standardError: result.standardError,
            ]
            state.processes[process]?.exit = GuestProcessState(
                isRunning: false, exitCode: result.exitCode, signal: result.signal, timedOut: result.timedOut)
        }
    }

    public func read(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk {
        try await answer("file/read")
        guard let contents = self[file: path] else { throw ServiceError.guestRequestFailed("cannot open \(path)") }
        let start = min(Int(offset), contents.count)
        let end = min(start + length, contents.count)
        return GuestFileChunk(data: contents.subdata(in: start..<end), isEnd: end - start < length)
    }

    public func write(_ chunk: GuestFileWrite) async throws {
        try await answer("file/write")
        note("write \(chunk.path) \(chunk.offset)")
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
            if state.corrupted.contains(chunk.path) {
                contents.append(0)
            }
            state.files[chunk.path] = contents
            if chunk.truncates {
                state.owners[chunk.path] = chunk.owner
            }
        }
    }

    public func status(ofFile path: String) async throws -> GuestFileStatus {
        try await answer("file/stat")
        if let contents = self[file: path] {
            return GuestFileStatus(kind: .file, size: UInt64(contents.count))
        }
        let folder = path.hasSuffix("/") ? path : path + "/"
        guard state.withLock({ $0.files.keys.contains { $0.hasPrefix(folder) } }) else {
            throw ServiceError.guestRequestFailed("cannot stat \(path): No such file or directory")
        }
        return GuestFileStatus(kind: .directory, size: 0)
    }

    public func digest(ofFile path: String) async throws -> GuestFileDigest {
        try await answer("file/digest")
        note("digest \(path)")
        guard let contents = self[file: path] else { throw ServiceError.guestRequestFailed("cannot open \(path)") }
        let hash = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        return GuestFileDigest(size: UInt64(contents.count), sha256: hash)
    }

    // What the guest calls itself.
    public var hostname: String {
        get { state.withLock { $0.hostname } }
        set { state.withLock { $0.hostname = newValue } }
    }

    // The agent refuses to start `program`, as when the guest has no such program.
    public func refuseToStart(_ program: String, because reason: String) {
        state.withLock { $0.refusedPrograms[program] = reason }
    }

    public static let info = GuestInfo(
        hostname: "fake", operatingSystem: "Fake Linux", kernel: "6.12",
        addresses: [GuestAddress(interface: "enp0s1", address: "192.168.64.2")])

    public func info() async throws -> GuestInfo {
        try await answer("guest/info")
        var info = Self.info
        let offset: Duration
        let macTime: @Sendable () -> Date
        (info.hostname, info.sharesRoot, info.addresses, info.operatingSystem, info.kernel, offset, macTime) =
            state.withLock { state in
                (
                    state.hostname, state.sharesRoot, state.addresses, state.operatingSystem, state.kernel,
                    state.clockOffset, state.macTime
                )
            }
        info.time = macTime().addingTimeInterval(offset / .seconds(1))
        return info
    }

    // How far the guest's clock is from the Mac's after a set, as when its own time service moved it.
    public var clockOffset: Duration {
        get { state.withLock { $0.clockOffset } }
        set { state.withLock { $0.clockOffset = newValue } }
    }

    // The Mac's time the guest's clock runs `clockOffset` from, which a test fixes.
    public var macTime: @Sendable () -> Date {
        get { state.withLock { $0.macTime } }
        set { state.withLock { $0.macTime = newValue } }
    }

    // MARK: - Network checks (ADR-0078)

    // What every connection to a target gives.
    public var probeOutcome: NetworkProbe.Outcome {
        get { state.withLock { $0.probeOutcome } }
        set { state.withLock { $0.probeOutcome = newValue } }
    }

    // The targets of each check, once asked.
    public var networkChecks: [[String]] {
        state.withLock { $0.networkChecks }
    }

    public var networkCheckTimeouts: [Duration] {
        state.withLock { $0.networkCheckTimeouts }
    }

    public var networkCheckDurations: [Duration] {
        state.withLock { $0.networkCheckDurations }
    }

    public var networkLookupDelay: Duration {
        get { state.withLock { $0.networkLookupDelay } }
        set { state.withLock { $0.networkLookupDelay = newValue } }
    }

    // The clock its answers' delays, and a network check's lookup delay and duration, pass on; tests move it.
    public var clock: any Clock<Duration> {
        get { state.withLock { $0.clock } }
        set { state.withLock { $0.clock = newValue } }
    }

    private let networkCheckGate = FakeGate()

    // Network checks wait, as in a guest a snapshot holds, while this is true.
    public var holdsNetworkChecks: Bool {
        get { networkCheckGate.isHeld }
        set { networkCheckGate.isHeld = newValue }
    }

    public var heldNetworkChecks: Int {
        networkCheckGate.waiting
    }

    public func checkNetwork(_ targets: [String], lookup: Bool, timeout: Duration) async throws -> NetworkCheck {
        try checkConnected()
        let (delay, clock) = state.withLock {
            $0.networkChecks.append(targets)
            $0.networkCheckTimeouts.append(timeout)
            return ($0.networkLookupDelay, $0.clock)
        }
        let took = try await Self.elapsed(on: clock) {
            try await networkCheckGate.pass()
            if lookup, delay > .zero { try await clock.sleep(for: min(delay, timeout)) }
        }
        return state.withLock { state in
            let lookups =
                delay > timeout
                ? state.lookups.map { NameLookup(server: $0.server, outcome: .timedOut) }
                : state.lookups
            let check = NetworkCheck(
                probes: targets.map { NetworkProbe(target: $0, outcome: state.probeOutcome) },
                lookups: lookup ? lookups : [])
            state.networkCheckDurations.append(took)
            return check
        }
    }

    private static func elapsed(on clock: some Clock<Duration>, _ work: () async throws -> Void) async throws
        -> Duration
    {
        let start = clock.now
        try await work()
        return start.duration(to: clock.now)
    }

    // What the guest reports of its interfaces' addresses.
    public var addresses: [GuestAddress] {
        get { state.withLock { $0.addresses } }
        set { state.withLock { $0.addresses = newValue } }
    }

    // The system info() names, such as "macOS 27.2".
    public var operatingSystem: String {
        get { state.withLock { $0.operatingSystem } }
        set { state.withLock { $0.operatingSystem = newValue } }
    }

    public var kernel: String {
        get { state.withLock { $0.kernel } }
        set { state.withLock { $0.kernel = newValue } }
    }

    // Where Windows mounted the shares, once it has (ADR-0043).
    public var sharesRoot: String? {
        get { state.withLock { $0.sharesRoot } }
        set { state.withLock { $0.sharesRoot = newValue } }
    }

    // Where a Linux or macOS agent mounts the shares (ADR-0082); nil answers as Windows does, with `sharesRoot`.
    public var shareMountPoint: String? {
        get { state.withLock { $0.shareMountPoint } }
        set { state.withLock { $0.shareMountPoint = newValue } }
    }

    public var shareMounts: [(generation: String, names: [String], force: Bool)] {
        state.withLock { $0.shareMounts }
    }

    // While set, something in the guest uses the mount: a forced mount is refused, and a new set is taken by the
    // mount the guest has, which lists it, as the agent does (ADR-0082 point 2).
    public var shareMountInUse: Bool {
        get { state.withLock { $0.shareMountInUse } }
        set { state.withLock { $0.shareMountInUse = newValue } }
    }

    public var shareMountRefusal: ServiceError? {
        get { state.withLock { $0.shareMountRefusal } }
        set { state.withLock { $0.shareMountRefusal = newValue } }
    }

    public var replays: [[ShareReplay]] {
        state.withLock { $0.replays }
    }

    public func mountShares(generation: String, names: [String], force: Bool) async throws -> ShareMount {
        try checkConnected()
        return try state.withLock { state in
            state.shareMounts.append((generation, names, force))
            if let refusal = state.shareMountRefusal { throw refusal }
            guard let point = state.shareMountPoint else {
                return ShareMount(root: state.sharesRoot, mounted: state.sharesRoot != nil, remounted: false)
            }
            var remounted = state.mountedGeneration != nil && (force || state.mountedGeneration != generation)
            if remounted, state.shareMountInUse {
                guard !force else {
                    throw ServiceError.guestRequestFailed(
                        "cannot mount the shares again while something in the guest uses \(point)")
                }
                remounted = false
            }
            state.mountedGeneration = generation
            state.sharesRoot = point
            return ShareMount(root: point, mounted: true, remounted: remounted)
        }
    }

    // MARK: - Disk growth (ADR-0088)

    // The answers to disk/grow in turn, the last one again; without any, the volume fills the disk already.
    public var diskGrowthAnswers: [GuestDiskGrowth] {
        get { state.withLock { $0.diskGrowthAnswers } }
        set { state.withLock { $0.diskGrowthAnswers = newValue } }
    }

    // An error the agent answers disk/grow with, in place of a growth.
    public var diskGrowthRefusal: ServiceError? {
        get { state.withLock { $0.diskGrowthRefusal } }
        set { state.withLock { $0.diskGrowthRefusal = newValue } }
    }

    // The sizes asked for, one per call.
    public var diskGrowths: [UInt64] {
        state.withLock { $0.diskGrowths }
    }

    private let diskGrowthGate = FakeGate()

    // While set, a growth waits, as a guest's tools at work.
    public var holdsDiskGrowths: Bool {
        get { diskGrowthGate.isHeld }
        set { diskGrowthGate.isHeld = newValue }
    }

    public var mostDiskGrowthsInFlight: Int {
        state.withLock { $0.mostDiskGrowthsInFlight }
    }

    public static func filling(_ size: UInt64, volume: String = "/") -> GuestDiskGrowth {
        GuestDiskGrowth(
            result: .alreadyFills, diskSize: size, volume: volume, partitionSize: size - (2 << 20),
            volumeSize: size - (3 << 20), volumeFree: size / 2, spaceAfter: 1 << 20)
    }

    public func growDisk(to size: UInt64) async throws -> GuestDiskGrowth {
        try await answer("disk/grow")
        state.withLock { state in
            state.diskGrowths.append(size)
            state.diskGrowthsInFlight += 1
            state.mostDiskGrowthsInFlight = max(state.mostDiskGrowthsInFlight, state.diskGrowthsInFlight)
        }
        defer { state.withLock { $0.diskGrowthsInFlight -= 1 } }
        try await diskGrowthGate.pass()
        try checkConnected()
        return try state.withLock { state in
            if let refusal = state.diskGrowthRefusal { throw refusal }
            guard let first = state.diskGrowthAnswers.first else { return Self.filling(size) }
            if state.diskGrowthAnswers.count > 1 {
                state.diskGrowthAnswers.removeFirst()
            }
            return first
        }
    }

    public func replayShareChanges(_ items: [ShareReplay]) async throws -> ShareReplayResult {
        try checkConnected()
        return state.withLock { state in
            state.replays.append(items)
            let writable = items.filter { !$0.readOnly }.count
            return ShareReplayResult(
                replayed: writable, unchanged: items.count - writable, fresh: state.replaysFresh)
        }
    }

    // What the window at a drop's point does with the files.
    public var dropEffect: DropEffect {
        get { state.withLock { $0.dropEffect } }
        set { state.withLock { $0.dropEffect = newValue } }
    }

    // What the helper answers a drop with in place of an effect, as for a file it cannot see.
    public var dropRefusal: ServiceError? {
        get { state.withLock { $0.dropRefusal } }
        set { state.withLock { $0.dropRefusal = newValue } }
    }

    public var drops: [(paths: [String], point: DisplayPoint)] {
        state.withLock { $0.drops }
    }

    private let dropGate = FakeGate()

    // While set, a drop waits, as in a guest whose vCPUs are held; `heldDrops` counts those that came meanwhile.
    public var holdsDrops: Bool {
        get { dropGate.isHeld }
        set { dropGate.isHeld = newValue }
    }

    public var heldDrops: Int {
        state.withLock { $0.heldDrops }
    }

    public func dropFiles(_ paths: [String], at point: DisplayPoint) async throws -> DropEffect {
        try checkConnected()
        if holdsDrops {
            state.withLock { $0.heldDrops += 1 }
            try await dropGate.pass()
        }
        return try state.withLock { state in
            _ = try Self.clipboardUser(of: state.session)
            if let refusal = state.dropRefusal { throw refusal }
            state.drops.append((paths, point))
            return state.dropEffect
        }
    }

    // The files of the user's drag in the guest, which the next take hands over once.
    public var dragged: [GuestDraggedFile] {
        get { state.withLock { $0.dragged } }
        set { state.withLock { $0.dragged = newValue } }
    }

    public var takes: [DisplayPoint] {
        state.withLock { $0.takes }
    }

    public func takeDraggedFiles(at point: DisplayPoint) async throws -> [GuestDraggedFile] {
        try checkConnected()
        return try state.withLock { state in
            _ = try Self.clipboardUser(of: state.session)
            state.takes.append(point)
            defer { state.dragged = [] }
            return state.dragged
        }
    }

    // How often the host waited for the helper's window, which fails while `readyFails` is set, as when no window
    // showed.
    public var readies: Int {
        state.withLock { $0.readies }
    }

    public var readyFails: Bool {
        get { state.withLock { $0.readyFails } }
        set { state.withLock { $0.readyFails = newValue } }
    }

    public func dragWindowReady() async throws {
        try checkConnected()
        try state.withLock { state in
            state.readies += 1
            if state.readyFails {
                throw ServiceError.guestRequestFailed("no window of the helper waits for the host's pointer")
            }
        }
    }

    private let sessionStateGate = FakeGate()

    // While set, session/state waits, as in an agent that does not answer.
    public var holdsSessionState: Bool {
        get { sessionStateGate.isHeld }
        set { sessionStateGate.isHeld = newValue }
    }

    public func sessionState() async throws -> GuestSessionState {
        try await answer("session/state")
        try await sessionStateGate.pass()
        return session
    }

    // The heartbeat: the host counts how many wait for their answer at once (ADR-0071).
    public func sessionState(within timeout: Duration) async throws -> GuestSessionState {
        state.withLock { state in
            state.heartbeatsInFlight += 1
            state.mostHeartbeatsInFlight = max(state.mostHeartbeatsInFlight, state.heartbeatsInFlight)
        }
        defer { state.withLock { $0.heartbeatsInFlight -= 1 } }
        do {
            return try await withDeadline(timeout) { try await self.sessionState() }
        } catch is DeadlineExceeded {
            throw ServiceError.guestAgentUnavailable("The agent did not answer session/state within \(timeout).")
        }
    }

    // The last answer repeats; `atOnce` answers before the wait ends, as a guest that ignores it.
    public func setLoginFocus(_ answers: [LoginFocus], failure: ServiceError? = nil, atOnce: Bool = false) {
        state.withLock { state in
            state.loginFocusAnswers = answers
            state.loginFocusFailure = failure
            state.loginFocusAtOnce = atOnce
        }
    }

    public var loginFocusWaits: [Duration] {
        state.withLock { $0.loginFocusWaits }
    }

    // As the agent, it answers a password box or a text box at once and anything else at the end of the wait.
    public func loginFocus(waiting wait: Duration) async throws -> LoginFocus {
        try await answer("login/focus")
        let (focus, atOnce) = try state.withLock { state in
            state.loginFocusWaits.append(wait)
            if let failure = state.loginFocusFailure { throw failure }
            guard let focus = state.loginFocusAnswers.first else { return (LoginFocus.nothing, state.loginFocusAtOnce) }
            if state.loginFocusAnswers.count > 1 {
                state.loginFocusAnswers.removeFirst()
            }
            return (focus, state.loginFocusAtOnce)
        }
        if focus != .passwordBox, focus != .textBox, !atOnce {
            try await Task.sleep(for: wait)
        }
        return focus
    }

    public func watchClipboard(after sequence: UInt64?, waiting wait: Duration) async throws -> GuestClipboardState {
        try checkConnected()
        state.withLock { $0.clipboard.watches += 1 }
        let deadline = ContinuousClock.now + wait
        while true {
            let state = try clipboardState()
            if state.sequence != sequence || ContinuousClock.now >= deadline { return state }
            try await Task.sleep(for: min(deadline - ContinuousClock.now, Self.pollInterval))
        }
    }

    public func readClipboard(_ part: ClipboardPart, of clipboardState: GuestClipboardState) async throws
        -> ClipboardContent
    {
        try checkConnected()
        return try state.withLock { state in
            if let refusal = state.clipboard.refusal ?? state.clipboard.readRefusal { throw refusal }
            _ = try Self.clipboardUser(of: state.session)
            guard clipboardState.sequence == state.clipboard.sequence else { throw ServiceError.clipboardChanged }
            state.clipboard.reads.append(part)
            let content = state.clipboard.content
            switch part {
            case .text: return ClipboardContent(text: content.text)
            case .image: return ClipboardContent(image: content.image)
            case .files: return ClipboardContent(files: content.files)
            }
        }
    }

    public func setClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, concealed: Bool) async throws
        -> UInt64
    {
        try checkConnected()
        let sequence = try state.withLock { state in
            if let refusal = state.clipboard.refusal { throw refusal }
            _ = try Self.clipboardUser(of: state.session)
            state.clipboard.sequence += 1
            state.clipboard.content = content
            state.clipboard.origin = origin
            state.clipboard.concealed = concealed
            state.clipboard.fileBytes = 0
            state.clipboard.fileCount = nil
            state.clipboard.textBytes = nil
            state.clipboard.sets.append(
                FakeClipboard.Set(
                    content: content, origin: origin, concealed: concealed, sequence: state.clipboard.sequence))
            return state.clipboard.sequence
        }
        await withCheckedContinuation { continuation in
            let free = state.withLock { state -> CheckedContinuation<Void, Never>? in
                guard state.clipboard.holdsSets else { return continuation }
                state.clipboard.heldSets.append(continuation)
                return nil
            }
            free?.resume()
        }
        return sequence
    }

    public static let clipboardFolder = "C:\\Users\\me\\AppData\\Local\\Temp\\OSMates Clipboard"

    // Windows keeps the clipboard from the agent while nobody is signed in or the screen is locked.
    private static func clipboardUser(of session: GuestSessionState) throws -> String {
        guard let user = session.user else { throw ServiceError.guestNotSignedIn(machine: nil, atScreen: nil) }
        if session.isLocked == true { throw ServiceError.guestScreenLocked(machine: nil, user: user) }
        return user
    }

    private func clipboardState() throws -> GuestClipboardState {
        try state.withLock { state in
            if let refusal = state.clipboard.refusal ?? state.clipboard.readRefusal { throw refusal }
            let user = try Self.clipboardUser(of: state.session)
            let clipboard = state.clipboard
            let content = clipboard.content
            let digest = { (data: Data) in SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
            return GuestClipboardState(
                sequence: clipboard.sequence, origin: clipboard.origin, isConcealed: clipboard.concealed, user: user,
                folder: clipboard.folder,
                text: content.text.map {
                    let bytes = clipboard.textBytes ?? UInt64($0.utf8.count)
                    return .init(
                        bytes: bytes,
                        digest: bytes <= UInt64(ClipboardLimits.maximumText) ? digest(Data($0.utf8)) : nil)
                },
                image: content.image.map {
                    .init(
                        width: $0.width, height: $0.height,
                        digest: ClipboardLimits.imageFits(width: $0.width, height: $0.height) ? digest($0.png) : nil)
                },
                files: content.files.map { files in
                    let count = clipboard.fileCount ?? files.count
                    return .init(
                        count: count, bytes: clipboard.fileBytes,
                        digest: ClipboardLimits.filesFit(count: count, bytes: clipboard.fileBytes)
                            ? digest(Data(files.joined(separator: "\n").utf8)) : nil)
                })
        }
    }

    private let diskFlushGate = FakeGate()

    // While set, a flush waits, as in a guest whose vCPUs are held.
    public var holdsDiskFlushes: Bool {
        get { diskFlushGate.isHeld }
        set { diskFlushGate.isHeld = newValue }
    }

    public var usbControllersAnswer: [GuestUSBController] {
        get { state.withLock { $0.usbControllersAnswer } }
        set { state.withLock { $0.usbControllersAnswer = newValue } }
    }

    public var usbControllersFailure: ServiceError? {
        get { state.withLock { $0.usbControllersFailure } }
        set { state.withLock { $0.usbControllersFailure = newValue } }
    }

    private let usbControllerGate = FakeGate()

    // While set, the answer waits, as from a slow guest.
    public var holdsUSBControllers: Bool {
        get { usbControllerGate.isHeld }
        set { usbControllerGate.isHeld = newValue }
    }

    public func usbControllers() async throws -> [GuestUSBController] {
        try await answer("usb/controllers")
        try await usbControllerGate.pass()
        return try state.withLock { state in
            if let failure = state.usbControllersFailure { throw failure }
            return state.usbControllersAnswer
        }
    }

    // A state answers locale/get from then on; nil answers with `failure`.
    public func answerLocale(
        _ locale: GuestLocaleState?,
        failure: ServiceError = .guestFeatureUnavailable("the agent reads the locale in macOS guests only"),
        delay: Duration = .zero
    ) {
        state.withLock { state in
            state.locale = locale
            state.localeFailure = failure
            state.localeDelay = delay
        }
    }

    // What locale/set skips as missing in the guest, or the failure it answers with.
    public func answerLocaleSetting(lacking: MacOSLocale.NotSet = MacOSLocale.NotSet(), failure: ServiceError? = nil) {
        state.withLock { state in
            state.localeLacks = lacking
            state.setLocaleFailure = failure
        }
    }

    public var localeRequests: Int {
        state.withLock { $0.localeRequests }
    }

    public var localeSettings: [MacOSLocale] {
        state.withLock { $0.localeSettings }
    }

    public func locale() async throws -> GuestLocaleState {
        try await answer("locale/get")
        let delay = state.withLock { state in
            state.localeRequests += 1
            return state.localeDelay
        }
        if delay > .zero {
            try await clock.sleep(for: delay)
        }
        return try state.withLock { state in
            guard let locale = state.locale else { throw state.localeFailure }
            return locale
        }
    }

    // Sets what the guest has, as the agent's child would, and reads it back.
    public func setLocale(_ locale: MacOSLocale) async throws -> GuestLocaleSetting {
        try await answer("locale/set")
        return try state.withLock { state in
            state.localeSettings.append(locale)
            if let failure = state.setLocaleFailure { throw failure }
            let lacks = state.localeLacks
            let layouts = locale.keyboardLayouts.filter { !lacks.keyboardLayouts.contains($0) }
            let set = GuestLocaleState(
                timeZone: lacks.timeZone == nil ? locale.timeZone : (state.locale?.timeZone ?? "America/Los_Angeles"),
                user: state.locale?.user, languages: locale.languages, locale: locale.locale,
                inputSource: layouts.first, inputSourceKind: .layout, layout: layouts.first,
                keyboardType: state.locale?.keyboardType, keyboardKind: state.locale?.keyboardKind)
            state.locale = set
            return GuestLocaleSetting(state: set, notSet: lacks)
        }
    }

    // A map answers keyboard/layout from then on; nil answers with `failure`.
    public func setKeyboardLayout(
        _ layout: GuestKeyboardLayout?,
        failure: ServiceError = .guestFeatureUnavailable("keyboard/layout is not available here."),
        delay: Duration = .zero
    ) {
        state.withLock { state in
            state.keyboardLayout = layout
            state.keyboardLayoutFailure = failure
            state.keyboardLayoutDelay = delay
        }
    }

    public var keyboardLayoutRequests: Int {
        state.withLock { $0.keyboardLayoutRequests }
    }

    public func keyboardLayout() async throws -> GuestKeyboardLayout {
        try await answer("keyboard/layout")
        let delay = state.withLock { state in
            state.keyboardLayoutRequests += 1
            return state.keyboardLayoutDelay
        }
        if delay > .zero {
            try await clock.sleep(for: delay)
        }
        return try state.withLock { state in
            guard let layout = state.keyboardLayout else { throw state.keyboardLayoutFailure }
            return layout
        }
    }

    public var rosettaRequests: [Bool] {
        state.withLock { $0.rosettaRequests }
    }

    // What rosetta/register throws, such as the guest's reason; nil registers.
    public var rosettaRefusal: ServiceError? {
        get { state.withLock { $0.rosettaRefusal } }
        set { state.withLock { $0.rosettaRefusal = newValue } }
    }

    public var rosettaByGuest: Bool {
        get { state.withLock { $0.rosettaByGuest } }
        set { state.withLock { $0.rosettaByGuest = newValue } }
    }

    public var trustRequests: [GuestTrustRequest] {
        state.withLock { $0.trustRequests }
    }

    // An install's answer from then on, or the failure every trust/set gets.
    public func answerTrust(
        _ answer: GuestTrustState = .trusted, failure: ServiceError? = nil, after delay: Duration = .zero
    ) {
        state.withLock { state in
            state.trustAnswer = answer
            state.trustFailure = failure
            state.trustDelay = delay
        }
    }

    public enum BitLockerRequestKind: Hashable, Sendable {
        case status, suspend, resume
    }

    public var bitLockerVolume: BitLockerStatus {
        get { state.withLock { $0.bitLocker } }
        set { state.withLock { $0.bitLocker = newValue } }
    }

    public var bitLockerRequests: [BitLockerRequest] {
        state.withLock { $0.bitLockerRequests }
    }

    public func failBitLocker(_ kind: BitLockerRequestKind, with error: ServiceError?) {
        state.withLock { $0.bitLockerFailures[kind] = error }
    }

    // A restart uses one restart of a suspension, as Windows counts them; a count of 0 holds until a resume.
    public func restartsWindows() {
        state.withLock { state in
            guard let count = state.bitLocker.suspendCount, count > 0 else { return }
            state.bitLocker.suspendCount = count == 1 ? nil : count - 1
        }
    }

    // Windows restarts once right after the next suspension, which uses one restart of it; later suspensions then
    // fail with `failure`.
    public func restartAfterTheNextSuspension(thenFailingSuspensionsWith failure: ServiceError? = nil) {
        state.withLock { state in
            state.restartsAfterSuspending = true
            state.suspensionFailureAfterRestart = failure
        }
    }

    // What the agent decides, on the volume this fake holds.
    public func bitLocker(_ request: BitLockerRequest) async throws -> BitLockerAnswer {
        let method =
            switch request {
            case .status: "bitlocker/status"
            case .suspend: "bitlocker/suspend"
            case .resume: "bitlocker/resume"
            }
        try await answer(method)
        return try state.withLock { state in
            state.bitLockerRequests.append(request)
            let kind: BitLockerRequestKind =
                switch request {
                case .status: .status
                case .suspend: .suspend
                case .resume: .resume
                }
            if let failure = state.bitLockerFailures[kind] { throw failure }
            let volume = state.bitLocker
            switch request {
            case .status:
                return .status(volume)
            case .resume:
                if volume.present {
                    state.bitLocker.suspendCount = nil
                }
                return .status(state.bitLocker)
            case .suspend(let reboots):
                guard volume.present else { return .notNeeded(.notPresent) }
                if volume.conversion == 0 { return .notNeeded(.notEncrypted) }
                if volume.tpmProtector != true { return .notNeeded(.noTPMProtector) }
                if let count = volume.suspendCount { return .alreadySuspended(reboots: count) }
                state.bitLocker.suspendCount = reboots
                if state.restartsAfterSuspending {
                    state.restartsAfterSuspending = false
                    state.bitLocker.suspendCount = reboots == 1 ? nil : reboots - 1
                    state.bitLockerFailures[.suspend] = state.suspensionFailureAfterRestart
                }
                return .suspended(reboots: reboots)
            }
        }
    }

    public var devices: [GuestDeviceDriver] {
        get { state.withLock { $0.devices } }
        set { state.withLock { $0.devices = newValue } }
    }

    public var driverInstalls: [String] {
        state.withLock { $0.driverInstalls }
    }

    public var deviceDriverReads: Int {
        state.withLock { $0.deviceDriverReads }
    }

    // What an install gives the present devices that match: the published INF and DriverVer's version.
    public func installsDriver(as inf: String, version: String) {
        state.withLock { state in
            state.publishedDriver = inf
            state.installedDriverVersion = version
        }
    }

    public func failDeviceDrivers(with error: ServiceError?) {
        state.withLock { $0.devicesFailure = error }
    }

    public func failDriverInstall(with error: ServiceError?) {
        state.withLock { $0.installFailure = error }
    }

    public var deviceChanges: [String] {
        state.withLock { $0.deviceChanges }
    }

    public func failDeviceStop(with error: ServiceError?) {
        state.withLock { $0.stopFailure = error }
    }

    public func failDeviceStart(with error: ServiceError?) {
        state.withLock { $0.startFailure = error }
    }

    // As CM_Disable_DevNode without CM_DISABLE_PERSIST: the present devices of the ID without a problem get code 22.
    public func stopDevices(matching id: String) async throws -> [String] {
        try await answer("device/stop")
        return try state.withLock { state in
            state.deviceChanges.append("stop \(id)")
            if let failure = state.stopFailure { throw failure }
            var stopped: [String] = []
            for index in state.devices.indices where Self.matches(state.devices[index], id) {
                guard state.devices[index].problem == nil else { continue }
                state.devices[index].problem = Self.disabled
                stopped.append(state.devices[index].instance)
            }
            return stopped
        }
    }

    public func startDevices(matching id: String) async throws -> [String] {
        try await answer("device/start")
        return try state.withLock { state in
            state.deviceChanges.append("start \(id)")
            if let failure = state.startFailure { throw failure }
            var started: [String] = []
            for index in state.devices.indices
            where Self.matches(state.devices[index], id) && state.devices[index].problem == Self.disabled {
                state.devices[index].problem = nil
                started.append(state.devices[index].instance)
            }
            return started
        }
    }

    private static let disabled: UInt32 = 22

    private static func matches(_ device: GuestDeviceDriver, _ id: String) -> Bool {
        device.present && device.instance.lowercased().hasPrefix(id.lowercased())
    }

    public func deviceDrivers(matching id: String) async throws -> [GuestDeviceDriver] {
        try await answer("device/drivers")
        return try state.withLock { state in
            state.deviceDriverReads += 1
            if let failure = state.devicesFailure { throw failure }
            return state.devices.filter { $0.instance.lowercased().hasPrefix(id.lowercased()) }
        }
    }

    // As UpdateDriverForPlugAndPlayDevices with INSTALLFLAG_FORCE: the present devices whose instance starts with the
    // ID take the INF's driver.
    public func installDriver(_ inf: String, on id: String) async throws -> Bool {
        try await answer("device/install")
        return try state.withLock { state in
            state.driverInstalls.append("\(inf) on \(id)")
            if let failure = state.installFailure { throw failure }
            let prefix = id.lowercased() + "\\"
            for index in state.devices.indices
            where state.devices[index].present && state.devices[index].instance.lowercased().hasPrefix(prefix) {
                state.devices[index].inf = state.publishedDriver
                state.devices[index].version = state.installedDriverVersion
                state.devices[index].problem = nil
            }
            return false
        }
    }

    public func setTrust(_ request: GuestTrustRequest) async throws -> GuestTrustState {
        try await answer("trust/set")
        let delay = state.withLock { state in
            state.trustRequests.append(request)
            return state.trustDelay
        }
        if delay > .zero {
            try await clock.sleep(for: delay)
        }
        try checkConnected()
        return try state.withLock { state in
            if let failure = state.trustFailure { throw failure }
            if case .remove = request { return .removed }
            return state.trustAnswer
        }
    }

    // How long the answer takes, as a guest whose virtio-fs mount is slow.
    public var rosettaDelay: Duration {
        get { state.withLock { $0.rosettaDelay } }
        set { state.withLock { $0.rosettaDelay = newValue } }
    }

    public func registerRosetta(again: Bool) async throws -> Bool {
        try await answer("rosetta/register")
        let delay = state.withLock { state in
            state.rosettaRequests.append(again)
            return state.rosettaDelay
        }
        if delay > .zero {
            try await clock.sleep(for: delay)
        }
        try checkConnected()
        return try state.withLock { state in
            if let refusal = state.rosettaRefusal { throw refusal }
            return state.rosettaByGuest
        }
    }

    public func flushDisks() async throws {
        try await answer("disk/flush")
        try await diskFlushGate.pass()
        state.withLock { $0.diskFlushes += 1 }
    }

    public func displayLayout() async throws -> DesktopLayout {
        try checkConnected()
        return try currentLayout()
    }

    private func currentLayout() throws -> DesktopLayout {
        try state.withLock { state in
            if let refusal = state.desktopLayoutRefusal { throw refusal }
            guard let layout = state.desktopLayout else {
                throw ServiceError.guestNotSignedIn(
                    machine: nil, atScreen: nil, reason: "the login screen shows", loginScreen: true)
            }
            return layout
        }
    }

    public func watchDisplayLayout(after generation: UInt64?, waiting wait: Duration) async throws -> DesktopLayout {
        try checkConnected()
        state.withLock { $0.layoutWatches += 1 }
        let deadline = ContinuousClock.now + wait
        while true {
            let layout = try currentLayout()
            if layout.generation != generation || ContinuousClock.now >= deadline {
                return layout
            }
            try await Task.sleep(for: .milliseconds(5))
            try checkConnected()
        }
    }

    public func arrangeDisplays(_ places: [DesktopPlace], primary: Int?, units: DesktopLayout.Units) async throws
        -> DesktopLayout
    {
        try checkConnected()
        try Task.checkCancellation()
        // In one step, as xrandr's: a layout a test sets once it sees the arrangement comes after the arranged one.
        let arranged = try state.withLock { state throws(ServiceError) -> DesktopLayout? in
            state.arrangements.append(places)
            guard !state.keepsItsLayout, state.desktopLayoutRefusal == nil, var layout = state.desktopLayout else {
                return nil
            }
            for place in places {
                guard let index = layout.displays.firstIndex(where: { $0.display == place.display }) else { continue }
                layout.displays[index].x = place.x
                layout.displays[index].y = place.y
            }
            if let widest = state.widestLayout, let bounds = layout.bounds, bounds.width > widest {
                throw .guestRequestFailed("xrandr failed: exit status: 1")
            }
            layout.generation += 1
            state.desktopLayout = layout
            return layout
        }
        return try arranged ?? currentLayout()
    }

    // What the agent answers when Windows refuses the mode with ERROR_ACCESS_DENIED.
    public static let secureDesktop = "no user's desktop is on the screen: a secure desktop shows"

    // Needs a user's desktop at the screen: nobody signed in, the login screen or the elevation prompt refuse it. A
    // Linux desktop answers with the mode it shows at scale 1, as X11 does.
    public func setDisplay(_ display: DisplaySpec, on index: Int, mayShowAnotherSize: Bool) async throws
        -> GuestDisplayState
    {
        try checkConnected()
        state.withLock { state in
            state.displaysMayShowAnotherSize.append(mayShowAnotherSize)
            state.displayIndices.append(index)
        }
        if displaySetHangs {
            try await Task.sleep(for: .seconds(3600))
        }
        if let refusal = displaySetRefusal { throw refusal }
        return try state.withLock { state in
            guard state.hasDisplaySet else { throw ServiceError.guestFeatureUnavailable("no display/set in Linux") }
            guard state.session.user != nil, !state.session.showsLoginScreen else {
                throw ServiceError.guestNotSignedIn(
                    machine: nil, atScreen: nil, reason: "no one is signed in at the screen")
            }
            guard !state.session.dialogs.contains(.elevation) else {
                throw ServiceError.guestNotSignedIn(machine: nil, atScreen: nil, reason: Self.secureDesktop)
            }
            guard state.desktopRefusals == 0 else {
                state.desktopRefusals -= 1
                throw ServiceError.guestNotSignedIn(machine: nil, atScreen: nil, reason: Self.secureDesktop)
            }
            state.displays.append(display)
            if mayShowAnotherSize {
                let mode = state.keptLinuxMode ?? (display.width, display.height)
                if index == 0 {
                    state.shownDisplay = mode
                } else {
                    state.shownDisplays[index] = mode
                }
                return GuestDisplayState(width: mode.width, height: mode.height, dpi: 96, scale: 1)
            }
            if !state.displayKeepsItsSize {
                state.shownDisplay = (display.width, display.height)
            }
            state.displayScale = display.scale
            return GuestDisplayState(
                width: display.width, height: display.height, dpi: 96 * state.sessionScale, scale: display.scale)
        }
    }

    private let clockSettingGate = FakeGate()

    // While set, a clock setting waits, as in a guest whose vCPUs are held.
    public var holdsClockSettings: Bool {
        get { clockSettingGate.isHeld }
        set { clockSettingGate.isHeld = newValue }
    }

    // The next `count` clock settings fail, as when the agent does not answer in time, with the agent's words.
    public func refuseClockSettings(_ count: Int, because reason: String = "The agent did not answer.") {
        state.withLock { state in
            state.refusedClockSettings = count
            state.clockRefusal = reason
        }
    }

    public func setClock(to date: Date) async throws {
        try await answer("clock/set")
        try await clockSettingGate.pass()
        try state.withLock { state in
            if state.refusedClockSettings > 0 {
                state.refusedClockSettings -= 1
                throw ServiceError.guestAgentUnavailable(state.clockRefusal)
            }
            let requests = state.answered.filter { $0 != "session/state" && $0 != "clock/set" }.count
            state.clockSettings.append(ClockSetting(date: date, build: state.identity.build, requestsBefore: requests))
        }
    }

    public var powerOffOutcome: PowerOffOutcome {
        get { state.withLock { $0.powerOffOutcome } }
        set { state.withLock { $0.powerOffOutcome = newValue } }
    }

    public var powerOffs: Int {
        state.withLock { $0.powerOffs }
    }

    // What the guest's power-off does to its machine, whose stop event comes after the given time.
    public var whenPoweredOff: (@Sendable (Duration) -> Void)? {
        get { state.withLock { $0.whenPoweredOff } }
        set { state.withLock { $0.whenPoweredOff = newValue } }
    }

    public func powerOff() async throws {
        try checkConnected()
        let (outcome, poweredOff) = state.withLock { state in
            state.powerOffs += 1
            return (state.powerOffOutcome, state.whenPoweredOff)
        }
        switch outcome {
        case .powersOff:
            poweredOff?(.zero)
        case .refused(let reason):
            throw ServiceError.guestRequestFailed(reason)
        case .unavailable:
            throw ServiceError.guestFeatureUnavailable("the agent leaves Linux's shutdown to the power button")
        case .hangs:
            let token = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let waits = state.withLock { state in
                        let waits = state.connected && !Task.isCancelled
                        if waits { state.hungPowerOffs[token] = continuation }
                        return waits
                    }
                    if !waits { continuation.resume() }
                }
            } onCancel: {
                state.withLock { $0.hungPowerOffs.removeValue(forKey: token) }?.resume()
            }
            try Task.checkCancellation()
            try checkConnected()
        case .ignored:
            break
        case .powersOffUnanswered:
            poweredOff?(.milliseconds(100))
            disconnect()
            throw ServiceError.guestAgentUnavailable("The connection is closed.")
        }
    }

    // MARK: - Accessibility (ADR-0058, ADR-0146)

    // The tree the agent answers, with the display size of each answer in turn, the last for every later one.
    public var accessibilityTree: AccessibilityTree {
        get { state.withLock { $0.accessibility.tree } }
        set { state.withLock { $0.accessibility.tree = newValue } }
    }

    public var accessibilityDisplays: [(width: Int, height: Int)] {
        get { state.withLock { $0.accessibility.displays } }
        set { state.withLock { $0.accessibility.displays = newValue } }
    }

    // What an action answers, by its kind; one not set is an invoke with nothing to compare.
    public var actionResults: [ElementActionKind: ElementActionResult] {
        get { state.withLock { $0.accessibility.results } }
        set { state.withLock { $0.accessibility.results = newValue } }
    }

    // A Linux Wayland desktop that does not say where its windows are: the tree comes without a display or boxes, and
    // takes the size the worker shows (ADR-0146).
    public var accessibilityWithoutPositions: Bool {
        get { state.withLock { $0.accessibility.withoutPositions } }
        set { state.withLock { $0.accessibility.withoutPositions = newValue } }
    }

    // Both methods answer this, as -32007 in a Linux guest without a desktop, -32008 while a prompt shows, or -32011
    // before macOS allows OSMates Agent.
    public var accessibilityRefusal: ServiceError? {
        get { state.withLock { $0.accessibility.refusal } }
        set { state.withLock { $0.accessibility.refusal = newValue } }
    }

    // While set, an act waits, as for a provider that takes its time.
    public var holdsActs: Bool {
        get { state.withLock { $0.accessibility.holdsActs } }
        set {
            let released: [CheckedContinuation<Void, Never>] = state.withLock { state in
                state.accessibility.holdsActs = newValue
                guard !newValue else { return [] }
                defer { state.accessibility.held = [] }
                return state.accessibility.held
            }
            for continuation in released {
                continuation.resume()
            }
        }
    }

    public var heldActs: Int {
        state.withLock { $0.accessibility.heldCount }
    }

    public var treeRequests: [(request: AccessibilityTreeRequest, epoch: UInt64)] {
        state.withLock { $0.accessibility.trees }
    }

    public var acts: [(action: ElementAction, epoch: UInt64)] {
        state.withLock { $0.accessibility.acts }
    }

    public func accessibilityTree(
        _ request: AccessibilityTreeRequest, epoch: UInt64, display shown: (width: Int, height: Int)?
    ) async throws -> AccessibilityTree {
        try checkConnected()
        return try state.withLock { state in
            if let refusal = state.accessibility.refusal { throw refusal }
            state.accessibility.trees.append((request, epoch))
            state.accessibility.epoch = epoch
            var tree = state.accessibility.tree.listing(for: request)
            if state.accessibility.withoutPositions {
                guard let shown else { throw ServiceError.elementsWithoutAScreen }
                (tree.displayWidth, tree.displayHeight) = shown
                for index in tree.elements.indices {
                    tree.elements[index].box = nil
                }
            } else if let display = state.accessibility.displays.first {
                (tree.displayWidth, tree.displayHeight) = display
                if state.accessibility.displays.count > 1 {
                    state.accessibility.displays.removeFirst()
                }
            }
            tree.scope = request.scope == .focused && tree.scope == .screen ? .screen : request.scope
            return tree
        }
    }

    public static let staleReason =
        "it is from another session helper or from before the machine's agent connected again"

    // A ref read under another epoch is stale, as a new connection makes the guest's refs.
    public func act(_ action: ElementAction, epoch: UInt64) async throws -> ElementActionResult {
        try checkConnected()
        try state.withLock { state in
            if let refusal = state.accessibility.refusal { throw refusal }
            state.accessibility.acts.append((action, epoch))
            guard state.accessibility.epoch == epoch else {
                throw ServiceError.staleElement(ref: action.ref, reason: Self.staleReason)
            }
        }
        await withCheckedContinuation { continuation in
            let free = state.withLock { state -> CheckedContinuation<Void, Never>? in
                guard state.accessibility.holdsActs else { return continuation }
                state.accessibility.held.append(continuation)
                state.accessibility.heldCount += 1
                return nil
            }
            free?.resume()
        }
        return state.withLock { state in
            state.accessibility.results[action.kind]
                ?? ElementActionResult(
                    pattern: .invoke, effect: .unknown,
                    element: state.accessibility.tree.elements.first { $0.ref == action.ref })
        }
    }

    // MARK: - Tunnels (ADR-0084)

    // An answer `loseAnswers` names is lost after the agent did the work, as when the connection drops.
    public func openTunnel(_ request: GuestTunnelRequest) async throws -> IPAddress {
        let address = try await tunnels.open(request) { try await answer("tunnel/open") }
        try loseAnswer("tunnel/open")
        return address
    }

    public func sendTunnel(_ data: Data, at offset: UInt64, closing: Bool, to tunnel: String) async throws
        -> GuestTunnelTaken
    {
        let taken = try await tunnels.send(data, at: offset, closing: closing, to: tunnel) {
            try await answer("tunnel/send")
        }
        try loseAnswer("tunnel/send")
        return taken
    }

    public func readTunnel(
        _ tunnel: String, _ transport: ForwardTransport, at offset: UInt64, length: Int, waiting wait: Duration,
        room: Bool
    ) async throws -> GuestTunnelChunk {
        try await tunnels.read(tunnel, at: offset, length: length, waiting: wait, room: room) {
            try await answer("tunnel/read")
        }
    }

    public func closeTunnel(_ tunnel: String, reset: Bool) async throws {
        try await tunnels.close(tunnel, reset: reset) { try await answer("tunnel/close") }
    }

    private func checkConnected() throws {
        guard isConnected else { throw ServiceError.guestAgentUnavailable("The connection is closed.") }
    }
}

extension AccessibilityTree {
    // As the guest walks it: a ref's subtree from depth 0, and an element with children past the depth cut.
    fileprivate func listing(for request: AccessibilityTreeRequest) -> AccessibilityTree {
        guard request.scope == .element || elements.contains(where: { $0.depth > request.maximumDepth }) else {
            return self
        }
        var tree = self
        if request.scope == .element, let start = elements.firstIndex(where: { $0.ref == request.ref }) {
            let top = elements[start].depth
            let end = elements[(start + 1)...].firstIndex { $0.depth <= top } ?? elements.endIndex
            tree.elements = elements[start..<end].map { element in
                var element = element
                element.depth -= top
                return element
            }
        }
        var listed: [AccessibilityElement] = []
        for (index, element) in tree.elements.enumerated() where element.depth <= request.maximumDepth {
            var element = element
            let next = index + 1 < tree.elements.count ? tree.elements[index + 1] : nil
            if element.depth == request.maximumDepth, let next, next.depth > element.depth {
                element.isCut = true
                tree.truncation = tree.truncation ?? .depth
            }
            listed.append(element)
        }
        tree.elements = listed
        tree.listed = listed.count
        tree.walked = max(tree.walked, listed.count)
        return tree
    }
}

// The accessibility tree of a FakeGuestAgent.
struct FakeAccessibility: Sendable {
    var tree = AccessibilityTree(displayWidth: 1920, displayHeight: 1200, scope: .focused, elements: [], walked: 0)
    var displays: [(width: Int, height: Int)] = []
    var results: [ElementActionKind: ElementActionResult] = [:]
    var refusal: ServiceError?
    var withoutPositions = false
    var holdsActs = false
    var held: [CheckedContinuation<Void, Never>] = []
    var heldCount = 0
    var epoch: UInt64?
    var trees: [(AccessibilityTreeRequest, UInt64)] = []
    var acts: [(ElementAction, UInt64)] = []
}

// The guest's clipboard of a FakeGuestAgent.
public struct FakeClipboard: Sendable {
    public struct Set: Equatable, Sendable {
        public var content: ClipboardContent
        public var origin: ClipboardOrigin
        public var concealed: Bool
        public var sequence: UInt64
    }

    var sequence: UInt64 = 1
    var content = ClipboardContent()
    var origin = ClipboardOrigin.guest
    var concealed = false
    var fileBytes: UInt64 = 0
    var fileCount: Int?
    var textBytes: UInt64?
    var sets: [Set] = []
    var reads: [ClipboardPart] = []
    var watches = 0
    var refusal: ServiceError?
    var readRefusal: ServiceError?
    // A set that answers only once released, as a guest busy with it (ADR-0085).
    var holdsSets = false
    var heldSets: [CheckedContinuation<Void, Never>] = []
    var folder = FakeGuestAgent.clipboardFolder
}
