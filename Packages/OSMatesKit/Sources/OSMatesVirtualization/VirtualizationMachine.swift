import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Virtualization

/// `RunningMachine` backed by a `VZVirtualMachine` on the main queue.
@MainActor
final class VirtualizationMachine: NSObject, RunningMachine {
    typealias Rebind = @MainActor (NetworkLease?) async throws -> VirtualizationEngine.NetworkBinding

    /// How long the network device stays detached when it moves to another network. Detaching makes the guest
    /// see its link go down (spike S3b); the pause gives it time to notice before the link comes back up.
    static let linkDownInterval = Duration.seconds(2)

    nonisolated let events: AsyncStream<MachineEvent>

    private let virtualMachine: VZVirtualMachine
    private let eventContinuation: AsyncStream<MachineEvent>.Continuation
    private var networkBinding: VirtualizationEngine.NetworkBinding?
    private let rebindNetwork: Rebind?
    private let display: DisplaySpec?
    /// The disk images and EFI variable store the guest writes to, which a snapshot copies.
    private let persistentFiles: [URL]
    /// The view that shows the display and receives input, when the machine has a display.
    let displayView: VZVirtualMachineView?

    /// - Parameters:
    ///   - network: the binding of the configuration's network device, and how to bind the device to another
    ///     network later.
    ///   - display: the display the configuration has, if any.
    ///   - persistentFiles: the files the guest writes to, which a snapshot copies.
    init(
        configuration: VZVirtualMachineConfiguration,
        network: (binding: VirtualizationEngine.NetworkBinding, rebind: Rebind)?,
        display: DisplaySpec?,
        persistentFiles: [URL] = []
    ) {
        self.persistentFiles = persistentFiles
        virtualMachine = VZVirtualMachine(configuration: configuration)
        (events, eventContinuation) = AsyncStream.makeStream(of: MachineEvent.self)
        networkBinding = network?.binding
        rebindNetwork = network?.rebind
        self.display = display
        if display != nil {
            let view = VZVirtualMachineView()
            view.virtualMachine = virtualMachine
            // The display keeps the size the spec asks for, so that screenshot pixels stay guest pixels.
            view.automaticallyReconfiguresDisplay = false
            displayView = view
        } else {
            displayView = nil
        }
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

    func restore(from savedState: URL) async throws {
        do {
            try await virtualMachine.restoreMachineStateFrom(url: savedState)
            try await virtualMachine.resume()
        } catch {
            throw VirtualizationError.restoreFailed(error.localizedDescription)
        }
    }

    func snapshot(into directory: URL, includingMemory: Bool) async throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await virtualMachine.pause()
        } catch {
            throw VirtualizationError.snapshotFailed(error.localizedDescription)
        }
        // The machine resumes whatever happens while it is paused.
        var failure: (any Error)?
        do {
            if includingMemory {
                try await virtualMachine.saveMachineStateTo(url: directory.appending(path: "state.vzvmsave"))
            }
            for file in persistentFiles {
                try Self.flush(file)
                try Self.clone(file, to: directory.appending(path: file.lastPathComponent))
            }
        } catch {
            failure = error
        }
        do {
            try await virtualMachine.resume()
        } catch {
            failure = failure ?? error
        }
        if let failure {
            throw VirtualizationError.snapshotFailed(
                (failure as? VirtualizationError)?.description ?? failure.localizedDescription)
        }
    }

    /// Writes what the host still caches of `file` to storage, so that a clone holds every write the guest synced.
    private static func flush(_ file: URL) throws {
        let descriptor = open(file.path, O_RDWR)
        guard descriptor >= 0 else {
            throw VirtualizationError.snapshotFailed("cannot open \(file.path): \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_FULLFSYNC) != -1 else {
            throw VirtualizationError.snapshotFailed("cannot flush \(file.path): \(String(cString: strerror(errno)))")
        }
    }

    /// An APFS clone of `file`: instant, sharing every block until one of the copies changes.
    private static func clone(_ file: URL, to destination: URL) throws {
        guard copyfile(file.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
            throw VirtualizationError.snapshotFailed("cannot copy \(file.path): \(String(cString: strerror(errno)))")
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

    func screenshot() async throws -> Screenshot {
        guard let displayView, let display else { throw VirtualizationError.displayUnavailable }
        return try await DisplayCapture.capture(displayView, display: display)
    }

    func perform(_ actions: [InputAction]) async throws {
        guard let displayView, let display else { throw VirtualizationError.displayUnavailable }
        let synthesizer = InputSynthesizer(view: displayView, display: display)
        for action in actions {
            try await synthesizer.perform(action)
        }
    }

    func reconnectNetwork(to sharedNetwork: NetworkLease?) async throws {
        guard let rebindNetwork, let device = virtualMachine.networkDevices.first else { return }
        let binding = try await rebindNetwork(sharedNetwork)
        device.attachment = nil
        try? await Task.sleep(for: Self.linkDownInterval)
        device.attachment = binding.attachment
        networkBinding = binding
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
