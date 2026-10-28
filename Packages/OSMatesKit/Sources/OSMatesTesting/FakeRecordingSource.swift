import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Scripted screens, undrawn windows, slow captures and waits for a still display that hold until released.
public final class FakeRecordingSource: RecordingSource, Sendable {
    public struct Shown: Sendable {
        public var frame: UInt64
        public var png: Data
        public var undrawn: String?

        public init(frame: UInt64, png: Data, undrawn: String? = nil) {
            self.frame = frame
            self.png = png
            self.undrawn = undrawn
        }
    }

    private struct State {
        var machines: [VirtualMachineID: RecordedMachine] = [:]
        var lookups = 0
        var leases: [VirtualMachineID: MachineLease] = [:]
        var shown: [VirtualMachineID: Shown] = [:]
        var captureDelay = Duration.zero
        var holdsStableWaits = false
        var releasedStableWaits = 0
        var screenshots = 0
        var stableWaits = 0
        var failure: String?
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
