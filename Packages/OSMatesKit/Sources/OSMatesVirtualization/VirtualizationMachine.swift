import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Virtualization

@MainActor
final class VirtualizationMachine: NSObject, RunningMachine {
    typealias Rebind = @MainActor (NetworkLease?) async throws -> VirtualizationEngine.NetworkBinding

    // Detaching makes the guest see its link go down (spike S3b); the pause lets it notice.
    static let linkDownInterval = Duration.seconds(2)

    nonisolated let events: AsyncStream<MachineEvent>
    // VZVirtualMachineView hands the person's input to the guest itself.
    nonisolated let windowInputs = AsyncStream<InputAction> { $0.finish() }

    private let virtualMachine: VZVirtualMachine
    private let eventContinuation: AsyncStream<MachineEvent>.Continuation
    private var networkBinding: VirtualizationEngine.NetworkBinding?
    private let rebindNetwork: Rebind?
    private let display: DisplaySpec?
    private let persistentFiles: [URL]
    private let guestAgent: VirtualizationEngine.GuestAgentEndpoint?
    private let provisioning: GuestProvisioning?
    let displayView: VZVirtualMachineView?
    private let displayStream: DisplayStream?
    private let input = InputState()

    init(
        configuration: VZVirtualMachineConfiguration,
        network: (binding: VirtualizationEngine.NetworkBinding, rebind: Rebind)?,
        display: DisplaySpec?,
        persistentFiles: [URL] = [],
        guestAgent: VirtualizationEngine.GuestAgentEndpoint? = nil,
        provisioning: GuestProvisioning? = nil
    ) {
        self.persistentFiles = persistentFiles
        self.guestAgent = guestAgent
        self.provisioning = provisioning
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
            displayStream = display.map { DisplayStream(view: view, display: $0) }
        } else {
            displayView = nil
            displayStream = nil
        }
        super.init()
        virtualMachine.delegate = self
    }

    var isRunning: Bool {
        virtualMachine.state == .running || virtualMachine.state == .starting || virtualMachine.state == .stopping
    }

    func start() async throws {
        do {
            if let provisioning {
                let account = VZMacGuestProvisioningOptions()
                account.fullName = provisioning.fullName
                account.username = provisioning.user
                account.password = provisioning.password
                account.logsInAutomatically = true
                account.enablesRemoteLogin = provisioning.enablesRemoteLogin
                let options = VZMacOSVirtualMachineStartOptions()
                try options.setGuestProvisioning(account)
                try await virtualMachine.start(options: options)
            } else {
                try await virtualMachine.start()
            }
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

    // So that a clone holds every write the guest synced.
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

    // The display stream's newest frame, or a capture of the window before the stream has one. A thumbnail scales
    // the frame of a stream that runs for someone else, and otherwise is one capture, which neither starts the
    // stream nor keeps it running (ADR-0047).
    func screenshot(maxPixelSize: Int?) async throws -> Screenshot {
        guard let displayView, let display, let displayStream else { throw VirtualizationError.displayUnavailable }
        if let maxPixelSize {
            if let frame = displayStream.newestFrame,
                let image = DisplayCapture.scaled(frame, maxPixelSize: maxPixelSize)
            {
                return Screenshot(png: try DisplayCapture.png(image), width: image.width, height: image.height)
            }
            return try await DisplayCapture.capture(displayView, display: display, maxPixelSize: maxPixelSize)
        }
        if let (image, frame) = try await displayStream.latest() {
            return Screenshot(
                png: try DisplayCapture.png(image), width: image.width, height: image.height, frame: frame)
        }
        var screenshot = try await DisplayCapture.capture(displayView, display: display)
        screenshot.frame = try await displayStream.frame
        return screenshot
    }

    func displayState() async throws -> DisplayState {
        guard let display, let displayStream else { throw VirtualizationError.displayUnavailable }
        return DisplayState(
            frame: try await displayStream.frame, width: display.width, height: display.height, pointer: input.pointer)
    }

    func waitForDisplay(_ condition: DisplayCondition, timeout: Duration) async throws -> DisplayWait {
        guard let display, let displayStream else { throw VirtualizationError.displayUnavailable }
        let (frame, isSatisfied) = try await displayStream.wait(for: condition, timeout: timeout)
        return DisplayWait(
            state: DisplayState(frame: frame, width: display.width, height: display.height, pointer: input.pointer),
            isSatisfied: isSatisfied)
    }

    func perform(_ actions: [InputAction]) async throws {
        guard let displayView, let display else { throw VirtualizationError.displayUnavailable }
        let synthesizer = InputSynthesizer(view: displayView, display: display, state: input)
        for action in actions {
            try await synthesizer.perform(action)
        }
    }

    // The view keeps the display's size until its window resizes it (UI-03); ADR-0011 keeps
    // automaticallyReconfiguresDisplay off.
    func resizeDisplay(to display: DisplaySpec) async throws -> DisplayDeviceResult {
        throw ServiceError.displayResizeUnavailable("a Virtualization.framework display keeps its size until UI-03.")
    }

    // Shares come to Virtualization.framework with DV-02; validation keeps them from these machines until then.
    func setShares(_ shares: [SharedFolder], outside protected: [URL]) async throws -> [ShareStatus] {
        guard shares.isEmpty else { throw VirtualizationError.sharesUnavailable }
        return []
    }

    func connectGuestAgent() async throws -> GuestAgentConnection {
        guard let guestAgent, let device = virtualMachine.socketDevices.first as? VZVirtioSocketDevice else {
            throw VirtualizationError.guestAgentUnreachable("the machine has no socket device")
        }
        let descriptor: Int32
        do {
            descriptor = try await withCheckedThrowingContinuation { continuation in
                device.connect(toPort: guestAgent.port) { result in
                    // The duplicate outlives the connection object, which closes its own descriptor.
                    continuation.resume(
                        with: result.map { connection in
                            defer { connection.close() }
                            return dup(connection.fileDescriptor)
                        })
                }
            }
        } catch {
            throw VirtualizationError.guestAgentUnreachable(error.localizedDescription)
        }
        guard descriptor >= 0 else {
            throw VirtualizationError.guestAgentUnreachable(String(cString: strerror(errno)))
        }
        return try await guestAgent.connect(FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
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
