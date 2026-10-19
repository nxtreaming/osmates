import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakeMachineControl: MachineControl {
    private let display: Mutex<DisplaySpec>
    private let image: Screenshot?
    private let state = Mutex<
        (performed: [InputAction], screenshots: Int, snapshots: [URL], frame: UInt64, waits: [DisplayWaitRecord])
    >(([], 0, [], 1, []))
    private let reported = Mutex<GuestAgentStatus?>(nil)
    private let resizes = Mutex<
        (requests: [DisplaySpec], outcomes: [DisplayResizeResult.Outcome], guest: GuestDisplayState?)
    >(([], [], nil))
    private let settings = Mutex<
        (
            applied: [MachineSettingChange], refusal: ServiceError?, stage: ClipboardStage?,
            statusFailure: ServiceError?, delay: Duration, requested: [MachineSettingChange]
        )
    >(([], nil, nil, nil, .zero, []))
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

    // A sized screenshot keeps the display's proportions within the size.
    public func screenshot(maxPixelSize: Int?) async throws -> Screenshot {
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
        if let image { return image }
        let size: (width: Int, height: Int) =
            maxPixelSize.map { MachineThumbnail.fitted(width: display.width, height: display.height, maxPixelSize: $0) }
            ?? (display.width, display.height)
        return Screenshot(png: Self.png, width: size.width, height: size.height, frame: frame)
    }

    // The bytes of a PNG's signature, which is all a fake picture needs to be told from none.
    public static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    // What the display shows: the size of the last resize the display showed.
    public func displayState() async throws -> DisplayState {
        pictures.withLock { $0.displayStates += 1 }
        let display = display.withLock { $0 }
        return DisplayState(frame: state.withLock { $0.frame }, width: display.width, height: display.height)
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

    // Every input changes the screen.
    public func waitForDisplay(_ condition: DisplayCondition, timeout: Duration) async throws -> DisplayWait {
        state.withLock { $0.waits.append(DisplayWaitRecord(condition: condition, afterActions: $0.performed.count)) }
        let current = try await displayState()
        switch condition {
        case .changed(let frame): return DisplayWait(state: current, isSatisfied: current.frame > frame)
        case .stable: return DisplayWait(state: current, isSatisfied: true)
        }
    }

    // Pasting goes through the guest's clipboard, as the real control does, so a signed-out guest refuses it. Points
    // are checked against what the display shows, as the worker checks them.
    public func perform(_ actions: [InputAction]) async throws {
        let shown = display.withLock { $0 }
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
            state.frame += 1
        }
    }

    public var displayResizes: [DisplaySpec] {
        resizes.withLock { $0.requests }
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

    public func resizeDisplay(_ display: DisplaySpec) async throws -> DisplayResizeResult {
        let (outcome, guest) = resizes.withLock { resizes in
            resizes.requests.append(display)
            return (resizes.outcomes.isEmpty ? .shown : resizes.outcomes.removeFirst(), resizes.guest)
        }
        if outcome == .shown {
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

    public func snapshot(into directory: URL, includingMemory: Bool) async throws -> Bool {
        if let refusal = pauses.withLock({ $0.snapshotRefusal }) { throw refusal }
        state.withLock { $0.snapshots.append(directory) }
        guard !includingMemory else { return true }
        return (try? await guest.flushDisks()) != nil
    }

    // An action on an element draws a new frame, as a dialog that opens does.
    public var actsChangeTheScreen: Bool {
        get { acting.withLock { $0 } }
        set { acting.withLock { $0 = newValue } }
    }

    private let acting = Mutex(false)

    // A worker keeps one while its agent stays connected.
    public static let accessibilityEpoch: UInt64 = 0x0123_4567_89ab_cdef

    public func guest(_ request: GuestRequest) async throws -> GuestReply {
        switch request {
        case .run(let command): return .commandResult(try await guest.run(command))
        case .startProcess(let process): return .process(try await guest.startProcess(process))
        case .writeInput(let process, let data, let closing, let wait):
            return .accepted(try await guest.writeInput(data, closing: closing, to: process, waiting: wait))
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
        case .accessibilityTree(let request):
            return .accessibilityTree(try await guest.accessibilityTree(request, epoch: Self.accessibilityEpoch))
        case .elementAction(let action):
            let result = try await guest.act(action, epoch: Self.accessibilityEpoch)
            if actsChangeTheScreen {
                state.withLock { $0.frame += 1 }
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

    public func agentStatus() async -> GuestAgentStatus {
        if let reported = reportedAgentStatus {
            return reported
        }
        return GuestAgentStatus(
            identity: guest.identity, guest: try? await guest.info(), session: try? await guest.sessionState(),
            display: guestDisplay)
    }

    public func workerLog() async throws -> String {
        "worker log"
    }

    public var appliedChanges: [MachineSettingChange] {
        settings.withLock { $0.applied }
    }

    // What the next change answers with instead of being applied.
    public var settingRefusal: ServiceError? {
        get { settings.withLock { $0.refusal } }
        set { settings.withLock { $0.refusal = newValue } }
    }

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
        try await Task.sleep(for: delay)
        try settings.withLock { settings in
            if let refusal = settings.refusal {
                settings.refusal = nil
                throw refusal
            }
            settings.applied.append(change)
        }
    }

    // What asking the worker for its clipboard answers with, as when the worker does not answer.
    public var clipboardStatusFailure: ServiceError? {
        get { settings.withLock { $0.statusFailure } }
        set { settings.withLock { $0.statusFailure = newValue } }
    }

    public func clipboardStatus() async throws -> ClipboardStatus {
        if let failure = clipboardStatusFailure { throw failure }
        let sharing =
            appliedChanges.reversed().lazy.compactMap { change in
                if case .clipboard(let sharing) = change { sharing } else { nil }
            }.first ?? .off
        return ClipboardStatus(sharing: sharing, channel: sharing == .off ? .off : .ready(user: "dat"))
    }

    // The shares the changes applied so far leave the machine.
    public func shares() async throws -> [ShareStatus] {
        appliedChanges.reduce([SharedFolder]()) { $1.applied(to: $0) }.map { ShareStatus(share: $0) }
    }

    private let pauses = Mutex<(calls: [String], refusal: ServiceError?, snapshotRefusal: ServiceError?)>(
        ([], nil, nil))

    // "pause" and "resume", in the order the worker was asked.
    public var pauseCalls: [String] {
        pauses.withLock { $0.calls }
    }

    // What the worker answers the next pause or resume with, as a resume of the host's hold.
    public var pauseRefusal: ServiceError? {
        get { pauses.withLock { $0.refusal } }
        set { pauses.withLock { $0.refusal = newValue } }
    }

    public func pause() async throws {
        try recordPause("pause")
    }

    public func resume() async throws {
        try recordPause("resume")
    }

    private func recordPause(_ call: String) throws {
        try pauses.withLock { pauses in
            pauses.calls.append(call)
            if let refusal = pauses.refusal {
                pauses.refusal = nil
                throw refusal
            }
        }
    }

    private let powerOffs = Mutex<(count: Int, hangs: Bool, onPowerOff: @Sendable () throws -> Void)>((0, false, {}))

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

    public func powerOff() async throws {
        let (hangs, action) = powerOffs.withLock { state in
            state.count += 1
            return (state.hangs, state.onPowerOff)
        }
        if hangs {
            try await Task.sleep(for: .seconds(3600))
        }
        try action()
    }
}
