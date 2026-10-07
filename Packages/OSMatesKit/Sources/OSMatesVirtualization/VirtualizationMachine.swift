import OSMatesApplication
import Virtualization

/// `RunningMachine` backed by a `VZVirtualMachine` on the main queue.
@MainActor
final class VirtualizationMachine: NSObject, RunningMachine {
    nonisolated let events: AsyncStream<MachineEvent>

    private let virtualMachine: VZVirtualMachine
    private let eventContinuation: AsyncStream<MachineEvent>.Continuation
    private let retainedObject: AnyObject?

    init(configuration: VZVirtualMachineConfiguration, retaining retainedObject: AnyObject?) {
        virtualMachine = VZVirtualMachine(configuration: configuration)
        (events, eventContinuation) = AsyncStream.makeStream(of: MachineEvent.self)
        self.retainedObject = retainedObject
        super.init()
        virtualMachine.delegate = self
    }

    var isRunning: Bool {
        virtualMachine.state == .running || virtualMachine.state == .starting || virtualMachine.state == .stopping
    }

    func start() async throws {
        do {
            try await virtualMachine.start()
        } catch {
            throw VirtualizationError.startFailed(error.localizedDescription)
        }
    }

    func requestStop() async throws {
        do {
            try virtualMachine.requestStop()
        } catch {
            throw VirtualizationError.stopFailed(error.localizedDescription)
        }
    }

    func stop() async throws {
        do {
            try await virtualMachine.stop()
        } catch {
            throw VirtualizationError.stopFailed(error.localizedDescription)
        }
        eventContinuation.yield(.stopped)
        eventContinuation.finish()
    }
}

extension VirtualizationMachine: @MainActor VZVirtualMachineDelegate {
    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        eventContinuation.yield(.stopped)
        eventContinuation.finish()
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
        eventContinuation.yield(.failed(error.localizedDescription))
        eventContinuation.finish()
    }

    func virtualMachine(
        _ virtualMachine: VZVirtualMachine,
        networkDevice: VZNetworkDevice,
        attachmentWasDisconnectedWithError error: any Error
    ) {
        eventContinuation.yield(.networkLost(error.localizedDescription))
    }
}
