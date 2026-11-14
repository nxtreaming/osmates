import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Scripted screens, undrawn windows, slow captures and waits for a still display that hold until released.
public final class FakeRecordingSource: RecordingSource, Sendable {
    public struct Shown: Sendable {
        // The epoch of the frames given by number.
        public static let epoch = DisplayEpoch(rawValue: 0x0000_00e1)

        public var frame: FrameID
        public var png: Data
        public var undrawn: String?

        public init(frame: FrameID, png: Data, undrawn: String? = nil) {
            self.frame = frame
            self.png = png
            self.undrawn = undrawn
        }

        public init(frame number: UInt64, png: Data, undrawn: String? = nil) {
            self.init(frame: FrameID(epoch: Self.epoch, number: number), png: png, undrawn: undrawn)
        }
    }

    private struct State {
        var machines: [VirtualMachineID: RecordedMachine] = [:]
        var lookups = 0
        var leases: [VirtualMachineID: MachineLease] = [:]
        var shown: [VirtualMachineID: Shown] = [:]
        var captureDelay = Duration.zero
        var holdsCaptures = false
        var endedScreenshots = 0
        var holdsStableWaits = false
        var releasedStableWaits = 0
        var screenshots = 0
        var stableWaits = 0
        var failure: String?
        var stopped: Set<VirtualMachineID> = []
        var videoStarts: [(machine: VirtualMachineID, file: URL, session: AgentSessionID, limits: VideoLimits)] = []
        var videoStops: [(machine: VirtualMachineID, session: AgentSessionID)] = []
        var videoFailure: ServiceError?
        // A failed start the worker went on with all the same.
        var startsAnyway = false
        var videoStopDelay = Duration.zero
        var videoSummary: VideoSummary? = VideoSummary(
            bytes: 4, frames: 5, duration: 1, width: 1280, height: 800, end: .closed)
        var workerGone = false
        var tree: AccessibilityTree?
        var treeReads: [VirtualMachineID] = []
    }

    public struct Failure: Error, CustomStringConvertible {
        public var description: String
    }

    private let state = Mutex(State())

    public init() {}

    public func add(_ machine: RecordedMachine) {
        state.withLock { $0.machines[machine.id] = machine }
    }

    public func remove(_ machine: VirtualMachineID) {
        state.withLock { $0.machines[machine] = nil }
    }

    public var lookups: Int { state.withLock { $0.lookups } }
    public var screenshots: Int { state.withLock { $0.screenshots } }
    // Screenshots that returned or threw, a held one only once cancelled.
    public var endedScreenshots: Int { state.withLock { $0.endedScreenshots } }
    public var stableWaits: Int { state.withLock { $0.stableWaits } }

    public func setLease(_ lease: MachineLease?, of machine: VirtualMachineID) {
        state.withLock { $0.leases[machine] = lease }
    }

    public func show(_ shown: Shown, on machine: VirtualMachineID) {
        state.withLock { $0.shown[machine] = shown }
    }

    // Each screenshot takes this long.
    public func delayCaptures(_ delay: Duration) {
        state.withLock { $0.captureDelay = delay }
    }

    // Each screenshot waits while this holds, as one from a worker that does not answer, until cancelled.
    public func holdCaptures(_ holds: Bool) {
        state.withLock { $0.holdsCaptures = holds }
    }

    // Captures fail with this reason; nil lets them go.
    public func failCaptures(_ reason: String?) {
        state.withLock { $0.failure = reason }
    }

    // Waits for a still display return only at their timeout, or once released.
    public func holdStableWaits(_ holds: Bool) {
        state.withLock { $0.holdsStableWaits = holds }
    }

    public func releaseStableWaits() {
        state.withLock { $0.releasedStableWaits += 1 }
    }

    // MARK: - Videos (ADR-0101 point 13)

    public var videoStarts: [(machine: VirtualMachineID, file: URL, session: AgentSessionID, limits: VideoLimits)] {
        state.withLock { $0.videoStarts }
    }

    public var videoStops: [(machine: VirtualMachineID, session: AgentSessionID)] {
        state.withLock { $0.videoStops }
    }

    // A machine that does not run has no worker to start a video.
    public func setRunning(_ runs: Bool, _ machine: VirtualMachineID) {
        state.withLock { state in
            if runs {
                state.stopped.remove(machine)
            } else {
                state.stopped.insert(machine)
            }
        }
    }

