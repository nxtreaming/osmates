import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakeMachineControl: MachineControl {
    // The epoch its display starts in; each other size it shows starts the next (ADR-0108).
    public static let firstEpoch = DisplayEpoch(rawValue: 0x5e0c_9b21)

    private let display: Mutex<DisplaySpec>
    private let image: Screenshot?
    private let state = Mutex<
        (
            performed: [InputAction], screenshots: Int, snapshots: [URL], frame: FrameID, waits: [DisplayWaitRecord],
            frames: [FrameID?], isResizing: Bool
        )
    >(([], 0, [], FrameID(epoch: FakeMachineControl.firstEpoch, number: 1), [], [], false))
    private let reported = Mutex<GuestAgentStatus?>(nil)
    private let checked = Mutex<GuestReadiness?>(
        GuestReadiness(network: .connected, clock: .synced(offset: .milliseconds(0))))
    private let resizes = Mutex<
        (
            requests: [DisplaySpec], displays: [Int], outcomes: [DisplayResizeResult.Outcome],
            guest: GuestDisplayState?
        )
    >(([], [], [], nil))
    private let settings = Mutex<
        (
            applied: [MachineSettingChange], refusal: ServiceError?, stage: ClipboardStage?,
            statusFailure: ServiceError?, delay: Duration, requested: [MachineSettingChange]
        )
    >(([], nil, nil, nil, .zero, []))
    private let unmounted = Mutex<String?>(nil)
    // The run's network as a worker would take a policy: its path decides what a change does (ADR-0086).
    private let egress = Mutex<(status: EgressStatus, policies: [EgressPolicy], revision: Int)>(
        (EgressStatus(policy: .open, path: .direct, run: .direct, pathFollowsPolicy: true), [], 0))
    private let egressAnswer = Mutex<ServiceError?>(nil)
    private let macSoundDevices = Mutex<(output: String, input: String)?>(nil)
    private let reportedSound = Mutex<SoundStatus?>(nil)
    private let soundFailure = Mutex<ServiceError?>(nil)
    // The MCP tool call each screenshot was asked in, which `osmates mcp` sends with its requests (ADR-0098).
    private let tools = Mutex<[AuditToolCall?]>([])
    public let guest: FakeGuestAgent

    public init(
        display: DisplaySpec = DisplaySpec(width: 1024, height: 768),
        screenshot: Screenshot? = nil,
        guest: FakeGuestAgent = FakeGuestAgent()
    ) {
        self.display = Mutex(display)
        image = screenshot
        self.guest = guest
    }

    public var performed: [InputAction] {
        state.withLock { $0.performed }
    }

    public var screenshots: Int {
        state.withLock { $0.screenshots }
    }

    private let pictures = Mutex<(sizes: [Int?], displayStates: Int, failure: (any Error)?)>(([], 0, nil))

    // The maximum sizes screenshots were asked at, nil for a full-size one.
    public var screenshotSizes: [Int?] {
        pictures.withLock { $0.sizes }
    }

    public var displayStateReads: Int {
        pictures.withLock { $0.displayStates }
    }

    public func failScreenshots(with error: (any Error)?) {
        pictures.withLock { $0.failure = error }
    }

    private let held = Mutex<(holds: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    // Screenshots wait until `releaseScreenshots()`, cancelled or not, as a worker that does not answer leaves them.
    public func holdScreenshots() {
        held.withLock { $0.holds = true }
    }

    // Screenshots that wait for `releaseScreenshots()`.
    public var screenshotsHeld: Int {
        held.withLock { $0.waiting.count }
    }

    public func releaseScreenshots() {
        let waiting = held.withLock { held in
            held.holds = false
            defer { held.waiting = [] }
            return held.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    public var screenshotTools: [AuditToolCall?] {
        tools.withLock { $0 }
    }

    // The displays screenshots, states and waits asked for, in order (ADR-0188).
    public var askedDisplays: [Int] {
        asked.withLock { $0 }
    }

    private let asked = Mutex<[Int]>([])

    // A sized screenshot keeps the display's proportions within the size; every display shows the same.
    public func screenshot(display index: Int, maxPixelSize: Int?) async throws -> Screenshot {
        asked.withLock { $0.append(index) }
        tools.withLock { $0.append(AuditContext.tool) }
        await pass("screenshot")
        await withCheckedContinuation { continuation in
            let waits = held.withLock { held in
                if held.holds { held.waiting.append(continuation) }
                return held.holds
            }
            if !waits { continuation.resume() }
        }
        try pictures.withLock { pictures in
            if let failure = pictures.failure { throw failure }
            pictures.sizes.append(maxPixelSize)
        }
        let frame = state.withLock { state in
            state.screenshots += 1
            return state.frame
        }
        let display = display.withLock { $0 }
        if var image {
            image.frame = maxPixelSize == nil ? frame : nil
            image.display = index == 0 ? nil : index
            return image
        }
        let size: (width: Int, height: Int) =
            maxPixelSize.map { MachineThumbnail.fitted(width: display.width, height: display.height, maxPixelSize: $0) }
            ?? (display.width, display.height)
        return Screenshot(
            png: Self.png, width: size.width, height: size.height, frame: maxPixelSize == nil ? frame : nil,
            display: index)
    }

    // The bytes of a PNG's signature, which is all a fake picture needs to be told from none.
    public static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    // What the display shows: the size of the last resize the display showed.
    public func displayState(display index: Int) async throws -> DisplayState {
        asked.withLock { $0.append(index) }
        await pass("displayState")
        pictures.withLock { $0.displayStates += 1 }
        return currentState()
    }

    private func currentState() -> DisplayState {
        let display = display.withLock { $0 }
        let (frame, isResizing) = state.withLock { ($0.frame, $0.isResizing) }
        return DisplayState(
            frame: frame, width: display.width, height: display.height, pointer: pointer, undrawn: undrawn,
            isResizing: isResizing)
    }

    // Where the display says the pointer is; nil until a test places it.
    public var pointer: DisplayPoint? {
        get { placed.withLock { $0 } }
        set { placed.withLock { $0 = newValue } }
    }

    private let placed = Mutex<DisplayPoint?>(nil)

    public var frame: FrameID {
        state.withLock { $0.frame }
    }

    // The display shows another size, which starts an epoch, and its start is a frame.
    public func showSize(width: Int, height: Int) {
        display.withLock { $0 = DisplaySpec(width: width, height: height, scale: $0.scale) }
        state.withLock { state in
            state.frame = FrameID(epoch: state.frame.epoch.next(), number: state.frame.number + 1)
        }
    }

    // At the same frame number, so only the epoch tells it from the last.
    public func startEpoch() {
        state.withLock { $0.frame.epoch = $0.frame.epoch.next() }
    }

    // The display shows another size once that many more inputs went, as a person's resize during a call does.
    public func showSize(width: Int, height: Int, afterInputs count: Int) {
        resizeAfter.withLock { $0 = (count, width, height) }
    }

    private let resizeAfter = Mutex<(inputs: Int, width: Int, height: Int)?>(nil)

    // Between two sizes, as while the last drawn frame stands in for a new mode.
    public func beginResize() {
        state.withLock { $0.isResizing = true }
    }

    public func endResize() {
        state.withLock { $0.isResizing = false }
    }

    public var performedFrames: [FrameID?] {
        state.withLock { $0.frames }
    }

    private let drawing = Mutex<(undrawn: String?, refusesInput: Bool)>((nil, false))

    // Why macOS draws nothing of the machine's window, while it does not; input is refused meanwhile when asked to
    // (ADR-0071).
    public var undrawn: String? {
        get { drawing.withLock { $0.undrawn } }
        set { drawing.withLock { $0.undrawn = newValue } }
    }

    public var refusesInputWhileUndrawn: Bool {
        get { drawing.withLock { $0.refusesInput } }
        set { drawing.withLock { $0.refusesInput = newValue } }
    }

    private let hanging = Mutex<(calls: Set<String>, waiting: [String: [CheckedContinuation<Void, Never>]])>(([], [:]))

    // Calls by name that wait until `answer(_:)`, cancelled or not, as a worker that does not answer leaves them.
    public func hang(_ call: String) {
        hanging.withLock { _ = $0.calls.insert(call) }
    }

    public func answer(_ call: String) {
        let waiting = hanging.withLock { hanging in
            hanging.calls.remove(call)
            heldCount(call).set(0)
            return hanging.waiting.removeValue(forKey: call) ?? []
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    // How many calls by that name wait for `answer(_:)` now.
    public func held(_ call: String) -> Int {
        hanging.withLock { $0.waiting[call]?.count ?? 0 }
    }

    private let heldCounts = Mutex<[String: CountWatch]>([:])

    private func heldCount(_ call: String) -> CountWatch {
        heldCounts.withLock { counts in
            if let count = counts[call] { return count }
            let count = CountWatch()
            counts[call] = count
            return count
        }
    }

    // Returns once `count` calls by that name wait for `answer(_:)`, as they come: false only when the test's time
    // limit or its cancel ended the wait.
    public func untilHeld(_ call: String, _ count: Int) async -> Bool {
        await heldCount(call).until { $0 == count }
    }

    private func pass(_ call: String) async {
        while hanging.withLock({ $0.calls.contains(call) }) {
            await withCheckedContinuation { continuation in
                let waits = hanging.withLock { hanging in
                    if hanging.calls.contains(call) {
                        hanging.waiting[call, default: []].append(continuation)
                        heldCount(call).set(hanging.waiting[call]?.count ?? 0)
                    }
                    return hanging.calls.contains(call)
                }
                if !waits { continuation.resume() }
            }
        }
    }

    private let agentWaits = Mutex<
        (silence: GuestSilence?, lost: String?, sinceWrite: Duration?, silentSince: ContinuousClock.Instant?)
    >((nil, nil, nil, nil))

    // How long ago the guest last wrote to its disks, as an answering agent's wait reports it.
    public var sinceWrite: Duration? {
        get { agentWaits.withLock { $0.sinceWrite } }
        set { agentWaits.withLock { $0.sinceWrite = newValue } }
    }

    // What the guest does while its agent does not answer; nil while it answers.
    public var agentSilence: GuestSilence? {
        get { agentWaits.withLock { $0.silence } }
        set { agentWaits.withLock { $0.silence = newValue } }
    }

    public var lostReason: String? {
        get { agentWaits.withLock { $0.lost } }
        set { agentWaits.withLock { $0.lost = newValue } }
    }

    // From then on the agent answers nothing and the guest writes nothing, and a wait for the agent lasts its time.
    public var agentSilentSince: ContinuousClock.Instant? {
        get { agentWaits.withLock { $0.silentSince } }
        set { agentWaits.withLock { $0.silentSince = newValue } }
    }

    // What the worker answers waits for the agent with, as for a machine the host holds (ADR-0073 point 2).
    public var agentWaitRefusal: ServiceError? {
        get { agentRefusal.withLock { $0 } }
        set { agentRefusal.withLock { $0 = newValue } }
    }

    private let agentRefusal = Mutex<ServiceError?>(nil)

    private let agentWaitHook = Mutex<@Sendable () -> Void>({})

    // What the guest does at each wait for its agent, before the wait answers, as a clone that sets up its devices
    // and then shows its login screen.
    public var onAgentWait: @Sendable () -> Void {
        get { agentWaitHook.withLock { $0 } }
        set { agentWaitHook.withLock { $0 = newValue } }
    }

    public func waitForAgent(upTo wait: Duration) async throws -> GuestAgentWait {
        await pass("waitForAgent")
        agentWaitHook.withLock { $0 }()
        if let refusal = agentWaitRefusal { throw refusal }
        if let since = agentSilentSince {
            try await Task.sleep(for: wait)
            let silent = ContinuousClock.now - since
            return GuestAgentWait(
                agent: nil, silence: GuestSilence(agentSilentFor: silent, quietFor: silent, answeredSinceStart: true))
        }
        if let silence = agentSilence {
            try await Task.sleep(for: min(wait, .milliseconds(20)))
            return GuestAgentWait(agent: nil, silence: silence)
        }
        return GuestAgentWait(
            agent: guest.identity,
            silence: GuestSilence(
                agentSilentFor: .zero, sinceWrite: sinceWrite, quietFor: .zero, answeredSinceStart: true))
    }

    // A wait, and how many actions had been performed when it began.
    public struct DisplayWaitRecord: Equatable, Sendable {
        public var condition: DisplayCondition
        public var afterActions: Int

        public init(condition: DisplayCondition, afterActions: Int) {
            self.condition = condition
            self.afterActions = afterActions
        }
    }

    public var displayWaits: [DisplayWaitRecord] {
        state.withLock { $0.waits }
    }

    // Every input changes the screen. Nothing is seen of a display macOS does not draw.
    public func waitForDisplay(_ condition: DisplayCondition, timeout: Duration, display index: Int) async throws
        -> DisplayWait
    {
        state.withLock { $0.waits.append(DisplayWaitRecord(condition: condition, afterActions: $0.performed.count)) }
        let current = try await displayState(display: index)
        guard current.undrawn == nil else { return DisplayWait(state: current, isSatisfied: false) }
        switch condition {
        case .changed(let frame): return DisplayWait(state: current, isSatisfied: current.frame.changed(since: frame))
        case .stable: return DisplayWait(state: current, isSatisfied: true)
        }
    }

    private let callers = Mutex<(performers: [InputCaller], ended: [InputCaller], windowShows: Int)>(([], [], 0))

    // The caller of each perform, in order.
    public var performers: [InputCaller] {
        callers.withLock { $0.performers }
    }

    public var endedCallers: [InputCaller] {
        callers.withLock { $0.ended }
    }

    public var windowShows: Int {
        callers.withLock { $0.windowShows }
    }

    public func callerEnded(_ caller: InputCaller) async throws {
        callers.withLock { $0.ended.append(caller) }
        await pass("callerEnded")
    }

    public func showWindow() async throws {
        callers.withLock { $0.windowShows += 1 }
        await pass("showWindow")
    }

    private let typingRefusal = Mutex<TypingRefusal?>(nil)

    public func refuseTyping(_ refusal: TypingRefusal?) {
        typingRefusal.withLock { $0 = refusal }
    }

    // Pasting goes through the guest's clipboard, as the real control does, so a signed-out guest refuses it. Points
    // are checked against what the display shows, and the frame against its epoch, as the worker checks them.
    public func perform(
        _ actions: [InputAction], by caller: InputCaller, origin: InputOrigin, frame: FrameID?
    ) async throws {
        state.withLock { $0.frames.append(frame) }
        callers.withLock { $0.performers.append(caller) }
        control.withLock { $0.origins.append(origin) }
        await pass("perform")
        if refusesInputWhileUndrawn, let undrawn { throw ServiceError.displayNotDrawn(undrawn) }
        let refusal = inputRefusal.withLock { refusal -> ServiceError? in
            if !refusal.inTurn.isEmpty { return refusal.inTurn.removeFirst() }
            guard refusal.after == 0 else {
                refusal.after -= 1
                return nil
            }
            return refusal.error
        }
        if let refusal { throw refusal }
        // As the worker refuses text the guest's layout cannot type, before any key (ADR-0115).
        if actions.contains(where: { if case .type = $0 { true } else { false } }),
            let typing = typingRefusal.withLock({ $0 })
        {
            throw ServiceError.notTypeable(typing)
        }
        let shown = currentState()
        do {
            try InputAction.check(actions, against: frame, shown: shown)
        } catch InputError.frameOutdated(let frame, let width, let height, let isResizing) {
            throw ServiceError.frameOutdated(
                machine: nil, frame: frame, width: width, height: height, isResizing: isResizing)
        }
        do {
            for action in actions {
                try action.validate(width: shown.width, height: shown.height)
            }
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
        for case .paste(let text) in actions {
            _ = try await guest.setClipboard(ClipboardContent(text: text), origin: .host, concealed: false)
        }
        state.withLock { state in
            state.performed.append(contentsOf: actions)
            state.frame.number += 1
        }
        performedHook.withLock { $0 }(actions)
        let resize = resizeAfter.withLock { pending -> (width: Int, height: Int)? in
            guard let waiting = pending else { return nil }
            guard waiting.inputs <= 1 else {
                pending?.inputs -= 1
                return nil
            }
            pending = nil
            return (waiting.width, waiting.height)
        }
        if let resize {
            showSize(width: resize.width, height: resize.height)
        }
    }

    private let control = Mutex<
        (
            origins: [InputOrigin], begun: [ControlState], shown: [ControlState?], messages: [ControlMessage],
            recentInput: Bool
        )
    >(([], [], [], [], false))
    private let inputRefusal = Mutex<(error: ServiceError?, after: Int, inTurn: [ServiceError])>((nil, 0, []))

    // The worker's answer to the inputs after the next `after`, as one whose runner the person's touch stopped
    // (ADR-0085).
    public func refuseInput(with refusal: ServiceError?, after: Int = 0) {
        inputRefusal.withLock { ($0.error, $0.after) = (refusal, after) }
    }

    // The worker's answers to the next inputs, one each, before any `refuseInput(with:after:)` sets.
    public func refuseInput(inTurn refusals: [ServiceError]) {
        inputRefusal.withLock { $0.inTurn = refusals }
    }

    // Who each perform came from, in order.
    public var inputOrigins: [InputOrigin] {
        control.withLock { $0.origins }
    }

    public var begunControls: [ControlState] {
        control.withLock { $0.begun }
    }

    public var shownControls: [ControlState?] {
        control.withLock { $0.shown }
    }

    public enum ControlMessage: Equatable, Sendable {
        case begin(ControlState)
        case show(ControlState?)
    }

    // The leases osmatesd showed, in the order they reached the worker.
    public var controlMessages: [ControlMessage] {
        control.withLock { $0.messages }
    }

    // The window saw the person's input in the last 30 seconds: the next lease starts paused.
    public func personUsedWindowRecently(_ recent: Bool = true) {
        control.withLock { $0.recentInput = recent }
    }

    public func beginControl(_ state: ControlState) async throws -> Bool {
        await pass("beginControl")
        return control.withLock { control in
            control.begun.append(state)
            control.messages.append(.begin(state))
            return control.recentInput
        }
    }

    public func showControl(_ state: ControlState?) async throws {
        await pass("showControl")
        control.withLock { control in
            control.shown.append(state)
            control.messages.append(.show(state))
        }
    }

    public var displayResizes: [DisplaySpec] {
        resizes.withLock { $0.requests }
    }

    // The display each resize named.
    public var resizedDisplays: [Int] {
        resizes.withLock { $0.displays }
    }

    // What the next resizes come to, one each, and what Windows says of its display; then they show.
    public var displayOutcomes: [DisplayResizeResult.Outcome] {
        get { resizes.withLock { $0.outcomes } }
        set { resizes.withLock { $0.outcomes = newValue } }
    }

    public var guestDisplay: GuestDisplayState? {
        get { resizes.withLock { $0.guest } }
        set { resizes.withLock { $0.guest = newValue } }
    }

    public func resizeDisplay(_ display: DisplaySpec, on index: Int) async throws -> DisplayResizeResult {
        let (outcome, guest) = resizes.withLock { resizes in
            resizes.requests.append(display)
            resizes.displays.append(index)
            return (resizes.outcomes.isEmpty ? .shown : resizes.outcomes.removeFirst(), resizes.guest)
        }
        if outcome == .shown, index == 0 {
            let size = self.display.withLock { $0 }
            if size.width != display.width || size.height != display.height {
                showSize(width: display.width, height: display.height)
            }
            self.display.withLock { $0 = display }
        }
        return DisplayResizeResult(display: display, outcome: outcome, guest: guest)
    }

    public var snapshots: [URL] {
        state.withLock { $0.snapshots }
    }

    // What the worker answers the next snapshot with, as for a machine its host holds (ADR-0046).
    public var snapshotRefusal: ServiceError? {
        get { pauses.withLock { $0.snapshotRefusal } }
        set { pauses.withLock { $0.snapshotRefusal = newValue } }
    }

    // What the worker answers snapshots with memory with, as when the volume has no room for it (ADR-0064).
    public var memorySnapshotRefusal: ServiceError? {
        get { memoryRefusal.withLock { $0 } }
        set { memoryRefusal.withLock { $0 = newValue } }
    }

    private let memoryRefusal = Mutex<ServiceError?>(nil)

    public func snapshot(into directory: URL, includingMemory: Bool) async throws -> SnapshotTaken {
        guestOrder.withLock { $0.append("snapshot") }
        await pass("snapshot")
        if let refusal = pauses.withLock({ $0.snapshotRefusal }) { throw refusal }
        if includingMemory, let refusal = memoryRefusal.withLock({ $0 }) { throw refusal }
        state.withLock { $0.snapshots.append(directory) }
        guard !includingMemory else {
            return SnapshotTaken(isWhole: true, networkPath: savedNetworkPath, disc: discDrivesAnswer?.first?.disc)
        }
        return SnapshotTaken(isWhole: (try? await guest.flushDisks()) != nil)
    }

    // The path a snapshot with memory says it was saved on; nil, as a worker that does not know.
    public var savedNetworkPath: SavedNetworkPath? {
        get { savedPath.withLock { $0 } }
        set { savedPath.withLock { $0 = newValue } }
    }

    private let savedPath = Mutex<SavedNetworkPath?>(.direct)

    // An action on an element draws a new frame, as a dialog that opens does.
    public var actsChangeTheScreen: Bool {
        get { acting.withLock { $0 } }
        set { acting.withLock { $0 = newValue } }
    }

    private let acting = Mutex(false)

    // A worker keeps one while its agent stays connected.
    public static let accessibilityEpoch: UInt64 = 0x0123_4567_89ab_cdef

    // The worker's own reads, kept for the fake's life as its epoch is (ADR-0142).
    private let elementReads = Mutex(AccessibilityReads())

    public var elementReadIDs: [String] {
        elementReads.withLock { $0.ids }
    }

    // While `agentSilence` is set, a request that can be sent again answers it after a moment, as the worker's gate
    // does; while `lostReason` is set, it answers that the agent no longer holds the program (ADR-0071).
    public func guest(_ request: GuestRequest) async throws -> GuestReply {
        await pass("guest")
        if request.isRepeatable {
            if let silence = agentSilence {
                try await Task.sleep(for: .milliseconds(10))
                throw ServiceError.guestAgentSilent(silence)
            }
            if let reason = lostReason, !request.isStart {
                throw ServiceError.guestProcessLost(reason)
            }
        }
        switch request {
        case .startProcess(let process, let id, let again):
            return .process(try await guest.startProcess(process, id: id, again: again))
        case .writeInput(let process, let data, let offset, let closing, let wait):
            return .taken(try await guest.writeInput(data, at: offset, closing: closing, to: process, waiting: wait))
        case .readOutput(let process, let stream, let offset, let length, let wait):
            return .output(try await guest.readOutput(stream, of: process, at: offset, length: length, waiting: wait))
        case .waitForProcess(let process, let wait):
            return .processState(try await guest.waitForProcess(process, upTo: wait))
        case .signalProcess(let process, let signal): try await guest.signalProcess(process, with: signal)
        case .releaseProcess(let process): try await guest.releaseProcess(process)
        case .readFile(let path, let offset, let length):
            return .fileChunk(try await guest.read(path, offset: offset, length: length))
        case .writeFile(let chunk): try await guest.write(chunk)
        case .fileStatus(let path): return .fileStatus(try await guest.status(ofFile: path))
        case .fileDigest(let path): return .fileDigest(try await guest.digest(ofFile: path))
        case .info: return .info(try await guest.info())
        case .sessionState: return .session(try await guest.sessionState())
        case .loginFocus(let wait): return .loginFocus(try await guest.loginFocus(waiting: wait))
        case .accessibilityTree(let read):
            let pending = try elementReads.withLock { try $0.begin(read, now: .now) }
            let shown = try await displayState()
            let tree = try await guest.accessibilityTree(
                pending.request, epoch: Self.accessibilityEpoch, display: (shown.width, shown.height))
            return .accessibilityTree(try elementReads.withLock { try $0.finish(pending, tree: tree, now: .now) }.read)
        case .elementAction(let action):
            elementReads.withLock { $0.touch(now: .now) }
            let result = try await guest.act(action, epoch: Self.accessibilityEpoch)
            if actsChangeTheScreen {
                state.withLock { $0.frame.number += 1 }
            }
            return .elementAction(result)
        case .clipboardState:
            let state = try await guest.watchClipboard(after: nil, waiting: .zero)
            return .clipboardState(state.withholding == nil ? state : state.withheld)
        case .readClipboard(let part, let sequence, let offset, let length):
            return .clipboardChunk(try await clipboardChunk(part, of: sequence, at: offset, length: length))
        case .stageClipboard(let number, let offset, let total, let data):
            try settings.withLock { settings in
                if settings.stage?.number != number {
                    settings.stage = try ClipboardStage(number: number, total: total)
                }
                try settings.stage?.write(data, at: offset)
            }
        case .setClipboard(let set):
            let stage = settings.withLock { settings in
                defer { settings.stage = nil }
                return settings.stage
            }
            let bytes = { (range: ClipboardRange) in try stage?.bytes(range) ?? Data() }
            var content = ClipboardContent(files: set.files)
            content.text = try set.text.map { String(decoding: try bytes($0), as: UTF8.self) }
            content.image = try set.png.map { try ClipboardImage(png: try bytes($0)) }
            return .clipboardSequence(
                try await guest.setClipboard(content, origin: set.origin, concealed: set.isConcealed))
        }
        return .done
    }

    private func clipboardChunk(_ part: ClipboardPart, of sequence: UInt64, at offset: UInt64, length: Int)
        async throws -> ClipboardChunk
    {
        let state = try await guest.watchClipboard(after: nil, waiting: .zero)
        guard state.sequence == sequence else { throw ServiceError.clipboardChanged }
        if let reason = state.withholding { throw ServiceError.clipboardWithheld(reason) }
        let content = try await guest.readClipboard(part, of: state)
        guard let data = ClipboardEncoding.data(of: part, in: content), let digest = state.digest(of: part) else {
            throw ServiceError.clipboardLeftOut("no \(part.rawValue)")
        }
        let start = min(Int(offset), data.count)
        return ClipboardChunk(
            total: UInt64(data.count), digest: digest, data: data.subdata(in: start..<min(start + length, data.count)))
    }

    // What a worker reports while it updates the agent or refuses it; otherwise the guest answers.
    public var reportedAgentStatus: GuestAgentStatus? {
        get { reported.withLock { $0 } }
        set { reported.withLock { $0 = newValue } }
    }

    // The worker's check of the guest's network and clock; nil while it has none yet (ADR-0078).
    public var readiness: GuestReadiness? {
        get { checked.withLock { $0 } }
        set { checked.withLock { $0 = newValue } }
    }

    // What a worker reports of its guest, as a fixture sets it at once with `report(_:)` (ADR-0102).
    public struct WorkerState: Sendable {
        public var agentStatus: GuestAgentStatus
        public var clipboardStatus: ClipboardStatus
        public var shares: [ShareStatus]
        public var forwards: [ForwardStatus]
        public var log: String

        public init(
            agentStatus: GuestAgentStatus, clipboardStatus: ClipboardStatus, shares: [ShareStatus],
            forwards: [ForwardStatus], log: String
        ) {
            self.agentStatus = agentStatus
            self.clipboardStatus = clipboardStatus
            self.shares = shares
            self.forwards = forwards
            self.log = log
        }
    }

    public func report(_ state: WorkerState) {
        reportedAgentStatus = state.agentStatus
        reportedClipboardStatus = state.clipboardStatus
        reportedShares = state.shares
        forwardStatuses = state.forwards
        reportedWorkerLog = state.log
    }

    private let workerReport = Mutex<(clipboard: ClipboardStatus?, shares: [ShareStatus]?, log: String?)>(
        (nil, nil, nil))

    // What `clipboardStatus()` answers; without it, the sharing the changes applied so far leave.
    public var reportedClipboardStatus: ClipboardStatus? {
        get { workerReport.withLock { $0.clipboard } }
        set { workerReport.withLock { $0.clipboard = newValue } }
    }

    // What `shares()` answers; without it, the shares the changes applied so far leave.
    public var reportedShares: [ShareStatus]? {
        get { workerReport.withLock { $0.shares } }
        set { workerReport.withLock { $0.shares = newValue } }
    }

    public var reportedWorkerLog: String? {
        get { workerReport.withLock { $0.log } }
        set { workerReport.withLock { $0.log = newValue } }
    }

    public func agentStatus() async -> GuestAgentStatus {
        if let reported = reportedAgentStatus {
            return reported
        }
        return GuestAgentStatus(
            identity: guest.identity, guest: try? await guest.info(), session: try? await guest.sessionState(),
            display: guestDisplay, readiness: readiness)
    }

    public func workerLog() async throws -> String {
        await pass("workerLog")
        return reportedWorkerLog ?? "worker log"
    }

    public var appliedChanges: [MachineSettingChange] {
        settings.withLock { $0.applied }
    }

    // What the next change answers with instead of being applied.
    public var settingRefusal: ServiceError? {
        get { settings.withLock { $0.refusal } }
        set { settings.withLock { $0.refusal = newValue } }
    }

    // The clock its delays pass on, which tests move.
    public var clock: any Clock<Duration> {
        get { delayClock.withLock { $0 } }
        set { delayClock.withLock { $0 = newValue } }
    }

    private let delayClock = Mutex<any Clock<Duration>>(ContinuousClock())

    // How long the worker takes to apply a change.
    public var settingDelay: Duration {
        get { settings.withLock { $0.delay } }
        set { settings.withLock { $0.delay = newValue } }
    }

    // The changes the worker was asked for, applied yet or not.
    public var requestedChanges: [MachineSettingChange] {
        settings.withLock { $0.requested }
    }

    public func apply(_ change: MachineSettingChange) async throws {
        let delay = settings.withLock { settings in
            settings.requested.append(change)
            return settings.delay
        }
        try await clock.sleep(for: delay)
        if case .forward(let forward) = change, tunnels.withLock({ $0.busyPorts.contains(forward.key) }) {
            throw ServiceError.forwardUnavailable(
                "127.0.0.1:\(forward.hostPort) (\(forward.transport.rawValue)) is in use on the Mac.")
        }
        try settings.withLock { settings in
            if let refusal = settings.refusal {
                settings.refusal = nil
                throw refusal
            }
            settings.applied.append(change)
        }
    }

    public var appliedEgress: [EgressPolicy] {
        egress.withLock { $0.policies }
    }

    // The run's network as the worker reports it: a test sets its path.
    public var egressRun: EgressStatus {
        get { egress.withLock { $0.status } }
        set { egress.withLock { $0.status = newValue } }
    }

    // What the answer to the next policy change is lost to, the change applied, as over a connection that ended.
    public var lostEgressAnswer: ServiceError? {
        get { egressAnswer.withLock { $0 } }
        set { egressAnswer.withLock { $0 = newValue } }
    }

    // A change that was held arrives as one late over the connection would, after what came meanwhile.
    public func applyEgress(_ policy: EgressPolicy, over revision: Int) async throws -> EgressApplied {
        await pass("applyEgress")
        if let refusal = settings.withLock({ $0.refusal }) {
            settings.withLock { $0.refusal = nil }
            throw refusal
        }
        let applied = try egress.withLock { egress in
            guard egress.revision == revision else { throw ServiceError.egressChangedMeanwhile }
            egress.revision += 1
            egress.policies.append(policy)
            let change = (egress.status.run ?? .direct).after(policy)
            egress.status.policy = policy
            egress.status.run = change.state
            egress.status.restartNeeded = change.applied.restartNeeded
            return change.applied
        }
        let lost = egressAnswer.withLock { answer in
            defer { answer = nil }
            return answer
        }
        if let lost { throw lost }
        return applied
    }

    public func settleEgress() async throws -> AppliedEgress {
        await pass("settleEgress")
        return egress.withLock { egress in
            egress.revision += 1
            return AppliedEgress(policy: egress.status.policy, revision: egress.revision)
        }
    }

    public func egressStatus() async throws -> EgressStatus {
        egress.withLock { $0.status }
    }

    // What asking the worker for its clipboard answers with, as when the worker does not answer.
    public var clipboardStatusFailure: ServiceError? {
        get { settings.withLock { $0.statusFailure } }
        set { settings.withLock { $0.statusFailure = newValue } }
    }

    public func clipboardStatus() async throws -> ClipboardStatus {
        if let failure = clipboardStatusFailure { throw failure }
        if let reported = reportedClipboardStatus { return reported }
        let sharing =
            appliedChanges.reversed().lazy.compactMap { change in
                if case .clipboard(let sharing) = change { sharing } else { nil }
            }.first ?? .off
        return ClipboardStatus(sharing: sharing, channel: sharing == .off ? .off : .ready(user: "me"))
    }

    // What `soundStatus()` answers, as a worker whose microphone settled; without it, what the changes leave.
    public var reportedSoundStatus: SoundStatus? {
        get { reportedSound.withLock { $0 } }
        set { reportedSound.withLock { $0 = newValue } }
    }

    // What asking the worker for its sound throws, as when the worker does not answer.
    public var soundStatusFailure: ServiceError? {
        get { soundFailure.withLock { $0 } }
        set { soundFailure.withLock { $0 = newValue } }
    }

    // The sound the changes applied so far leave an engine machine that started quiet, on the Mac's devices the test
    // names (ADR-0099).
    public func soundStatus() async throws -> SoundStatus? {
        if let failure = soundStatusFailure { throw failure }
        if let reported = reportedSoundStatus { return reported }
        let settings = appliedChanges.reduce(SoundSettings?.none) { $1.applied(to: $0) }
        var status = SoundStatus(settings: settings ?? .quiet)
        if let devices = soundDevices {
            status.output = SoundOutput(frames: 48_000, device: devices.output)
            status.input = SoundInput(frames: 48_000, device: devices.input)
        }
        return status
    }

    // The camera the changes applied so far leave an engine machine that started with it off (ADR-0198).
    public func cameraStatus() async throws -> CameraStatus? {
        let settings = appliedChanges.reduce(CameraSettings?.none) { $1.applied(to: $0) }
        return CameraStatus(settings: settings ?? .off)
    }

    private let videoCalls = Mutex<
        (
            starts: [(file: URL, session: AgentSessionID, limits: VideoLimits)], stops: [AgentSessionID],
            refusal: ServiceError?
        )
    >(([], [], nil))

    // Each video osmatesd started and stopped, in order (ADR-0101 point 13).
    public var videoStarts: [(file: URL, session: AgentSessionID, limits: VideoLimits)] {
        videoCalls.withLock { $0.starts }
    }

    public var videoStops: [AgentSessionID] {
        videoCalls.withLock { $0.stops }
    }

    // What starts throw, as a worker on a Mac without the hardware encoder.
    public func refuseVideos(_ refusal: ServiceError?) {
        videoCalls.withLock { $0.refusal = refusal }
    }

    public func startVideo(into file: URL, session: AgentSessionID, limits: VideoLimits) async throws {
        try videoCalls.withLock { calls in
            if let refusal = calls.refusal { throw refusal }
            calls.starts.append((file, session, limits))
        }
    }

    public func stopVideo(session: AgentSessionID) async throws -> VideoSummary? {
        videoCalls.withLock { calls in
            calls.stops.append(session)
            guard calls.starts.contains(where: { $0.session == session }) else { return nil }
            return VideoSummary(bytes: 1000, frames: 5, duration: 1, width: 1024, height: 768, end: .closed)
        }
    }

    public var soundDevices: (output: String, input: String)? {
        get { macSoundDevices.withLock { $0 } }
        set { macSoundDevices.withLock { $0 = newValue } }
    }

    // Why the guest has not mounted the shares; each served share says it.
    public var sharesUnmounted: String? {
        get { unmounted.withLock { $0 } }
        set { unmounted.withLock { $0 = newValue } }
    }

    private let drives = Mutex<(answer: [DiscDrive]?, asked: Int)>((nil, 0))

    // What the worker answers `discDrives()` with, and the disc a snapshot with memory names; nil, as a worker that does
    // not answer.
    public var discDrivesAnswer: [DiscDrive]? {
        get { drives.withLock { $0.answer } }
        set { drives.withLock { $0.answer = newValue } }
    }

    public var discDrivesAsked: Int {
        drives.withLock { $0.asked }
    }

    public func discDrives() async throws -> [DiscDrive] {
        await pass("discDrives")
        let answer = drives.withLock { drives in
            drives.asked += 1
            return drives.answer
        }
        guard let answer else { throw ServiceError.controlFailed("no answer") }
        return answer
    }

    // A worker's USB devices: what it lists, what an attach throws, and the requests it took (ADR-0191).
    public struct USBWorker: Sendable {
        public var listing: USBDeviceListing?
        public var attachFailure: ServiceError?
        // A refused attach that still remembers the device, as one without the run's USB controller does.
        public var remembersOnFailure = false
        public var attached: [USBDeviceSelector] = []
        public var detached: [USBDeviceSelector] = []

        public init(listing: USBDeviceListing? = nil) {
            self.listing = listing
        }
    }

    private let usbWorker = Mutex(USBWorker())

    public var usb: USBWorker {
        get { usbWorker.withLock { $0 } }
        set { usbWorker.withLock { $0 = newValue } }
    }

    // Without a listing set, nothing is given to OSMates.
    public func usbDevices() async throws -> USBDeviceListing {
        await pass("usbDevices")
        return usb.listing ?? USBDeviceListing(machine: "machine", availability: .ready)
    }

    // The listing's device the selector names goes in and is remembered, unless `attachFailure` says otherwise.
    public func attachUSB(_ device: USBDeviceSelector) async throws -> USBDeviceChange {
        await pass("attachUSB")
        let (change, failure) = usbWorker.withLock { worker -> (USBDeviceChange?, ServiceError?) in
            worker.attached.append(device)
            guard var listing = worker.listing,
                let index = listing.devices.firstIndex(where: { device.matches($0.device) })
            else { return (nil, worker.attachFailure ?? .noSuchUSBDevice(device: device.description, given: [])) }
            var key = listing.devices[index].device.key
            key.name = listing.devices[index].device.displayName
            if worker.attachFailure == nil || worker.remembersOnFailure {
                listing.remembered.removeAll { $0.key.identifies(key) }
                listing.remembered.append(USBRememberedDevice(key: key, present: true))
                listing.devices[index].remembered = true
            }
            if worker.attachFailure == nil {
                listing.devices[index].attached = true
            }
            worker.listing = listing
            return (USBDeviceChange(entry: listing.devices[index], key: key, remembered: true), worker.attachFailure)
        }
        if let failure { throw failure }
        guard let change else { throw ServiceError.controlFailed("no device") }
        return change
    }

    public func detachUSB(_ device: USBDeviceSelector) async throws -> USBDeviceChange {
        await pass("detachUSB")
        let change = usbWorker.withLock { worker -> USBDeviceChange? in
            worker.detached.append(device)
            guard var listing = worker.listing,
                let key = listing.remembered.map(\.key).first(where: device.matches)
                    ?? listing.devices.first(where: { device.matches($0.device) })?.device.key
            else { return nil }
            listing.remembered.removeAll { device.matches($0.key) }
            for index in listing.devices.indices where device.matches(listing.devices[index].device) {
                listing.devices[index].attached = false
                listing.devices[index].remembered = false
            }
            worker.listing = listing
            return USBDeviceChange(
                entry: listing.devices.first { device.matches($0.device) }, key: key, remembered: false)
        }
        guard let change else {
            throw ServiceError.usbDeviceNotRemembered(machine: "machine", device: device.description, remembered: [])
        }
        return change
    }

    // The shares the changes applied so far leave the machine.
    public func shares() async throws -> [ShareStatus] {
        if let reported = reportedShares { return reported }
        let unmounted = sharesUnmounted
        return appliedChanges.reduce([SharedFolder]()) { $1.applied(to: $0) }.map {
            ShareStatus(share: $0, unmounted: unmounted)
        }
    }

    private let activities = Mutex<(result: MachineActivity?, calls: Int)>((nil, 0))

    // What the worker answers `activity()` with.
    public var activityResult: MachineActivity? {
        get { activities.withLock { $0.result } }
        set { activities.withLock { $0.result = newValue } }
    }

    public var activityCalls: Int {
        activities.withLock { $0.calls }
    }

    public func activity() async throws -> MachineActivity? {
        await pass("activity")
        return activities.withLock {
            $0.calls += 1
            return $0.result
        }
    }

    private let memories = Mutex<(result: MachineMemory?, failure: ServiceError?, calls: Int)>((nil, nil, 0))

    // What the worker answers `memory()` with, or the error it throws.
    public var memoryResult: MachineMemory? {
        get { memories.withLock { $0.result } }
        set { memories.withLock { $0.result = newValue } }
    }

    public var memoryFailure: ServiceError? {
        get { memories.withLock { $0.failure } }
        set { memories.withLock { $0.failure = newValue } }
    }

    public var memoryCalls: Int {
        memories.withLock { $0.calls }
    }

    public func memory() async throws -> MachineMemory? {
        await pass("memory")
        let (result, failure) = memories.withLock {
            $0.calls += 1
            return ($0.result, $0.failure)
        }
        if let failure { throw failure }
        return result
    }

    private let shownDisplays = Mutex<MachineDisplays?>(nil)

    // What the worker answers `machineDisplays()` with.
    public var machineDisplaysResult: MachineDisplays? {
        get { shownDisplays.withLock { $0 } }
        set { shownDisplays.withLock { $0 = newValue } }
    }

    public func machineDisplays() async throws -> MachineDisplays? {
        shownDisplays.withLock { $0 }
    }

    // Through the guest's agent, forced, as the runner asks it (ADR-0082).
    public func remountShares() async throws -> ShareMount {
        let shares = try await shares().map(\.share)
        return try await guest.mountShares(
            generation: ShareGeneration.of(shares), names: shares.map(\.name), force: true)
    }

    // In a struct: a Debug build re-wraps a closure in a Mutex's tuple at each withLock.
    private let pauses = Mutex(Pauses())

    private struct Pauses {
        var calls: [String] = []
        var refusal: ServiceError?
        var snapshotRefusal: ServiceError?
        var holdsTheGuest = false
        var onResume: @Sendable () async -> Void = {}
    }

    // "pause" and "resume", in the order the worker was asked.
    public var pauseCalls: [String] {
        pauses.withLock { $0.calls }
    }

    // What the worker answers the next pause or resume with, as a resume of the host's hold.
    public var pauseRefusal: ServiceError? {
        get { pauses.withLock { $0.refusal } }
        set { pauses.withLock { $0.refusal = newValue } }
    }

    // A pause leaves the guest's agent silent until the resume, as a paused guest answers nothing.
    public var pauseHoldsTheGuest: Bool {
        get { pauses.withLock { $0.holdsTheGuest } }
        set { pauses.withLock { $0.holdsTheGuest = newValue } }
    }

    public func pause() async throws {
        if try recordPause("pause") {
            guest.answering = .silent
        }
    }

    private let performedHook = Mutex<@Sendable ([InputAction]) -> Void>({ _ in })

    // What the guest does once actions went in, as a login screen that a password and Return sign in.
    public var onPerform: @Sendable ([InputAction]) -> Void {
        get { performedHook.withLock { $0 } }
        set { performedHook.withLock { $0 = newValue } }
    }

    // What the worker does once a resume lifted the pause, before it answers, as reporting the machine running.
    public var onResume: @Sendable () async -> Void {
        get { pauses.withLock { $0.onResume } }
        set { pauses.withLock { $0.onResume = newValue } }
    }

    public func resume() async throws {
        if try recordPause("resume") {
            guest.answering = .atOnce
        }
        await onResume()
    }

    private func recordPause(_ call: String) throws -> Bool {
        try pauses.withLock { pauses in
            pauses.calls.append(call)
            if let refusal = pauses.refusal {
                pauses.refusal = nil
                throw refusal
            }
            return pauses.holdsTheGuest
        }
    }

    // A struct, as `Stops` below: a tuple's closure is wrapped again at every access.
    private struct PowerOffs {
        var count = 0
        var hangs = false
        var onPowerOff: @Sendable () throws -> Void = {}
    }

    private let powerOffs = Mutex(PowerOffs())

    public var powerOffCount: Int {
        powerOffs.withLock { $0.count }
    }

    // A worker that never answers power-off, as one whose machine is stuck.
    public var powerOffHangs: Bool {
        get { powerOffs.withLock { $0.hangs } }
        set { powerOffs.withLock { $0.hangs = newValue } }
    }

    // What the worker does when asked, as exiting or losing its session; a throw answers with that error.
    public var onPowerOff: @Sendable () throws -> Void {
        get { powerOffs.withLock { $0.onPowerOff } }
        set { powerOffs.withLock { $0.onPowerOff = newValue } }
    }

    private let tunnels = Mutex<
        (statuses: [ForwardStatus]?, streams: [UInt16], refusal: ServiceError?, busyPorts: Set<PortForward.Key>)
    >((nil, [], nil, []))

    // Mac ports the worker cannot bind, as when another program holds them.
    public var busyPorts: Set<PortForward.Key> {
        get { tunnels.withLock { $0.busyPorts } }
        set { tunnels.withLock { $0.busyPorts = newValue } }
    }

    // What `forwards()` answers; without it, the forwards the applied changes leave, listening.
    public var forwardStatuses: [ForwardStatus]? {
        get { tunnels.withLock { $0.statuses } }
        set { tunnels.withLock { $0.statuses = newValue } }
    }

    // The guest ports streams were opened to, in order.
    public var guestStreams: [UInt16] {
        tunnels.withLock { $0.streams }
    }

    public func refuseGuestStreams(with error: ServiceError?) {
        tunnels.withLock { $0.refusal = error }
    }

    public func forwards() async throws -> [ForwardStatus] {
        if let statuses = forwardStatuses { return statuses }
        return appliedChanges.reduce([PortForward]()) { $1.applied(to: $0) }.map {
            ForwardStatus(forward: $0, state: .listening)
        }
    }

    // osmatesd's answers to programs in the guest, and how long the worker takes to hand each on (ADR-0131).
    public let guestAnswers = Mutex<[(GuestHostCallID, GuestHostAnswer)]>([])
    public let guestAnswerDelay = Mutex<Duration>(.zero)
    public let guestAnswerDelivers = Mutex(true)
    // The order in which the worker was asked to answer a program, to stop, to turn off or to snapshot.
    public let guestOrder = Mutex<[String]>([])

    // As the worker's reply through XPC, the delay does not end when the caller is cancelled.
    public func answerGuest(_ id: GuestHostCallID, _ answer: GuestHostAnswer) async throws -> Bool {
        let (delay, clock) = (guestAnswerDelay.withLock { $0 }, clock)
        if delay > .zero {
            await Task { try? await clock.sleep(for: delay) }.value
        }
        guestAnswers.withLock { $0.append((id, answer)) }
        guestOrder.withLock { $0.append("answerGuest") }
        return guestAnswerDelivers.withLock { $0 }
    }

    // The credential routes osmatesd sent, in order, a refusal the next sends meet, and the proxy's records
    // (ADR-0160).
    public let credentialRoutes = Mutex<[CredentialRoutes?]>([])
    public let credentialRoutesRefusal = Mutex<ServiceError?>(nil)
    public let notedEgress = Mutex<[[EgressRecord]]>([])

    public func setCredentialRoutes(_ routes: CredentialRoutes?) async throws {
        if let refusal = credentialRoutesRefusal.withLock({ $0 }) { throw refusal }
        credentialRoutes.withLock { $0.append(routes) }
        guestOrder.withLock { $0.append("setCredentialRoutes") }
    }

    public func noteEgress(_ records: [EgressRecord]) async throws {
        notedEgress.withLock { $0.append(records) }
    }

    // "leave" and "join", in the order osmatesd sent them.
    public let networkMoves = Mutex<[String]>([])
    public let joins = Mutex<[SharedNetworkJoin]>([])
    public let leaveRefusal = Mutex<ServiceError?>(nil)

    public func leaveSharedNetwork() async throws {
        if let refusal = leaveRefusal.withLock({ $0 }) { throw refusal }
        networkMoves.withLock { $0.append("leave") }
    }

    public func joinSharedNetwork(_ join: SharedNetworkJoin) async throws {
        joins.withLock { $0.append(join) }
        networkMoves.withLock { $0.append("join") }
    }

    // As the worker forwards it: to the guest's agent.
    public func setTrust(_ request: GuestTrustRequest) async throws -> GuestTrustState {
        try await guest.setTrust(request)
    }

    public func bitLocker(_ request: BitLockerRequest) async throws -> BitLockerAnswer {
        try await guest.bitLocker(request)
    }

    // Each wait's end in turn, then the agent's answer.
    private let windowsBoots = Mutex<[WindowsBootWait]>([])

    public func endWindowsBoots(_ ends: [WindowsBootWait]) {
        windowsBoots.withLock { $0 = ends }
    }

    public func waitForWindowsBoot(timeout: Duration) async throws -> WindowsBootWait {
        windowsBoots.withLock { $0.isEmpty ? .agentAnswered : $0.removeFirst() }
    }

    // What a worker answers of a Windows machine's apps alone: each request in turn, the state it leaves, a refusal,
    // and the endpoint it hands a launcher (ADR-0249).
    public let seamlessRequests = Mutex<[(on: Bool, opening: String?)]>([])
    public let seamlessEndpoints = Mutex<[(app: String?, opened: Bool)]>([])
    public let seamless = Mutex(SeamlessState(machine: "", on: false, windows: 0, apps: 0))
    public let seamlessRefusal = Mutex<String?>(nil)
    public let seamlessEndpointValue = Mutex<SeamlessEndpoint?>(nil)

    public func setSeamless(_ on: Bool, opening: String?) async throws -> SeamlessState {
        seamlessRequests.withLock { $0.append((on, opening)) }
        let refusal = seamlessRefusal.withLock { $0 }
        return seamless.withLock { state in
            state.on = on && refusal == nil
            state.reason = on ? refusal : nil
            return state
        }
    }

    public func seamlessState() async throws -> SeamlessState {
        seamless.withLock { $0 }
    }

    public func seamlessEndpoint(app: String?, opened: Bool) async throws -> SeamlessEndpoint {
        seamlessEndpoints.withLock { $0.append((app, opened)) }
        guard let endpoint = seamlessEndpointValue.withLock({ $0 }) else {
            throw ServiceError.guestFeatureUnavailable("This fake hands out no endpoint.")
        }
        return endpoint
    }

    // The views osmatesd asked for, by id and device name; a refusal the next ones meet; a hold the next ones wait in.
    public let openedViews = Mutex<[(UUID, String)]>([])
    public let viewRefusal = Mutex<ServiceError?>(nil)
    public let viewHold = Mutex<(isOn: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    public func openView(_ view: UUID, viewer: String) async throws -> FileHandle {
        let held = viewHold.withLock { $0.isOn }
        if held {
            await withCheckedContinuation { continuation in viewHold.withLock { $0.waiting.append(continuation) } }
        }
        if let refusal = viewRefusal.withLock({ $0 }) { throw refusal }
        openedViews.withLock { $0.append((view, viewer)) }
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw ServiceError.controlFailed("socketpair failed")
        }
        close(descriptors[1])
        return FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
    }

    public func holdViews() {
        viewHold.withLock { $0.isOn = true }
    }

    public func releaseViews() {
        let waiting = viewHold.withLock { hold in
            hold.isOn = false
            defer { hold.waiting = [] }
            return hold.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    // One end of a socket pair, as the worker hands it out.
    public func openGuestStream(port: UInt16) async throws -> FileHandle {
        if let refusal = tunnels.withLock({ $0.refusal }) { throw refusal }
        tunnels.withLock { $0.streams.append(port) }
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw ServiceError.controlFailed("socketpair failed")
        }
        close(descriptors[1])
        return FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
    }

    public func powerOff() async throws {
        guestOrder.withLock { $0.append("powerOff") }
        let (hangs, action) = powerOffs.withLock { state in
            state.count += 1
            return (state.hangs, state.onPowerOff)
        }
        if hangs {
            try await Task.sleep(for: .seconds(3600))
        }
        try action()
    }

    // A struct, not a tuple: a tuple's closures in the Mutex are wrapped again at every access, until the stack runs
    // out.
    private struct Stops {
        var count = 0
        var onStop: @Sendable () throws -> Void = {}
        var suspends = 0
        var onSuspend: @Sendable () throws -> Suspension = {
            Suspension(
                savedAt: Date(timeIntervalSince1970: 1_790_000_100), hostBuild: "26A434", bytes: 3 << 30, flushed: true,
                networkPath: .direct)
        }
    }

    private let stops = Mutex(Stops())

    // osmatesd's stops, which the worker begins and answers at once.
    public var stopCount: Int {
        stops.withLock { $0.count }
    }

    // What the worker does when asked to stop, as reporting the machine stopping; a throw answers with that error.
    public var onStop: @Sendable () throws -> Void {
        get { stops.withLock { $0.onStop } }
        set { stops.withLock { $0.onStop = newValue } }
    }

    public func stop() async throws {
        guestOrder.withLock { $0.append("stop") }
        let action = stops.withLock { state in
            state.count += 1
            return state.onStop
        }
        try action()
    }

    public var suspendCount: Int {
        stops.withLock { $0.suspends }
    }

    // What the worker saves, or why it cannot.
    public var onSuspend: @Sendable () throws -> Suspension {
        get { stops.withLock { $0.onSuspend } }
        set { stops.withLock { $0.onSuspend = newValue } }
    }

    public func suspend() async throws -> Suspension {
        let action = stops.withLock { state in
            state.suspends += 1
            return state.onSuspend
        }
        return try action()
    }

    private let refusal = Mutex<SuspendRefusal?>(nil)

    // What the worker says when an update's plan asks whether it can suspend (ADR-0093).
    public var suspendRefusalAnswer: SuspendRefusal? {
        get { refusal.withLock { $0 } }
        set { refusal.withLock { $0 = newValue } }
    }

    public func suspendRefusal() async throws -> SuspendRefusal? {
        refusal.withLock { $0 }
    }
}

extension GuestRequest {
    fileprivate var isStart: Bool {
        if case .startProcess = self { true } else { false }
    }
}
