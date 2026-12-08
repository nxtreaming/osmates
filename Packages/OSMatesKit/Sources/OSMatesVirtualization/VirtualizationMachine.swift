import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout
import Synchronization
import Virtualization
import os

@MainActor
final class VirtualizationMachine: NSObject, RunningMachine {
    typealias Rebind = @MainActor (NetworkLease?) async throws -> VirtualizationEngine.NetworkBinding

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "virtualization")
    // A snapshot's flushes and clones, which take seconds while APFS gives the copies their own data (ADR-0053), off
    // the main thread so that the window and its menus stay live, and off the cooperative pool.
    private static let snapshotQueue = DispatchQueue(
        label: "com.osmates.virtualization.snapshot", qos: .userInitiated)

    // Detaching makes the guest see its link go down; the pause lets it notice (ADR-0078).
    static let linkDownInterval = Duration.seconds(2)
    // Restore measurements reached 3.2 seconds per GiB. These limits are provisional until validated with timed
    // starts and restores (ADR-0078).
    static let startLimit = Duration.seconds(15)
    static let restoreLimit = Duration.seconds(15)
    static let restoreLimitPerGiB = Duration.seconds(15)
    static let microphoneAccessCheck = Duration.seconds(2)
    // How long a resize of the accelerated GPU's display waits for the guest's driver to read it.
    static let displayReadLimit = Duration.seconds(2)
    // How long an accelerated run waits before it opens the guest agent's input connection again, and again for an
    // agent that has yet to update itself to one with `input/open`.
    static let guestInputRetry = Duration.seconds(1)
    static let guestInputUpdateRetry = Duration.seconds(10)

    nonisolated let events: AsyncStream<MachineEvent>
    // VZVirtualMachineView hands the person's input to the guest itself; the accelerated display's view sends the
    // person's pointer and keys here, for the runner to hand the guest agent's devices (ADR-0175).
    nonisolated let windowInputs: AsyncStream<WindowInput>
    private let windowInputContinuation: AsyncStream<WindowInput>.Continuation?

    private let virtualMachine: VZVirtualMachine
    private let eventContinuation: AsyncStream<MachineEvent>.Continuation
    // The devices the worker follows in the guest; nil where this Mac or worker passes none through (ADR-0191).
    private var usb: (any FrameworkUSBPassthrough)?
    // Whether the machine has a network; what keeps an attachment working is the link's alone.
    private let hasNetwork: Bool
    private let rebindNetwork: Rebind?
    // The one owner of the device's attachment (ADR-0086 decision 2).
    private var link: NetworkLink<VZNetworkDeviceAttachment>?
    // What the display shows: the spec's until the end of a reconfiguration says otherwise (ADR-0048).
    private var display: DisplaySpec?
    private let name: String
    private let persistentFiles: [URL]
    private let identifierToKeep: Data?
    private let diskImages: any DiskImageCopier
    private let pausedTime = PausedClock()
    private let guestAgent: VirtualizationEngine.GuestAgentEndpoint?
    private let provisioning: GuestProvisioning?
    private let startsInRecovery: Bool
    // The framework's view, which takes the person's and agents' input; an accelerated run has none.
    private let machineView: VZVirtualMachineView?
    // What the window shows: the framework's view, or the accelerated GPU's display over the view of the person's
    // pointer.
    let displayView: NSView?
    private let acceleratedInput: AcceleratedInputView?
    // An accelerated run's ports, displays after the first in windows of their own, and the guest's cursor shape the
    // Mac's pointer wears over each (ADR-0226).
    private let ports: ScanoutPorts?
    private let cursorShapes: GuestCursorShapes?
    // The person's way to the guest's keyboard from the window, beside agents' input.
    let personInput: PersonInput?
    private let displayStream: DisplayStream?
    private let makeVideo: VirtualizationEngine.VideoMaker?
    private let makeViewSource: VirtualizationEngine.ViewSourceMaker?
    // Made at the first view, for the run (ADR-0174).
    private var views: (any ViewSource)?
    private let input = InputState()
    private let keyboard: FrameworkKeyboard
    private let pointer: FrameworkPointer
    // The scale of the last size asked for, which the display shows once it ends its reconfiguration.
    private var requestedScale: Int?
    private var diskChanges: DiskImageChanges
    private let checkShareFolder: VirtualizationEngine.ShareFolderCheck
    // What the share device serves, which a restore sets again before the guest runs (ADR-0082).
    private var servedShares: VZMultipleDirectoryShare?
    // The person's pause, a snapshot's and the room on the volume (ADR-0073), which `applyHolds` makes the framework's
    // machine follow, one change at a time.
    private var holds = FrameworkHolds()
    private var isApplyingHolds = false
    private var holdWaiters: [CheckedContinuation<Void, Never>] = []
    private var holdFailure: String?
    private var monitor: VolumeMonitor?
    private var liftEnd: Task<Void, Never>?
    private let console: ConsoleDrain?
    private var hasEnded = false
    // Nil on a machine without sound (ADR-0144).
    private var sound: FrameworkSoundState?
    private let microphoneAccess: (@Sendable () -> MicrophoneAccess)?
    private var reportedSound: SoundReport?
    private var microphoneWatch: Task<Void, Never>?
    // From the framework's check of the configuration, before any save (ADR-0064).
    let memorySaving: MemorySaving
    // The discs in the run's drives, on its xHCI controller (ADR-0152).
    private var drives: FrameworkDrives
    // A Linux machine's virgl GPU in place of the framework's, whose display the window and the stream draw from.
    private let accelerated: (any AcceleratedDisplay)?
    // An accelerated run's keyboard and tablet, which the guest agent makes over a connection of its own that the run
    // opens again after each end (ADR-0175).
    private let guestInput: GuestInputDevices?
    let inputPath: InputPath
    private let openGuestInput: VirtualizationEngine.GuestInputOpener?
    private var guestInputLink: Task<Void, Never>?
    private let openGuestDNSConnection: VirtualizationEngine.GuestDNSOpener?

    // The machine pauses before its volume fills: `room` names its writable files, writable disks first, and the
    // reserve's base (ADR-0073). The console's pipe is read into its log.
    init(
        name: String,
        configuration: VZVirtualMachineConfiguration,
        network: (binding: VirtualizationEngine.NetworkBinding, rebind: Rebind)?,
        display: DisplaySpec?,
        persistentFiles: [URL] = [],
        identifierToKeep: Data? = nil,
        diskImages: any DiskImageCopier,
        guestAgent: VirtualizationEngine.GuestAgentEndpoint? = nil,
        provisioning: GuestProvisioning? = nil,
        startsInRecovery: Bool = false,
        keyboard: FrameworkKeyboard,
        pointer: FrameworkPointer,
        checkShareFolder: @escaping VirtualizationEngine.ShareFolderCheck,
        console: (pipe: FileHandle, log: URL, logs: any ConsoleLogs, prompts: ConsolePrompts?)? = nil,
        room: (files: [URL], base: @Sendable () -> UInt64)? = nil,
        makeVideo: VirtualizationEngine.VideoMaker? = nil,
        makeViewSource: VirtualizationEngine.ViewSourceMaker? = nil,
        sound: (state: FrameworkSoundState, access: (@Sendable () -> MicrophoneAccess)?)? = nil,
        drives: FrameworkDrives,
        accelerated: (any AcceleratedDisplay)? = nil,
        connectedDisplays: Int = 1,
        openGuestInput: VirtualizationEngine.GuestInputOpener? = nil,
        openGuestDNS: VirtualizationEngine.GuestDNSOpener? = nil,
        fileDrags: (drop: FileDropHandler, dragOut: FileDragOut)? = nil
    ) throws {
        self.drives = drives
        self.accelerated = accelerated
        self.openGuestInput = openGuestInput
        openGuestDNSConnection = openGuestDNS
        self.checkShareFolder = checkShareFolder
        self.makeVideo = makeVideo
        self.makeViewSource = makeViewSource
        self.sound = sound?.state
        microphoneAccess = sound?.access
        let (events, eventContinuation) = AsyncStream.makeStream(of: MachineEvent.self)
        if let console {
            let faults = ConsoleFaults { eventContinuation.yield(.guestKernelFault($0)) }
            do {
                self.console = ConsoleDrain(
                    reading: console.pipe, into: try console.logs.open(console.log, lines: faults.read),
                    prompts: console.prompts)
            } catch {
                throw VirtualizationError.consoleLogUnavailable(console.log.path, String(describing: error))
            }
        } else {
            self.console = nil
        }
        self.events = events
        self.eventContinuation = eventContinuation
        for unavailable in drives.unavailable {
            eventContinuation.yield(
                .discUnavailable(drive: unavailable.drive, name: unavailable.name, reason: unavailable.reason))
        }
        self.name = name
        self.persistentFiles = persistentFiles
        self.identifierToKeep = identifierToKeep
        self.keyboard = keyboard
        self.pointer = pointer
        self.diskImages = diskImages
        self.guestAgent = guestAgent
        self.provisioning = provisioning
        self.startsInRecovery = startsInRecovery
        virtualMachine = VZVirtualMachine(configuration: configuration)
        memorySaving = Self.memorySaving(of: configuration, accelerated: accelerated != nil)
        diskChanges = DiskImageChanges(
            files: configuration.storageDevices.compactMap { device in
                (device.attachment as? VZDiskImageStorageDeviceAttachment).flatMap { $0.isReadOnly ? nil : $0.url }
            })
        hasNetwork = network != nil
        rebindNetwork = network?.rebind
        if let binding = network?.binding, let device = virtualMachine.networkDevices.first {
            link = NetworkLink(
                binding: Self.linkBinding(binding), retained: binding.retainedObject,
                assign: { device.attachment = $0 })
        }
        self.display = display
        inputPath = InputPath(display: display, accelerated: accelerated != nil)
        if inputPath == .guestAgent, let display, let accelerated {
            // Without the framework's display its view hands nothing to its devices (ADR-0175).
            let (inputs, continuation) = AsyncStream.makeStream(of: WindowInput.self)
            let shapes = GuestCursorShapes()
            let inputView = AcceleratedInputView(shown: display, cursorShapes: shapes) { continuation.yield($0) }
            let view = AcceleratedDisplayView(inputView, source: accelerated.gpu)
            windowInputs = inputs
            windowInputContinuation = continuation
            guestInput = GuestInputDevices()
            machineView = nil
            acceleratedInput = inputView
            displayView = view
            personInput = nil
            displayStream = DisplayStream(
                view: view, width: display.width, height: display.height, machine: name,
                sources: .scanout(accelerated.gpu))
            cursorShapes = shapes
            ports = ScanoutPorts(
                gpu: accelerated, count: accelerated.gpu.scanoutCount, connected: connectedDisplays, display: display,
                machine: name, cursorShapes: shapes
            ) { continuation.yield($0) }
        } else if inputPath == .frameworkView, let display {
            let machineView: VZVirtualMachineView =
                fileDrags.map { FileDragMachineView(dropFiles: $0.drop, dragOut: $0.dragOut) } ?? VZVirtualMachineView()
            machineView.virtualMachine = virtualMachine
            // The display changes size only when asked, so that screenshot pixels stay guest pixels; its window asks.
            machineView.automaticallyReconfiguresDisplay = false
            windowInputs = AsyncStream { $0.finish() }
            windowInputContinuation = nil
            guestInput = nil
            self.machineView = machineView
            acceleratedInput = nil
            displayView = machineView
            personInput = PersonInput(view: machineView, state: input, passesEvents: keyboard == .mac)
            displayStream = DisplayStream(
                view: machineView, width: display.width, height: display.height, machine: name,
                sources: .screenCaptureKit)
            cursorShapes = nil
            ports = nil
        } else {
            windowInputs = AsyncStream { $0.finish() }
            windowInputContinuation = nil
            guestInput = nil
            machineView = nil
            acceleratedInput = nil
            displayView = nil
            personInput = nil
            displayStream = nil
            cursorShapes = nil
            ports = nil
        }
        super.init()
        virtualMachine.delegate = self
        graphicsDisplay?.addObserver(self)
        followScanouts()
        if let room {
            let monitor = VolumeMonitor(files: room.files, base: room.base) { [weak self] report in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.volumeReported(report) }
                }
            }
            self.monitor = monitor
            monitor.start()
        }
    }

    private var graphicsDisplay: VZGraphicsDisplay? {
        virtualMachine.graphicsDevices.first?.displays.first
    }

    // The sizes the guest sets the later scanouts up at, and the cursor shapes it gives any, from the renderer's
    // thread (ADR-0226).
    private func followScanouts() {
        guard let accelerated, let cursorShapes else { return }
        accelerated.gpu.onDisplayChange { [weak ports] scanout, change in
            guard scanout > 0, case .scanout(let shown) = change else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { ports?.scanoutChanged(scanout, to: shown) } }
        }
        accelerated.gpu.onCursorShape { scanout, shape in
            guard let shape, let image = GuestCursorShape.image(of: shape.pixels) else {
                return cursorShapes.hide(on: scanout)
            }
            cursorShapes.set(image, hotX: shape.hotX, hotY: shape.hotY, on: scanout)
        }
        followPointerAccess()
    }

    // A source for each display after the first, which the worker opens a window for (ADR-0188, ADR-0226).
    var furtherDisplays: [DisplayWindowSource] {
        ports?.windowSources ?? []
    }

    // How the window hands the person's input to the guest: through the framework's view, or for an accelerated run
    // as the window's input, which the runner turns into the guest agent's events.
    var displayInput: VirtualizationDisplayInput? {
        if let acceleratedInput, let windowInputContinuation {
            return .accelerated(acceleratedInput) { windowInputContinuation.yield(.action($0.action)) }
        }
        return personInput.map(VirtualizationDisplayInput.framework)
    }

    // A paused machine still runs: its window, its screen and its agent's connection stay.
    var isRunning: Bool {
        switch virtualMachine.state {
        case .stopped, .error: false
        default: true
        }
    }

    var canRequestStop: Bool {
        virtualMachine.canRequestStop
    }

    // Virtualization.framework does not count a guest's writes; its writes move a disk image's modification time within
    // milliseconds, so a change of a writable image's size or time counts as one (ADR-0071).
    var diskWrites: UInt64? {
        diskChanges.read(at: .now)
    }

    // The framework runs the machine in a process of its own, which the worker cannot measure (ADR-0076).
    var activity: MachineActivity? { nil }

    // The person's pause (ADR-0048); the runner sets the guest's clock after it. A machine held for room is paused
    // already, and reports that reason, also after a pause that ends a lift for its shutdown.
    func pause() async throws {
        guard holds.wantsPaused || virtualMachine.canPause else {
            throw VirtualizationError.pauseFailed("the machine cannot pause now")
        }
        if holds.isLiftedForShutdown {
            dropLift()
        }
        holds.holdForPerson()
        if let failure = await applyHolds() {
            holds.releasePerson()
            throw VirtualizationError.pauseFailed(failure)
        }
        reportHolds()
    }

    // The framework ignores a resume it cannot do, such as while a snapshot saves the machine's state. The room's hold
    // stays.
    func resume() async throws {
        guard holds.isPausedByPerson, virtualMachine.state != .saving else {
            throw VirtualizationError.pauseFailed(
                virtualMachine.state == .saving ? "a snapshot is being saved" : "the machine is not paused")
        }
        holds.releasePerson()
        if let failure = await applyHolds() {
            holds.holdForPerson()
            throw VirtualizationError.pauseFailed(failure)
        }
        reportHolds()
    }

    // The room kept below the reserve is for this: the guest runs to shut down until `limit` passes or the volume
    // nearly runs out, and is held again then (ADR-0073).
    func resumeForShutdown(within limit: Duration) async throws {
        guard case .volumeLow(let path, _) = holds.room else {
            throw VirtualizationError.pauseFailed("the machine is not paused for room")
        }
        guard monitor?.allowsLift ?? true else {
            throw VirtualizationError.pauseFailed("the volume holding \(path) has too little room left for a shutdown")
        }
        let end = SuspendingClock.now + limit
        holds.liftForShutdown(until: end)
        monitor?.setLifted(true)
        timeLift(until: end)
        if let failure = await applyHolds() {
            endLift()
            throw VirtualizationError.pauseFailed(failure)
        }
        reportHolds()
    }

    private func timeLift(until end: SuspendingClock.Instant) {
        liftEnd?.cancel()
        liftEnd = Task { [weak self] in
            try? await Task.sleep(until: end, clock: .suspending)
            guard !Task.isCancelled else { return }
            self?.expireLift()
        }
    }

    // A machine the framework can pause now, or has paused or is saving; one still starting or restoring runs into the
    // sleep (ADR-0109).
    func holdForHostSleep() async -> Bool {
        guard !hasEnded else { return false }
        switch virtualMachine.state {
        case .running where virtualMachine.canPause: break
        case .paused, .pausing, .resuming, .saving: break
        default: return false
        }
        holds.holdForSleep(at: .now)
        await applyHolds()
        let isHeld = virtualMachine.state == .paused || virtualMachine.state == .saving
        if !isHeld {
            letSleepGo()
            Self.logger.error("\(self.name, privacy: .public) could not be held for the Mac's sleep")
        }
        reportHolds()
        return isHeld
    }

    func releaseHostSleep() async {
        guard holds.isHeldForSleep else { return }
        letSleepGo()
        await applyHolds()
        reportHolds()
    }

    // A lift for room goes on from where the hold found it, on a timer for its new end.
    private func letSleepGo() {
        if let end = holds.releaseSleep(at: .now) {
            timeLift(until: end)
        }
    }

    private func endLift() {
        guard holds.isLiftedForShutdown else { return }
        holds.endLift()
        liftEnded()
    }

    private func expireLift() {
        guard holds.expireLift(at: .now) else { return }
        liftEnded()
    }

    private func liftEnded() {
        dropLift()
        reportHolds()
        Task { await applyHolds() }
    }

    // The lift's timer and the monitor's quick readings.
    private func dropLift() {
        liftEnd?.cancel()
        liftEnd = nil
        monitor?.setLifted(false)
    }

    private func volumeReported(_ report: VolumeMonitor.Report) {
        guard !hasEnded else { return }
        switch report {
        case .hold(let hold, let free):
            if hold == nil, holds.isLiftedForShutdown {
                dropLift()
            }
            holds.setRoom(hold)
            if let hold {
                Self.logger.notice(
                    "\(self.name, privacy: .public) pauses for room with \(free ?? 0, privacy: .public) bytes free: \(hold.description, privacy: .public)"
                )
            } else {
                Self.logger.notice("\(self.name, privacy: .public) has room again")
            }
            reportHolds()
            Task { await applyHolds() }
        case .runningOut:
            Self.logger.notice(
                "\(self.name, privacy: .public) is held again: the volume nearly ran out during its shutdown")
            endLift()
        }
    }

    // In the order the holds changed.
    private func reportHolds() {
        if let event = holds.report() {
            eventContinuation.yield(event)
        }
    }

    // Pauses or resumes the framework's machine until it is as the holds want; while it starts, restores, saves or
    // pauses, the change waits for the next call. One caller at a time: the others wait for it and get its failure.
    @discardableResult
    private func applyHolds() async -> String? {
        if isApplyingHolds {
            await withCheckedContinuation { holdWaiters.append($0) }
            return holdFailure
        }
        isApplyingHolds = true
        var failure: String?
        while !hasEnded {
            if holds.wantsPaused, virtualMachine.state == .running, virtualMachine.canPause {
                pausedTime.paused()
                do {
                    try await virtualMachine.pause()
                    failure = nil
                } catch {
                    pausedTime.resumed()
                    failure = error.localizedDescription
                    break
                }
            } else if !holds.wantsPaused, virtualMachine.state == .paused, virtualMachine.canResume {
                do {
                    try await virtualMachine.resume()
                    pausedTime.resumed()
                    failure = nil
                } catch {
                    failure = error.localizedDescription
                    break
                }
            } else {
                break
            }
        }
        if let failure {
            Self.logger.error("\(self.name, privacy: .public) could not follow its holds: \(failure, privacy: .public)")
        }
        holdFailure = failure
        isApplyingHolds = false
        let waiters = holdWaiters
        holdWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
        return failure
    }

    // With a limit: a machine still starting cannot be stopped, so one past it ends with its worker (ADR-0078).
    func start() async throws {
        let options = try startOptions()
        let clock = ContinuousClock()
        let started = clock.now
        let name = name
        let noteRefusal: (Int) -> Void = { count in
            Self.logger.notice(
                "Virtualization.framework refused \(name, privacy: .public) past its limit of machines (\(count))")
        }
        do {
            // A start the framework refuses past its macOS machines is tried again on the same machine (ADR-0104).
            try await FrameworkRefusal.retrying(refused: noteRefusal) {
                try await FrameworkDeadline.run(within: Self.startLimit, on: .main) { answer in
                    let completion = { @Sendable (error: (any Error)?) in
                        answer(error.map { .failure($0) } ?? .success(()))
                    }
                    if let options {
                        virtualMachine.start(options: options, completionHandler: completion)
                    } else {
                        virtualMachine.start { result in answer(result.mapError { $0 }) }
                    }
                }
            }
        } catch let passed as FrameworkDeadline.Passed {
            // The watch stops, and what the firmware printed reaches the log.
            let failure = await notStarted(within: passed.after)
            end(with: .failed(String(describing: failure)))
            throw failure
        } catch {
            let failure = FrameworkRefusal.startError(error, disk: diskChanges.firstFile)
            end(with: .failed(String(describing: failure)))
            throw failure
        }
        Self.logger.notice(
            "The framework started \(self.name, privacy: .public) in \((clock.now - started) / .milliseconds(1), format: .fixed(precision: 0), privacy: .public) ms"
        )
        // A volume that ran low while the machine started holds it now.
        await applyHolds()
        reportHolds()
        watchMicrophoneAccess()
        openGuestInputs()
    }

    // 15 s plus 15 s per GiB of the saved state. The guest renews its address on the new run's network (ADR-0078).
    // Apple: a state that does not load leaves the machine as it was, so that it can boot instead; one that loads
    // and does not resume is stopped (ADR-0079). The shares go on the device between the restore and the resume, so
    // the guest finds the current ones (ADR-0082). The framework leaves a restored machine paused; it runs unless a hold
    // keeps it (ADR-0073).
    // `detached`: the device has no attachment when the guest runs, and the link is not cycled (ADR-0086 decision 3).
    func restore(
        from savedState: SavedStateFiles, detached: Bool, onceRead: @escaping @Sendable () throws -> Void
    ) async throws -> RestoredMemory {
        let values = try? savedState.virtualizationState.resourceValues(forKeys: [
            .fileSizeKey, .contentModificationDateKey,
        ])
        let size = values?.fileSize ?? 0
        // The framework's saved state carries no save time of its own.
        let savedAt = values?.contentModificationDate ?? .now
        let limit = Self.restoreLimit + Self.restoreLimitPerGiB * (Double(size) / Double(1 << 30))
        let url = savedState.virtualizationState
        let clock = ContinuousClock()
        let started = clock.now
        let name = name
        let noteRefusal: (Int) -> Void = { count in
            Self.logger.notice(
                "Virtualization.framework refused \(name, privacy: .public)'s restore past its limit of machines (\(count))"
            )
        }
        // Apple: a software update can change the host so that a saved state no longer loads (ADR-0104).
        let noteFailure: (NSError) -> Void = { error in
            Self.logger.error(
                "\(name, privacy: .public)'s saved state did not load: \(error.domain, privacy: .public) \(error.code, privacy: .public)"
            )
        }
        do {
            try await FrameworkRefusal.restoring(refused: noteRefusal, failed: noteFailure) {
                try await FrameworkDeadline.run(within: limit, on: .main) { answer in
                    virtualMachine.restoreMachineStateFrom(url: url) { error in
                        answer(error.map { .failure($0) } ?? .success(()))
                    }
                }
            }
        } catch let passed as FrameworkDeadline.Passed {
            throw await notStarted(within: passed.after)
        }
        // Before the guest runs and before `onceRead`: a suspension stays for a later start, and a snapshot's machine
        // boots, which fails on the required disc in its turn.
        do {
            try await attachRestoredDiscs()
        } catch {
            if virtualMachine.canStop {
                try? await virtualMachine.stop()
            }
            end(with: .failed(String(describing: error)))
            throw MachineRestoreFailure.notRestored(String(describing: error))
        }
        if let servedShares, let sharesDevice {
            sharesDevice.share = servedShares
        }
        // Nothing of the guest leaves before it runs on a detached link.
        if detached {
            link?.detach()
        }
        // The restored machine is paused until the holds let it run.
        do {
            try onceRead()
        } catch {
            if virtualMachine.canStop {
                try? await virtualMachine.stop()
            }
            end(with: .failed(String(describing: error)))
            throw VirtualizationError.restoreFailed(String(describing: error))
        }
        if let failure = await applyHolds() {
            if virtualMachine.canStop {
                try? await virtualMachine.stop()
            }
            end(with: .failed(failure))
            throw VirtualizationError.restoreFailed(failure)
        }
        reportHolds()
        Self.logger.notice(
            "The framework restored \(self.name, privacy: .public) from \(size >> 20) MiB in \((clock.now - started) / .milliseconds(1), format: .fixed(precision: 0), privacy: .public) ms"
        )
        link?.cycle(after: Self.linkDownInterval)
        watchMicrophoneAccess()
        return RestoredMemory(savedAt: savedAt)
    }

    // Paused as for a snapshot, saved, and stopped without resuming; the disks and their copies need nothing more, as
    // the machine's own files are its disks. A save or commit that fails resumes it (ADR-0064).
    func suspend(into files: SavedStateFiles, commit: @escaping @Sendable (SavedMachine) throws -> Void) async throws
        -> SavedMachine
    {
        if case .unsupported(let reason) = memorySaving {
            throw VirtualizationError.suspendFailed(reason)
        }
        holds.beginSnapshot()
        if let failure = await applyHolds() {
            holds.endSnapshot()
            throw VirtualizationError.suspendFailed(failure)
        }
        guard virtualMachine.state == .paused else {
            holds.endSnapshot()
            await applyHolds()
            throw VirtualizationError.suspendFailed("the machine cannot pause now")
        }
        let clock = ContinuousClock()
        let started = clock.now
        let saved: SavedMachine
        do {
            do {
                try await saveMemory(to: files.virtualizationState)
            } catch {
                let shares = servedShares?.directories.keys.sorted() ?? []
                guard shares.isEmpty else {
                    throw VirtualizationError.suspendFailed(
                        "Apple Virtualization did not save it while it serves its shares "
                            + "\(shares.joined(separator: ", ")): \(error.localizedDescription)")
                }
                throw error
            }
            saved = try await Self.finishSave(files, files: persistentFiles, identifier: identifierToKeep)
            // A forced stop during the save turned the machine off: it ends stopped, not suspended.
            guard !hasEnded else {
                throw VirtualizationError.suspendFailed("the machine was turned off during the save")
            }
            try commit(saved)
        } catch {
            try? FileManager.default.removeItem(at: files.virtualizationState)
            try? FileManager.default.removeItem(at: files.machineIdentifier)
            holds.endSnapshot()
            await applyHolds()
            throw (error as? VirtualizationError) ?? VirtualizationError.suspendFailed(error.localizedDescription)
        }
        Self.logger.notice(
            "Suspended \(self.name, privacy: .public): held \((clock.now - started) / .seconds(1), format: .fixed(precision: 1), privacy: .public) s, \(saved.bytes >> 20) MiB saved"
        )
        if virtualMachine.canStop {
            try? await virtualMachine.stop()
        }
        end(with: .suspended)
        return saved
    }

    // Timed beside the restore: the framework's save is Apple's, which OSMates only measures (ADR-0064).
    private func saveMemory(to url: URL) async throws {
        let clock = ContinuousClock()
        let started = clock.now
        try await virtualMachine.saveMachineStateTo(url: url)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        Self.logger.notice(
            "The framework saved \(self.name, privacy: .public)'s memory, \(size >> 20) MiB in \((clock.now - started) / .milliseconds(1), format: .fixed(precision: 0), privacy: .public) ms"
        )
    }

    // The saved state and the machine's files on permanent storage, off the main thread.
    private static func finishSave(_ saved: SavedStateFiles, files: [URL], identifier: Data?) async throws
        -> SavedMachine
    {
        try await withCheckedThrowingContinuation { continuation in
            snapshotQueue.async {
                continuation.resume(
                    with: Result {
                        let state = saved.virtualizationState
                        guard chmod(state.path, 0o600) == 0 else {
                            throw VirtualizationError.suspendFailed(
                                "cannot protect \(state.path): \(String(cString: strerror(errno)))")
                        }
                        var written = [state] + files
                        if let identifier {
                            do {
                                try identifier.write(to: saved.machineIdentifier, options: .atomic)
                            } catch {
                                throw VirtualizationError.suspendFailed(
                                    "cannot write \(saved.machineIdentifier.path): \(error.localizedDescription)")
                            }
                            written.append(saved.machineIdentifier)
                        }
                        for file in written {
                            try flush(file, failing: VirtualizationError.suspendFailed)
                        }
                        let size = try state.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                        return SavedMachine(savedAt: .now, bytes: UInt64(size))
                    })
            }
        }
    }

    // The framework starts the machine's network as it starts the machine, so a machine with one names the host's
    // problem.
    private func notStarted(within limit: Duration) async -> any Error {
        guard hasNetwork else { return VirtualizationError.startTimedOut(after: limit) }
        return NetworkSetupError(
            HostNetworkProblem(step: .startMachine, cause: .noAnswer(afterMilliseconds: Int(limit / .milliseconds(1)))))
    }

    static func linkBinding(_ binding: VirtualizationEngine.NetworkBinding)
        -> NetworkLink<VZNetworkDeviceAttachment>
        .Binding
    {
        NetworkLink.Binding(make: binding.reattach, cyclesOnRestore: binding.cyclesOnRestore)
    }

    func detachNetwork() async {
        link?.detach()
    }

    func leaveNetwork() async {
        link?.leave()
    }

    func attachNetwork() async {
        await link?.attach()
    }

    // A machine another hold keeps paused stays paused. The framework's calls stay on the main actor; the flushes and
    // clones run on a queue of their own while the machine is paused (ADR-0053).
    func snapshot(into directory: URL, includingMemory: Bool) async throws {
        let clock = ContinuousClock()
        let started = clock.now
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw VirtualizationError.snapshotFailed(error.localizedDescription)
        }
        holds.beginSnapshot()
        if let failure = await applyHolds() {
            holds.endSnapshot()
            throw VirtualizationError.snapshotFailed(failure)
        }
        guard virtualMachine.state == .paused else {
            holds.endSnapshot()
            await applyHolds()
            throw VirtualizationError.snapshotFailed("the machine cannot pause now")
        }
        // The machine resumes whatever happens while it is paused, unless another hold keeps it.
        var failure: (any Error)?
        var splitting = Duration.zero
        do {
            if includingMemory {
                do {
                    try await saveMemory(to: SavedStateFiles(url: directory).virtualizationState)
                } catch {
                    // Apple documents no save of a machine whose shares are in use; such a failure names them
                    // (ADR-0082 point 1).
                    let shares = servedShares?.directories.keys.sorted() ?? []
                    guard shares.isEmpty else {
                        throw VirtualizationError.saveRefusedWithShares(shares, error.localizedDescription)
                    }
                    throw error
                }
            }
            splitting = try await copyPersistentFiles(into: directory)
        } catch {
            failure = error
        }
        holds.endSnapshot()
        if let resumeFailure = await applyHolds() {
            failure = failure ?? VirtualizationError.snapshotFailed(resumeFailure)
        }
        Self.logger.notice(
            "The snapshot held \(self.name, privacy: .public) for \((clock.now - started) / .seconds(1), format: .fixed(precision: 1), privacy: .public) s, \(splitting / .seconds(1), format: .fixed(precision: 1), privacy: .public) s of it splitting the copies of \(self.persistentFiles.map(\.lastPathComponent).joined(separator: ", "), privacy: .public)"
        )
        if let failure {
            throw VirtualizationError.snapshotFailed(
                (failure as? VirtualizationError)?.description ?? failure.localizedDescription)
        }
    }

    // Returns how long giving the copies their own data took.
    private func copyPersistentFiles(into directory: URL) async throws -> Duration {
        let (files, diskImages) = (persistentFiles, diskImages)
        return try await withCheckedThrowingContinuation { continuation in
            Self.snapshotQueue.async {
                continuation.resume(
                    with: Result {
                        var splitting = Duration.zero
                        for file in files {
                            try Self.flush(file, failing: VirtualizationError.snapshotFailed)
                            do {
                                splitting += try diskImages.clone(
                                    file, to: directory.appending(path: file.lastPathComponent))
                            } catch {
                                throw VirtualizationError.snapshotFailed(
                                    "cannot copy \(file.path): \(String(describing: error))")
                            }
                        }
                        return splitting
                    })
            }
        }
    }

    // So that a clone holds every write the guest synced.
    private nonisolated static func flush(_ file: URL, failing: (String) -> VirtualizationError) throws {
        let descriptor = open(file.path, O_RDWR)
        guard descriptor >= 0 else {
            throw failing("cannot open \(file.path): \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_FULLFSYNC) != -1 else {
            throw failing("cannot flush \(file.path): \(String(cString: strerror(errno)))")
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
        end(with: .stopped)
    }

    // The console's last bytes reach its log, which closes, before the machine reports its end.
    private func end(with event: MachineEvent) {
        guard !hasEnded else { return }
        hasEnded = true
        drives.removeAll()
        (displayView as? AcceleratedDisplayView)?.stop()
        ports?.stop()
        accelerated?.stop()
        guestInputLink?.cancel()
        windowInputContinuation?.finish()
        link?.end()
        monitor?.stop()
        liftEnd?.cancel()
        microphoneWatch?.cancel()
        let continuation = eventContinuation
        guard let console else {
            continuation.yield(event)
            continuation.finish()
            return
        }
        console.end {
            DispatchQueue.main.async {
                continuation.yield(event)
                continuation.finish()
            }
        }
    }

    // The display stream's newest frame, or a capture of a window the stream does not draw. A thumbnail scales the
    // frame of a stream that runs for someone else, and otherwise is one capture, which neither starts the stream nor
    // keeps it running (ADR-0047). A window macOS draws nothing of fails within a capture's deadline (ADR-0071). An
    // accelerated run's later displays read their own scanouts (ADR-0226).
    func screenshot(display index: Int, maxPixelSize: Int?) async throws -> Screenshot {
        let displayStream = try stream(of: index)
        if let maxPixelSize {
            var thumbnail = try await displayStream.thumbnail(maxPixelSize: maxPixelSize)
            thumbnail.display = index == 0 ? nil : index
            return thumbnail
        }
        let (image, frame) = try await displayStream.latest()
        return Screenshot(
            png: try DisplayCapture.png(image), width: image.width, height: image.height, frame: frame, display: index)
    }

    // At once once macOS was found to draw nothing of the window, with why (ADR-0071). The size, the frame and the
    // resize come from the stream's one read (ADR-0108).
    func displayState(display index: Int) async throws -> DisplayState {
        let displayStream = try stream(of: index)
        let (shown, undrawn) = await displayStream.state()
        return state(of: shown, undrawn: undrawn, display: index)
    }

    // Frames count only while a stream or captures run for a request (ADR-0071).
    var countedFrame: FrameID? { displayStream?.countedFrame() }

    func waitForDisplay(_ condition: DisplayCondition, timeout: Duration, display index: Int) async throws
        -> DisplayWait
    {
        let displayStream = try stream(of: index)
        let (shown, isSatisfied, undrawn) = await displayStream.wait(for: condition, timeout: timeout)
        return DisplayWait(state: state(of: shown, undrawn: undrawn, display: index), isSatisfied: isSatisfied)
    }

    // Display 0 is the window's; an accelerated run's later display is its port's while a monitor is connected to it
    // and the guest set it up (ADR-0188, ADR-0226).
    private func stream(of index: Int) throws -> DisplayStream {
        guard index != 0 else {
            guard let displayStream else { throw VirtualizationError.displayUnavailable }
            return displayStream
        }
        let port = try port(index)
        guard port.shown != nil else {
            throw VirtualizationError.captureFailed("the guest has not set display \(index) up yet")
        }
        return port.stream
    }

    // A display after the first of an accelerated run, while its port has a monitor (ADR-0226).
    private func port(_ index: Int) throws -> ScanoutPorts.Port {
        guard let ports, let port = ports.port(index) else {
            throw DisplayError.noSuchDisplay(index: index, count: ports?.count ?? 1)
        }
        guard ports.connected.contains(index) else {
            throw DisplayError.notConnected(index: index, connected: ports.connected)
        }
        return port
    }

    // The pointer is where input last put it, on its own display.
    private func state(of shown: FrameCounter.Shown, undrawn: String?, display index: Int = 0) -> DisplayState {
        let pointer = (guestInput?.pointer ?? input.pointer).flatMap { $0.display == index ? $0 : nil }
        return DisplayState(
            frame: shown.frame, width: shown.width, height: shown.height, pointer: pointer, undrawn: undrawn,
            isResizing: shown.isResizing)
    }

    // The frame is compared with the stream's read in the same stretch on the main actor as the synthesizer takes the
    // display's size, which the end of a reconfiguration sets for both.
    func perform(_ actions: [InputAction], shown frame: FrameID?) async throws {
        try await perform(actions, shown: frame, deadline: nil)
    }

    // As agents' input, with each press, move, scroll and character inside the gate.
    func performViewInput(_ actions: [InputAction], shown frame: FrameID?, deadline: InputDeadline) async throws {
        try await perform(actions, shown: frame, deadline: deadline)
    }

    // Through the framework's view, or an accelerated run's guest agent's devices, whose tablet each display's points
    // reach through the desktop's layout (ADR-0175, ADR-0226). The frame is of its first point's display.
    private func perform(_ actions: [InputAction], shown frame: FrameID?, deadline: InputDeadline?) async throws {
        guard let display, displayStream != nil else { throw VirtualizationError.displayUnavailable }
        let index = InputAction.frameDisplay(of: actions) ?? 0
        if index == 0 || frame != nil {
            let shown = try stream(of: index).frames.shown()
            try InputAction.check(actions, against: frame, shown: state(of: shown, undrawn: nil, display: index))
        }
        if let guestInput {
            let map =
                ports?.tabletMap(first: (display.width, display.height))
                ?? TabletMap(width: display.width, height: display.height)
            return try await guestInput.perform(actions, map: map, deadline: deadline)
        }
        guard let machineView else { throw VirtualizationError.displayUnavailable }
        if let point = actions.lazy.flatMap(\.points).first(where: { $0.display != 0 }) {
            throw DisplayError.noSuchDisplay(index: point.display, count: 1)
        }
        try await InputSynthesizer(
            view: machineView, display: display, state: input, keyboard: keyboard, pointer: pointer,
            deadline: deadline
        ).perform(actions)
    }

    // The guest's own capture: a view never opens, shows or captures the machine's window (ADR-0174 point 3).
    func viewSource() async throws -> any ViewSource {
        if let views { return views }
        guard display != nil, let displayStream else { throw VirtualizationError.displayUnavailable }
        guard let makeViewSource else { throw VirtualizationError.captureFailed("this process makes no views") }
        let made = makeViewSource(
            { [weak self] in
                guard let self else { throw VirtualizationError.guestAgentUnreachable("the machine ended") }
                return try await self.connectCapture()
            },
            { @MainActor [weak self, weak displayStream] in
                guard let self, let displayStream else { return nil }
                return self.state(of: displayStream.frames.shown(), undrawn: nil)
            })
        views = made
        return made
    }

    func perform(_ pointer: WindowPointer) async throws {
        throw VirtualizationError.inputFailed("the window's mouse and pinch go to machines on the OSMates engine only")
    }

    func releaseHeldInput() async {
        if let guestInput {
            return await guestInput.releaseHeld()
        }
        guard let machineView, let display else { return }
        await InputSynthesizer(
            view: machineView, display: display, state: input, keyboard: keyboard, pointer: pointer
        ).releaseHeld()
    }

    // MARK: - The guest agent's keyboard and tablet (ADR-0175)

    private enum GuestInputEnd: Equatable {
        case ended
        // No agent listens yet.
        case unreachable
        // The agent answered without opening it.
        case refused(GuestInputOpenFailure)
    }

    // From the start until the run ends: a second after each connection ends or the agent is not there yet, and 10
    // seconds after the agent refused, which says why once.
    private func openGuestInputs() {
        guard guestInput != nil, guestInputLink == nil else { return }
        guard openGuestInput != nil, guestAgent != nil else {
            Self.logger.error(
                "\(self.name, privacy: .public) has no keyboard or pointer: this process opens no guest agent input")
            return
        }
        guestInputLink = Task { [weak self] in
            var told: GuestInputOpenFailure?
            while !Task.isCancelled {
                guard let end = await self?.carryGuestInput() else { return }
                guard case .refused(let failure) = end else {
                    try? await Task.sleep(for: Self.guestInputRetry)
                    continue
                }
                if failure != told {
                    told = failure
                    Self.logger.notice("\(failure.description, privacy: .public)")
                }
                try? await Task.sleep(for: Self.guestInputUpdateRetry)
            }
        }
    }

    // One connection, attached while it lasts.
    private func carryGuestInput() async -> GuestInputEnd {
        guard let guestInput, let openGuestInput, let guestAgent, !hasEnded else { return .unreachable }
        let channel: any GuestInputChannel
        do {
            channel = try await openGuestInput(try await connectSocket(toPort: guestAgent.port))
        } catch let failure as GuestInputOpenFailure {
            return .refused(failure)
        } catch {
            return .unreachable
        }
        guard !hasEnded, !Task.isCancelled else {
            channel.close()
            return .ended
        }
        guestInput.attach(channel)
        followPointerAccess()
        Self.logger.notice("The guest agent opened the keyboard and tablet of \(self.name, privacy: .public)")
        do {
            for try await _ in channel.lights {}
            Self.logger.notice("The guest agent's input connection of \(self.name, privacy: .public) closed")
        } catch {
            Self.logger.error(
                "The guest agent's input connection of \(self.name, privacy: .public) ended: \(String(describing: error), privacy: .public)"
            )
        }
        guestInput.detach(channel)
        followPointerAccess()
        channel.close()
        return .ended
    }

    // The renderer holds the accelerated GPU's resources and contexts, which a save would not keep (ADR-0157).
    nonisolated static func memorySaving(of configuration: VZVirtualMachineConfiguration, accelerated: Bool)
        -> MemorySaving
    {
        guard !accelerated else { return .unsupported(AcceleratedGraphics.memoryNotSaved) }
        do {
            try configuration.validateSaveRestoreSupport()
            return VirtualMachineConfigurationBuilder.savedMemoryNeedsUSBDriver(configuration)
                ? .whileGuestDrivesUSB : .supported
        } catch {
            return .unsupported(
                "Apple Virtualization cannot save this machine's configuration: \(error.localizedDescription)")
        }
    }

    // A Mac display without a density is made for its window's screen, so that macOS can draw it sharp (ADR-0048). An
    // accelerated run's later display takes a size while its port has a monitor (ADR-0226).
    func resizeDisplay(_ index: Int, to requested: DisplaySpec) async throws -> DisplayDeviceResult {
        guard index == 0 else {
            let port = try port(index)
            guard let accelerated else { throw DisplayError.noSuchDisplay(index: index, count: 1) }
            guard await read(accelerated, display: index, requested) else { return Self.refused(requested) }
            port.scale = requested.scale
            return .acknowledged
        }
        if let accelerated {
            return await resizeAccelerated(accelerated, to: requested)
        }
        guard let graphicsDisplay else { throw VirtualizationError.displayUnavailable }
        do {
            if let macDisplay = graphicsDisplay as? VZMacGraphicsDisplay {
                let configuration: VZMacGraphicsDisplayConfiguration
                if requested.pixelsPerInch == nil, let screen = displayView?.window?.screen ?? NSScreen.main {
                    let scale = Double(requested.scale)
                    configuration = VZMacGraphicsDisplayConfiguration(
                        for: screen,
                        sizeInPoints: NSSize(
                            width: Double(requested.width) / scale, height: Double(requested.height) / scale))
                } else {
                    configuration = VZMacGraphicsDisplayConfiguration(
                        widthInPixels: requested.width, heightInPixels: requested.height,
                        pixelsPerInch: requested.macPixelsPerInch)
                }
                try macDisplay.reconfigure(configuration: configuration)
            } else {
                try graphicsDisplay.reconfigure(
                    sizeInPixels: CGSize(width: requested.width, height: requested.height))
            }
        } catch {
            return .failed(error.localizedDescription)
        }
        requestedScale = requested.scale
        return .acknowledged
    }

    // Done once the guest's driver read the size and EDID, or after `displayReadLimit`; its compositor sets the mode.
    private func resizeAccelerated(_ gpu: any AcceleratedDisplay, to requested: DisplaySpec) async
        -> DisplayDeviceResult
    {
        displayStream?.reconfigurationBegan()
        guard await read(gpu, display: 0, requested) else {
            if let shown = displayStream?.frames.shown() {
                displayStream?.reconfigurationEnded(width: shown.width, height: shown.height)
            }
            return Self.refused(requested)
        }
        requestedScale = requested.scale
        displayShows(width: requested.width, height: requested.height, density: nil)
        return .acknowledged
    }

    // Whether the GPU took the size, once the driver read it or after `displayReadLimit`; false for a size no EDID
    // describes. A later display's window follows the size the guest then sets its scanout up at.
    private func read(_ gpu: any AcceleratedDisplay, display index: Int, _ requested: DisplaySpec) async -> Bool {
        let answer = OneAnswer()
        return await withCheckedContinuation { continuation in
            answer.wait(continuation)
            guard gpu.resize(display: index, to: requested, read: { answer.give(true) }) else {
                return answer.give(false)
            }
            Task {
                try? await Task.sleep(for: Self.displayReadLimit)
                answer.give(true)
            }
        }
    }

    private static func refused(_ requested: DisplaySpec) -> DisplayDeviceResult {
        let limits = DisplaySpec.limits(engine: .virtualization, system: .linux, scale: requested.scale)
        return .failed("The accelerated GPU's display is \(limits); ask for another size.")
    }

    // MARK: - Displays as ports (ADR-0226)

    // A port connects or disconnects as a monitor plugs in; port 0 stays. A run on the framework's display has none.
    func setConnectedDisplays(_ connected: Set<Int>) async throws {
        guard let ports else {
            guard connected.subtracting([0]).isEmpty else {
                throw DisplayError.noSuchDisplay(index: connected.max() ?? 0, count: 1)
            }
            return
        }
        ports.connect(connected)
        followPointerAccess()
    }

    // The layout the guest agent reported, or why it can't read one; nil goes back to the device's guess.
    func setDesktopLayout(_ layout: DesktopLayout?, source: DesktopLayoutSource) async {
        ports?.setDesktopLayout(layout, source: source)
        followPointerAccess()
    }

    func machineDisplays() async -> MachineDisplays? {
        guard let ports, let display else { return nil }
        return ports.machineDisplays(first: display, tabletOpen: guestInput?.isConnected == true)
    }

    private func followPointerAccess() {
        ports?.followPointerAccess(display0: acceleratedInput, tabletOpen: guestInput?.isConnected == true)
    }

    func guestStepBegan(within limit: Duration) async {
        displayStream?.guestStepBegan(within: limit)
    }

    func guestStepEnded(answered: Bool) async {
        displayStream?.guestStepEnded(answered: answered)
    }

    // One folder of the Mac per share under the device's tag, each checked as the engine's file server checks it,
    // off the main actor since macOS may ask the person about it (ADR-0082). Set before the start, at a restore and
    // while the machine runs.
    func setShares(_ shares: [SharedFolder], outside protected: [URL]) async throws -> [ShareStatus] {
        guard let sharesDevice else { throw VirtualizationError.sharesUnavailable }
        let check = checkShareFolder
        let checked = await Task.detached {
            var accepted: [URL] = []
            return shares.map { share -> (SharedFolder, Result<URL, any Error>) in
                let result = Result { try check(share, protected, accepted) }
                if case .success(let folder) = result { accepted.append(folder) }
                return (share, result)
            }
        }.value
        var directories: [String: VZSharedDirectory] = [:]
        var statuses: [ShareStatus] = []
        for (share, result) in checked {
            let folder: URL
            do {
                folder = try result.get()
            } catch {
                statuses.append(ShareStatus(share: share, problem: String(describing: error)))
                continue
            }
            do {
                try VZMultipleDirectoryShare.validateName(share.name)
            } catch {
                statuses.append(ShareStatus(share: share, problem: error.localizedDescription))
                continue
            }
            directories[share.name] = VZSharedDirectory(url: folder, readOnly: share.readOnly)
            statuses.append(ShareStatus(share: share))
        }
        let served = VZMultipleDirectoryShare(directories: directories)
        sharesDevice.share = served
        servedShares = served
        return statuses
    }

    private var sharesDevice: VZVirtioFileSystemDevice? {
        virtualMachine.directorySharingDevices.lazy.compactMap { $0 as? VZVirtioFileSystemDevice }
            .first { $0.tag == SharedFolder.tag }
    }

    func setRealTimeClock(_ offset: RealTimeClockOffset) async throws {
        throw VirtualizationError.realTimeClockUnavailable
    }

    // Kept for the next start: the run's streams stay (ADR-0144). A Linux machine without settings has no device.
    func setSound(_ settings: SoundSettings) async throws {
        guard sound != nil else { throw SoundError.notOnThisMachine }
        sound?.settings = settings
        publishSound()
    }

    func setAgentDrives(_ drives: Bool) async {
        sound?.agentDrives = drives
        publishSound()
    }

    // MARK: - Discs (ADR-0152)

    var takesDiscs: Bool {
        get async { drives.count > 0 && !virtualMachine.usbControllers.isEmpty }
    }

    // The clone and its device, made off the main queue, before the drive's disc goes.
    func prepareDisc(_ disc: OpenedDisc, for index: Int, within limit: Duration) async throws -> any PreparedDisc {
        _ = try discController(index)
        do {
            return try await drives.prepare(disc, for: index, within: limit)
        } catch {
            throw ServiceError.discUnavailable(disc: disc.name, reason: error)
        }
    }

    // Attached on the machine's queue within `limit`; one attached later goes again. The framework says nothing of the
    // guest's own eject, so the disc stays until the person ejects it.
    func insertDisc(_ disc: any PreparedDisc, into index: Int, within limit: Duration) async throws -> DiscStatus {
        guard let disc = disc as? FrameworkDisc else {
            throw ServiceError.controlFailed("\(disc.opened.name) was not prepared for Apple Virtualization.")
        }
        let controller = try discController(index)
        let uuid = drives.uuid(of: index)
        let device = VZUSBMassStorageDevice(configuration: disc.device)
        let late: @Sendable (Result<Void, any Error>) -> Void = { [weak self] result in
            guard case .success = result else { return }
            Task { @MainActor in await self?.detachLate(index, uuid: uuid) }
        }
        do {
            try await FrameworkDeadline.run(within: limit, on: .main, late: late) { answer in
                controller.attach(device: device) { error in answer(error.map { .failure($0) } ?? .success(())) }
            }
        } catch {
            throw ServiceError.discUnavailable(disc: disc.opened.name, reason: .unreadable(error.frameworkReason))
        }
        drives.put(FrameworkDrives.Disc(opened: disc.opened, clone: disc.clone), in: index)
        Self.logger.notice(
            "\(self.name, privacy: .public): \(disc.opened.name, privacy: .public) is in disc drive \(index + 1)")
        return DiscStatus(drive: index + 1, disc: disc.opened.path)
    }

    // At once: the framework's device leaves the guest as a USB disk pulled out.
    func ejectDisc(from index: Int, force: Bool) async throws -> DiscEject {
        let controller = try discController(index)
        guard drives.discs[index] != nil else { return .empty }
        let uuid = drives.uuid(of: index)
        if let device = controller.usbDevices.first(where: { $0.uuid == uuid }) {
            do {
                try await controller.detach(device: device)
            } catch {
                throw ServiceError.controlFailed("The disc did not leave \(name): \(error.frameworkReason).")
            }
        }
        drives.put(nil, in: index)
        return .ejected
    }

    func discs() async -> [DiscStatus] {
        (0..<drives.count).map { DiscStatus(drive: $0 + 1, disc: drives.discs[$0]?.opened.path) }
    }

    private func discController(_ index: Int) throws -> VZUSBController {
        guard index >= 0, index < drives.count, let controller = virtualMachine.usbControllers.first else {
            throw ServiceError.discNotNow(machine: name, .atStart)
        }
        return controller
    }

    // A restore's configuration has no disc: the saved ones go on before the guest runs, as new USB disks, which loads
    // every save. A required disc that does not go on fails the restore.
    private func attachRestoredDiscs() async throws {
        let controller = virtualMachine.usbControllers.first
        for (index, disc) in drives.discs.sorted(by: { $0.key < $1.key }) {
            var reason = Self.noDiscController
            if let controller {
                do {
                    let device = VZUSBMassStorageDevice(
                        configuration: try VirtualMachineConfigurationBuilder.discDevice(
                            disc.clone, uuid: drives.uuid(of: index)))
                    try await controller.attach(device: device)
                    continue
                } catch {
                    reason = error.frameworkReason
                }
            }
            if let event = try drives.restoreFailed(index, reason: .unreadable(reason)) {
                eventContinuation.yield(event)
            }
        }
    }

    static let noDiscController = "its saved memory has no USB controller for discs"

    // Unless another disc went in the drive meanwhile; the runner removed its clone.
    private func detachLate(_ index: Int, uuid: UUID) async {
        guard drives.discs[index] == nil, let controller = virtualMachine.usbControllers.first,
            let device = controller.usbDevices.first(where: { $0.uuid == uuid })
        else { return }
        try? await controller.detach(device: device)
    }

    // The account and the agent a macOS guest makes on its first boot (ADR-0080), or a boot in macOS Recovery, which
    // the spec never asks of the same start (ADR-0237).
    private func startOptions() throws -> VZMacOSVirtualMachineStartOptions? {
        if let provisioning {
            // The engine refused the spec already on a Mac without it (ADR-0221).
            guard #available(macOS 27.0, *) else {
                throw VirtualizationError.startFailed(HostMacOS.unavailable(.macGuestProvisioning))
            }
            return try Self.startOptions(provisioning)
        }
        guard startsInRecovery else { return nil }
        let options = VZMacOSVirtualMachineStartOptions()
        options.startUpFromMacOSRecovery = true
        return options
    }

    @available(macOS 27.0, *)
    private static func startOptions(_ provisioning: GuestProvisioning) throws -> VZMacOSVirtualMachineStartOptions {
        let account = VZMacGuestProvisioningOptions()
        account.fullName = provisioning.fullName
        account.username = provisioning.user
        account.password = provisioning.password
        account.logsInAutomatically = true
        account.enablesRemoteLogin = provisioning.enablesRemoteLogin
        let options = VZMacOSVirtualMachineStartOptions()
        do {
            try options.setGuestProvisioning(account)
        } catch {
            throw VirtualizationError.startFailed(error.localizedDescription)
        }
        return options
    }

    // MARK: - USB passthrough (ADR-0191)

    func takeUSB(from devices: FrameworkUSBDevices?) {
        usb = devices?.make { [weak self] registryID in
            self?.eventContinuation.yield(.usbDeviceLeft(registryID: registryID))
        }
        if let usb, let controller = virtualMachine.usbControllers.first {
            usb.follow(controller)
        }
    }

    // Only on the xHCI controller the run started with, and only with the worker's follower.
    var usbRefusal: USBRefusal? {
        get async {
            guard usb != nil else { return .notOnThisEngine }
            return virtualMachine.usbControllers.isEmpty ? .noController : nil
        }
    }

    func attachUSB(_ device: HostUSBDevice) async throws {
        guard let controller = virtualMachine.usbControllers.first else { throw USBRefusal.noController }
        guard let usb else { throw USBRefusal.notOnThisEngine }
        let uuid = try await usb.attach(device, to: controller)
        Self.logger.notice(
            "\(self.name, privacy: .public): \(device.hexID, privacy: .public) is attached as \(uuid.uuidString, privacy: .public)"
        )
    }

    func detachUSB(registryID: UInt64) async throws {
        try await usb?.detach(registryID: registryID, fallback: virtualMachine.usbControllers.first)
    }

    func soundStatus() async -> SoundStatus? {
        readMicrophoneAccess()
        return sound?.status
    }

    private func readMicrophoneAccess() {
        if let microphoneAccess, sound != nil {
            sound?.access = microphoneAccess()
        }
    }

    // A change of the settings, of whether an agent drives or of macOS's answer; nothing else reaches the window.
    @discardableResult
    private func publishSound() -> Bool {
        readMicrophoneAccess()
        guard let sound else { return false }
        if sound.report != reportedSound {
            reportedSound = sound.report
            eventContinuation.yield(.sound(sound.report))
        }
        return sound.watchesAccess
    }

    private func watchMicrophoneAccess() {
        guard sound?.watchesAccess == true, microphoneWatch == nil, !hasEnded else { return }
        microphoneWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.microphoneAccessCheck)
                guard !Task.isCancelled, let self, self.publishSound() else { return }
            }
        }
    }

    // From the display stream of the worker's window, and while it gives none, a capture a second (ADR-0101 point 13).
    // A video is of display 0, as a remote view is (ADR-0226).
    func recordVideo(display index: Int, into file: URL, limits: VideoLimits) async throws -> any VideoRecording {
        guard index == 0 else { throw VirtualizationError.captureFailed("a video records display 0 alone") }
        guard let display, let displayStream else { throw VirtualizationError.displayUnavailable }
        guard let makeVideo else { throw VirtualizationError.captureFailed("this process writes no video") }
        return try makeVideo(file, display.width, display.height, limits) { @MainActor [weak displayStream] last in
            await displayStream?.videoFrame(after: last)
        }
    }

    func connectGuestAgent() async throws -> GuestAgentConnection {
        try await connectAgent(on: \.port)
    }

    func connectSetUpAgent() async throws -> GuestAgentConnection {
        try await connectAgent(on: \.setUpPort)
    }

    // Another connection to the agent's port, which `dns/open` turns into the guest's DNS (ADR-0015, amended).
    func openGuestDNS() async throws -> any GuestDNSChannel {
        guard let openGuestDNSConnection, let guestAgent else { throw GuestDNSOpenFailure.unavailable }
        return try await openGuestDNSConnection(try await connectSocket(toPort: guestAgent.port))
    }

    // A second connection to the agent's port, which `capture/open` turns into the capture's (ADR-0174 point 4).
    func connectCapture() async throws -> FileHandle {
        guard let guestAgent else { throw VirtualizationError.guestAgentUnreachable("the machine has no agent") }
        return try await connectSocket(toPort: guestAgent.port)
    }

    private func connectAgent(on port: KeyPath<VirtualizationEngine.GuestAgentEndpoint, UInt32>) async throws
        -> GuestAgentConnection
    {
        guard let guestAgent else {
            throw VirtualizationError.guestAgentUnreachable("the machine has no socket device")
        }
        let connection = try await connectSocket(toPort: guestAgent[keyPath: port])
        let pausedTime = pausedTime
        return try await guestAgent.connect(connection) {
            pausedTime.held
        }
    }

    private func connectSocket(toPort port: UInt32) async throws -> FileHandle {
        guard let device = virtualMachine.socketDevices.first as? VZVirtioSocketDevice else {
            throw VirtualizationError.guestAgentUnreachable("the machine has no socket device")
        }
        let descriptor: Int32
        do {
            descriptor = try await withCheckedThrowingContinuation { continuation in
                device.connect(toPort: port) { result in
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
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func reconnectNetwork(to sharedNetwork: NetworkLease?) async throws {
        guard let rebindNetwork, let link, !hasEnded else { return }
        let binding = try await rebindNetwork(sharedNetwork)
        await link.rejoin(
            Self.linkBinding(binding), attachment: (binding.attachment, binding.retainedObject),
            after: Self.linkDownInterval)
    }
}

// The framework calls these on the machine's queue, the main queue here.
extension VirtualizationMachine: @MainActor VZGraphicsDisplayObserver {
    // New frames are expected at another size or configuration: none is good for pointer input until the end
    // (ADR-0108).
    func displayDidBeginReconfiguration(_ graphicsDisplay: VZGraphicsDisplay) {
        displayStream?.reconfigurationBegan()
    }

    func displayDidEndReconfiguration(_ graphicsDisplay: VZGraphicsDisplay) {
        let size = graphicsDisplay.sizeInPixels
        displayShows(
            width: Int(size.width), height: Int(size.height),
            density: (graphicsDisplay as? VZMacGraphicsDisplay)?.pixelsPerInch)
    }

    // The end of a reconfiguration, at the size the display shows from now on.
    private func displayShows(width: Int, height: Int, density: Int?) {
        displayStream?.reconfigurationEnded(width: width, height: height)
        guard let current = display, width >= 1, height >= 1 else { return }
        let shown = DisplaySpec(
            width: width, height: height, scale: requestedScale ?? current.scale,
            pixelsPerInch: density ?? current.pixelsPerInch)
        guard shown != current else { return }
        display = shown
        acceleratedInput?.shown = shown
        eventContinuation.yield(.displayChanged(shown))
    }
}

// The first of several answers, to a caller that waits for one.
private final class OneAnswer: Sendable {
    private let state = Mutex<(waiter: CheckedContinuation<Bool, Never>?, answer: Bool?)>((nil, nil))

    func wait(_ continuation: CheckedContinuation<Bool, Never>) {
        let answered = state.withLock { state -> Bool? in
            guard state.answer == nil else { return state.answer }
            state.waiter = continuation
            return nil
        }
        if let answered {
            continuation.resume(returning: answered)
        }
    }

    func give(_ answer: Bool) {
        let waiter = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard state.answer == nil else { return nil }
            state.answer = answer
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: answer)
    }
}

extension VirtualizationMachine: @MainActor VZVirtualMachineDelegate {
    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        end(with: .stopped)
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
        end(with: .failed(error.localizedDescription))
    }

    func virtualMachine(
        _ virtualMachine: VZVirtualMachine,
        networkDevice: VZNetworkDevice,
        attachmentWasDisconnectedWithError error: any Error
    ) {
        let error = error as NSError
        // An attachment taken off on purpose is no lost network (ADR-0086).
        guard link?.losesNetworkOnDisconnect ?? true else {
            Self.logger.notice(
                "\(self.name, privacy: .public)'s detached network reported \(error.domain, privacy: .public) \(error.code)"
            )
            return
        }
        eventContinuation.yield(.networkLost("\(error.localizedDescription) (\(error.domain) \(error.code))"))
    }
}

// The writable disk images' sizes and modification times, read at most once a second; each change of one counts.
struct DiskImageChanges {
    static let interval = Duration.seconds(1)

    private let files: [URL]

    var firstFile: URL? { files.first }
    private var stamps: [URL: [Int64]] = [:]
    private var readAt: ContinuousClock.Instant?
    private(set) var count: UInt64 = 0

    init(files: [URL]) {
        self.files = files
    }

    mutating func read(at now: ContinuousClock.Instant) -> UInt64 {
        if let readAt, now - readAt < Self.interval { return count }
        readAt = now
        for file in files {
            var status = stat()
            guard stat(file.path, &status) == 0 else { continue }
            let stamp = [
                Int64(status.st_size), Int64(status.st_mtimespec.tv_sec), Int64(status.st_mtimespec.tv_nsec),
            ]
            if let known = stamps[file], known != stamp {
                count += 1
            }
            stamps[file] = stamp
        }
        return count
    }
}

// Where the person's and agents' input goes.
enum InputPath: Equatable {
    // The framework's view, to the framework's keyboard and pointer.
    case frameworkView
    // The guest agent's keyboard and tablet: without the framework's display its view gives its devices nothing
    // (ADR-0175).
    case guestAgent
    // A machine without a display takes none.
    case none

    init(display: DisplaySpec?, accelerated: Bool) {
        self = display == nil ? .none : accelerated ? .guestAgent : .frameworkView
    }
}