    // The worker refuses starts with this reason, as on a Mac without the hardware encoder; nil lets them go.
    public func refuseVideos(_ reason: String?) {
        state.withLock { state in
            state.videoFailure = reason.map(ServiceError.videoRefused)
            state.startsAnyway = false
        }
    }

    // Starts fail with this, as a worker that did not answer in time, which may have started the video all the same;
    // nil lets them go.
    public func failVideoStarts(_ error: ServiceError?, startedAnyway: Bool = false) {
        state.withLock { state in
            state.videoFailure = error
            state.startsAnyway = startedAnyway
        }
    }

    // Each stop takes this long.
    public func delayVideoStops(_ delay: Duration) {
        state.withLock { $0.videoStopDelay = delay }
    }

    // What stopVideo answers; with `workerGone`, nothing, as when the worker ended with its machine.
    public func endVideos(with summary: VideoSummary?, workerGone: Bool = false) {
        state.withLock { state in
            state.videoSummary = summary
            state.workerGone = workerGone
        }
    }

    public func startVideo(of id: VirtualMachineID, into file: URL, session: AgentSessionID, limits: VideoLimits)
        async throws -> Bool
    {
        try state.withLock { state in
            guard !state.stopped.contains(id) else { return false }
            if let failure = state.videoFailure {
                if state.startsAnyway {
                    state.videoStarts.append((id, file, session, limits))
                }
                throw failure
            }
            state.videoStarts.append((id, file, session, limits))
            return true
        }
    }

    public func stopVideo(of id: VirtualMachineID, session: AgentSessionID) async -> VideoSummary? {
        let delay = state.withLock { state in
            state.videoStops.append((id, session))
            return state.videoStopDelay
        }
        if delay > .zero {
            try? await Task.sleep(for: delay)
        }
        return state.withLock { state in
            guard !state.workerGone, state.videoStarts.contains(where: { $0.machine == id && $0.session == session })
            else { return nil }
            return state.videoSummary
        }
    }

    // The tree a trajectory recording reads after a step; none fails the read.
    public func setTree(_ tree: AccessibilityTree?) {
        state.withLock { $0.tree = tree }
    }

    public var treeReads: [VirtualMachineID] {
        state.withLock { $0.treeReads }
    }

    public func accessibilityTree(of id: VirtualMachineID) async throws -> AccessibilityTree {
        try state.withLock { state in
            state.treeReads.append(id)
            guard let tree = state.tree else { throw Failure(description: "no tree") }
            return tree
        }
    }

    public func recorded(_ machine: AuditMachine) async -> RecordedMachine? {
        state.withLock { state in
            state.lookups += 1
            if let id = machine.id, let found = state.machines[id] { return found }
            return state.machines.values.first { $0.name == machine.name || $0.id.description == machine.name }
        }
    }

    public func lease(of machine: VirtualMachineID) async -> MachineLease? {
        state.withLock { $0.leases[machine] }
    }

    private func shown(_ machine: VirtualMachineID) throws -> Shown {
        try state.withLock { state in
            if let failure = state.failure { throw Failure(description: failure) }
            return state.shown[machine] ?? Shown(frame: 0, png: Data())
        }
    }

    public func screenshot(of id: VirtualMachineID) async throws -> Screenshot {
        let delay = state.withLock { state in
            state.screenshots += 1
            return state.captureDelay
        }
        defer { state.withLock { $0.endedScreenshots += 1 } }
        while state.withLock({ $0.holdsCaptures }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        if delay > .zero {
            try await Task.sleep(for: delay)
        }
        let shown = try shown(id)
        return Screenshot(png: shown.png, width: 1280, height: 800, frame: shown.frame)
    }

    public func displayState(of id: VirtualMachineID) async throws -> DisplayState {
        let shown = try shown(id)
        return DisplayState(frame: shown.frame, width: 1280, height: 800, undrawn: shown.undrawn)
    }

    public func waitForDisplay(of id: VirtualMachineID, until condition: DisplayCondition, timeout: Duration)
        async throws -> DisplayWait
    {
        let (holds, released) = state.withLock { state in
            state.stableWaits += 1
            return (state.holdsStableWaits, state.releasedStableWaits)
        }
        if holds {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline, state.withLock({ $0.releasedStableWaits }) == released {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let shown = try shown(id)
        return DisplayWait(
            state: DisplayState(frame: shown.frame, width: 1280, height: 800, undrawn: shown.undrawn),
            isSatisfied: !holds)
    }
}
