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

    public func screenshot() async throws -> Screenshot {
        let frame = state.withLock { state in
            state.screenshots += 1
            return state.frame
        }
        let display = display.withLock { $0 }
        return image ?? Screenshot(png: Data(), width: display.width, height: display.height, frame: frame)
    }

    // What the display shows: the size of the last resize the display showed.
    public func displayState() async throws -> DisplayState {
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
            try await guest.setClipboard(text)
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

    public func snapshot(into directory: URL, includingMemory: Bool) async throws -> Bool {
        state.withLock { $0.snapshots.append(directory) }
        guard !includingMemory else { return true }
        return (try? await guest.flushDisks()) != nil
    }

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
        }
        return .done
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
}
