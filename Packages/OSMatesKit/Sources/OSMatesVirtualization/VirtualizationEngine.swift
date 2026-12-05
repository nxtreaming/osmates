import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout
import Virtualization
import os

// Machines run on the main queue, so the engine and its machines are isolated to the main actor.
@MainActor
public final class VirtualizationEngine: VirtualMachineEngine {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "virtualization")
    public struct NetworkBinding {
        public var attachment: VZNetworkDeviceAttachment
        // What keeps the attachment working: a vmnet network, or the filter's socket pair and port.
        public var retainedObject: AnyObject?
        // Another attachment of the binding's kind on its network, with what keeps it working: after a detach, and
        // where `cyclesOnRestore`, after a restore (ADR-0078, ADR-0086).
        public var reattach: @MainActor () async -> (VZNetworkDeviceAttachment, AnyObject?)?
        public var cyclesOnRestore: Bool

        public init(
            attachment: VZNetworkDeviceAttachment, retainedObject: AnyObject? = nil,
            reattach: @escaping @MainActor () async -> (VZNetworkDeviceAttachment, AnyObject?)?, cyclesOnRestore: Bool
        ) {
            self.attachment = attachment
            self.retainedObject = retainedObject
            self.reattach = reattach
            self.cyclesOnRestore = cyclesOnRestore
        }
    }

    // The composition root passes it in: the network can come from vmnet or from the daemon, and a machine on NAT takes
    // a network of its worker's own, which follows the Mac's uplink (ADR-0078); a filtered run's attachment is a file
    // handle through the worker's filter (ADR-0086). A network that does not start throws NetworkSetupError.
    public typealias NetworkBinder =
        @MainActor (NetworkAttachment, NetworkLease?, EgressPath) async throws -> NetworkBinding

    // The composition root passes it in, because windows belong to the app; with the person's way to the guest.
    public typealias DisplayPresenter = @MainActor (NSView, VirtualMachineSpec, VirtualizationDisplayInput) -> Void
    // An accelerated Linux run's displays after the first, each for a window of its own, right after the first's
    // (ADR-0226).
    public typealias FurtherDisplayPresenter = @MainActor ([DisplayWindowSource]) -> Void

    // The composition root passes it in, because the agent's protocol belongs to another adapter: `input/open` on a
    // connection to the agent's port, for an accelerated run's keyboard and tablet (ADR-0175).
    public typealias GuestInputOpener = @Sendable (FileHandle) async throws -> any GuestInputChannel

    // The composition root passes it in for the same reason: `dns/open` on a connection to the agent's port, for a
    // Linux guest's DNS (ADR-0015, amended).
    public typealias GuestDNSOpener = @Sendable (FileHandle) async throws -> any GuestDNSChannel

    // The composition root passes it in, because the agent's protocol belongs to another adapter (ADR-0016).
    // `frozenTime` is how long the machine has been paused, which the agent's reply deadlines leave out (ADR-0053).
    public struct GuestAgentEndpoint: Sendable {
        public typealias Connect =
            @Sendable (FileHandle, _ frozenTime: @escaping @Sendable () -> Duration) async throws
            -> GuestAgentConnection

        public var port: UInt32
        // Where a macOS creation's set-up agent listens as the account (ADR-0080).
        public var setUpPort: UInt32
        public var connect: Connect

        public init(port: UInt32, setUpPort: UInt32, connect: @escaping Connect) {
            self.port = port
            self.setUpPort = setUpPort
            self.connect = connect
        }
    }

    // A recording's video, which another adapter writes from the display's frames: the file, the size it keeps and
    // its limits (ADR-0101 point 13).
    public typealias VideoMaker =
        @Sendable (_ file: URL, _ width: Int, _ height: Int, _ limits: VideoLimits, _ frames: @escaping VideoFrames)
        throws -> any VideoRecording
    // The display's newest picture when its frame is not `after`.
    public typealias VideoFrames = @Sendable (_ after: FrameID?) async -> (image: CGImage, frame: FrameID)?

    // The worker's picture for a machine's views: the guest's own capture over a connection `connect` opens to the
    // agent's port, placed in the display `display` reads (ADR-0174 point 3).
    public typealias ViewSourceMaker =
        @Sendable (
            _ connect: @escaping @Sendable () async throws -> FileHandle,
            _ display: @escaping @Sendable () async -> DisplayState?
        ) -> any ViewSource

    // Made by the worker's composition root from the libraries its bundle embeds; runs on the GPU's thread.
    public typealias GPURendererMaker = @Sendable () throws -> any GPURenderer

    // FUSEServer.checkFolder, which the worker's composition root hands in (ADR-0082).
    public typealias ShareFolderCheck =
        @Sendable (SharedFolder, _ protected: [URL], _ others: [URL]) throws -> URL

    // The Mac's side of a machine's sound device, read and never asked: whether the Mac has a default input, and
    // macOS's answer for this worker, which macOS asks when the framework opens that input (ADR-0144).
    public struct FrameworkSoundHost: Sendable {
        public var hasInput: @Sendable () -> Bool
        public var microphoneAccess: @Sendable () -> MicrophoneAccess

        public init(
            hasInput: @escaping @Sendable () -> Bool, microphoneAccess: @escaping @Sendable () -> MicrophoneAccess
        ) {
            self.hasInput = hasInput
            self.microphoneAccess = microphoneAccess
        }
    }

    private let bindNetwork: NetworkBinder
    private let presentDisplay: DisplayPresenter
    private let presentFurtherDisplays: FurtherDisplayPresenter?
    private let guestAgent: GuestAgentEndpoint
    private let macGuestTools: URL?
    private let diskImages: any DiskImageCopier
    private let checkShareFolder: ShareFolderCheck
    private let consoleLogs: any ConsoleLogs
    private let reserve: @Sendable (VirtualMachineID) -> UInt64
    private let diskCaching: @Sendable (VirtualMachineID) -> VZDiskImageCachingMode?
    private let rootDiskImage: @Sendable (VirtualMachineID) -> URL?
    private let makeVideo: VideoMaker?
    private let makeViewSource: ViewSourceMaker?
    private let sound: FrameworkSoundHost?
    private let discImages: (any DiscImages)?
    private let makeGPURenderer: GPURendererMaker?
    private let openGuestInput: GuestInputOpener?
    private let openGuestDNS: GuestDNSOpener?
    // A macOS machine's display takes them.
    private let fileDrags: (drop: FileDropHandler, dragOut: FileDragOut)?
    // The composition root passes it in, because the person's devices are AccessoryAccess's adapter's (ADR-0191).
    private let usbDevices: FrameworkUSBDevices?

    // - macGuestTools: a folder that macOS guests see at /Volumes/My Shared Files, with the agent's installer and the
    //   agent binary its set-up runs.
    // - reserve: the base of a machine's reserve of room, which a test may raise (ADR-0073).
    // - diskCaching: the caching of a machine's disks for a test's control row; nil caches them.
    // - rootDiskImage: an ASIF image a measurement attaches in place of a machine's root disk; nil attaches the
    //   bundle's (ADR-0124).
    // - makeVideo: without it, machines record no video.
    // - makeViewSource: without it, no paired Mac views a machine.
    // - sound: without it, no run records the Mac's input and the microphone's answer stays unknown.
    // - makeGPURenderer: without it, every Linux display is the framework's.
    // - openGuestInput: without it, a Linux display on the accelerated GPU takes no input.
    // - openGuestDNS: without it, a Linux guest's DNS keeps the servers its network gives.
    // - fileDrags: without them, no display takes files dropped on it or dragged off it (ADR-0043).
    // - usbDevices: without them, no run takes a USB device of the Mac's.
    // - presentFurtherDisplays: without it, an accelerated run's displays after the first have no window.
    public init(
        bindNetwork: @escaping NetworkBinder,
        presentDisplay: @escaping DisplayPresenter,
        presentFurtherDisplays: FurtherDisplayPresenter? = nil,
        guestAgent: GuestAgentEndpoint,
        macGuestTools: URL? = nil,
        diskImages: any DiskImageCopier,
        checkShareFolder: @escaping ShareFolderCheck,
        consoleLogs: any ConsoleLogs,
        reserve: @escaping @Sendable (VirtualMachineID) -> UInt64 = { _ in HostRoom.reserve },
        diskCaching: @escaping @Sendable (VirtualMachineID) -> VZDiskImageCachingMode? = { _ in nil },
        rootDiskImage: @escaping @Sendable (VirtualMachineID) -> URL? = { _ in nil },
        makeVideo: VideoMaker? = nil,
        makeViewSource: ViewSourceMaker? = nil,
        sound: FrameworkSoundHost? = nil,
        discImages: (any DiscImages)? = nil,
        makeGPURenderer: GPURendererMaker? = nil,
        openGuestInput: GuestInputOpener? = nil,
        openGuestDNS: GuestDNSOpener? = nil,
        fileDrags: (drop: FileDropHandler, dragOut: FileDragOut)? = nil,
        usbDevices: FrameworkUSBDevices? = nil
    ) {
        self.usbDevices = usbDevices
        self.openGuestInput = openGuestInput
        self.openGuestDNS = openGuestDNS
        self.fileDrags = fileDrags
        self.discImages = discImages
        self.makeGPURenderer = makeGPURenderer
        self.makeVideo = makeVideo
        self.makeViewSource = makeViewSource
        self.sound = sound
        self.checkShareFolder = checkShareFolder
        self.bindNetwork = bindNetwork
        self.presentDisplay = presentDisplay
        self.presentFurtherDisplays = presentFurtherDisplays
        self.guestAgent = guestAgent
        self.macGuestTools = macGuestTools
        self.diskImages = diskImages
        self.consoleLogs = consoleLogs
        self.reserve = reserve
        self.diskCaching = diskCaching
        self.rootDiskImage = rootDiskImage
    }

    public func makeMachine(
        for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?, networkPath: EgressPath, discs: MachineDiscs,
        macOS: HostMacOS
    ) async throws -> any RunningMachine {
        await diskImages.separateDisks(of: spec)
        // osmatesd makes a set-up boot only where the Mac has it (ADR-0221).
        if spec.provisioning != nil, !macOS.has(.macGuestProvisioning) {
            throw VirtualizationError.startFailed(HostMacOS.unavailable(.macGuestProvisioning))
        }
        // Before the network is bound, so that a refusal holds no lease; a restore keeps the store its memory knows.
        if case .uefi(let boot) = spec.boot, let secureBoot = boot.secureBoot, spec.savedState == nil {
            try SecureBootStore.apply(secureBoot, at: boot.variableStore, macOS: macOS)
        }
        var networkBinding: (binding: NetworkBinding, rebind: VirtualizationMachine.Rebind)?
        if let network = spec.network {
            let bindNetwork = bindNetwork
            networkBinding = (
                try await bindNetwork(network, sharedNetwork, networkPath),
                rebind: { lease in try await bindNetwork(network, lease, networkPath) }
            )
        }
        // An installer's console input types into a pipe of its own (ADR-0156).
        let console = spec.serialConsoleLog.map {
            (log: $0, pipe: Pipe(), input: spec.consoleInput.map { (words: $0, pipe: Pipe()) })
        }
        let caching = diskCaching(spec.id)
        let rootDisk = rootDiskImage(spec.id)
        let runSound = Self.soundState(for: spec, host: sound)
        var built = spec
        built.frameworkSound = runSound?.thisRun
        var drives = try await FrameworkDrives.make(for: spec, discs: discs, images: discImages)
        var accelerated = acceleratedGPU(for: spec, macOS: macOS)
        let configuration: VZVirtualMachineConfiguration
        do {
            let builder = VirtualMachineConfigurationBuilder(macGuestTools: macGuestTools)
            func make(gpu: (any AcceleratedDisplay)?) throws -> VZVirtualMachineConfiguration {
                try builder.makeConfiguration(
                    for: built, networkAttachment: networkBinding?.binding.attachment,
                    console: console?.pipe.fileHandleForWriting,
                    consoleInput: console?.input?.pipe.fileHandleForReading,
                    diskCaching: caching, rootDiskImage: rootDisk, discs: drives.clones, accelerated: gpu)
            }
            if let gpu = accelerated {
                do {
                    configuration = try make(gpu: gpu)
                } catch {
                    Self.logger.error(
                        "\(spec.name, privacy: .public) runs on the framework's display: its accelerated GPU was refused: \(String(describing: error), privacy: .public)"
                    )
                    gpu.stop()
                    accelerated = nil
                    configuration = try make(gpu: nil)
                }
            } else {
                configuration = try make(gpu: nil)
            }
        } catch {
            accelerated?.stop()
            drives.removeAll()
            throw error
        }
        var persistentFiles = spec.disks.filter { !$0.readOnly }.map(\.image)
        switch spec.boot {
        case .uefi(let boot): persistentFiles.append(boot.variableStore)
        case .macOS(let boot): persistentFiles.append(boot.auxiliaryStorage)
        case .linuxKernel, .firmware: break
        }
        if let caching {
            Self.logger.notice(
                "The disks of \(spec.name, privacy: .public) use the test's caching mode \(caching.rawValue)")
        }
        let (reserve, id) = (reserve, spec.id)
        let machine: VirtualizationMachine
        do {
            machine = try VirtualizationMachine(
                name: spec.name, configuration: configuration, network: networkBinding, display: spec.display,
                persistentFiles: persistentFiles,
                identifierToKeep: VirtualMachineConfigurationBuilder.identifierToKeep(for: spec, in: configuration),
                diskImages: diskImages, guestAgent: guestAgent,
                provisioning: spec.provisioning, startsInRecovery: spec.startsInRecovery,
                keyboard: FrameworkKeyboard(configuration.keyboards),
                pointer: FrameworkPointer(configuration.pointingDevices), checkShareFolder: checkShareFolder,
                console: console.map { console in
                    (
                        console.pipe.fileHandleForReading, console.log, consoleLogs,
                        console.input.map { ConsolePrompts($0.words, writingTo: $0.pipe.fileHandleForWriting) }
                    )
                },
                room: (
                    persistentFiles + [spec.machineIdentifierFile?.deletingLastPathComponent()].compactMap(\.self),
                    { reserve(id) }
                ), makeVideo: makeVideo, makeViewSource: makeViewSource,
                sound: runSound.map { (state: $0, access: sound?.microphoneAccess) },
                drives: drives, accelerated: accelerated, connectedDisplays: spec.displays,
                openGuestInput: openGuestInput,
                openGuestDNS: spec.system == .linux ? openGuestDNS : nil,
                fileDrags: spec.system == .macOS ? fileDrags : nil)
        } catch {
            accelerated?.stop()
            drives.removeAll()
            throw error
        }
        machine.takeUSB(from: macOS.has(.usbPassthrough) ? usbDevices : nil)
        if let view = machine.displayView, let input = machine.displayInput {
            presentDisplay(view, spec, input)
            let further = machine.furtherDisplays
            if let presentFurtherDisplays, !further.isEmpty {
                presentFurtherDisplays(further)
            }
        }
        return machine
    }

    // Nil for the framework's display: a Mac without custom virtio devices, a renderer that did not start, or a restore
    // of memory saved with that device.
    private func acceleratedGPU(for spec: VirtualMachineSpec, macOS: HostMacOS) -> (any AcceleratedDisplay)? {
        guard spec.hasAcceleratedGraphics, let display = spec.display else { return nil }
        guard macOS.has(.linuxGraphicsOnVirtualization), #available(macOS 27.0, *) else {
            Self.logger.notice(
                "\(spec.name, privacy: .public) runs on the framework's display: \(HostMacOS.needs(.linuxGraphicsOnVirtualization), privacy: .public) is needed for 3D acceleration on Apple Virtualization"
            )
            return nil
        }
        guard spec.savedState == nil else {
            Self.logger.notice(
                "\(spec.name, privacy: .public) restores on the framework's display, which its saved memory has")
            return nil
        }
        guard let makeGPURenderer else {
            Self.logger.error(
                "\(spec.name, privacy: .public) runs on the framework's display: this process has no GPU renderer")
            return nil
        }
        do {
            return try AcceleratedGPU(
                display: display, scanouts: spec.scanouts, connected: spec.displays,
                highDynamicRange: spec.highDynamicRange == true, renderer: makeGPURenderer)
        } catch {
            Self.logger.error(
                "\(spec.name, privacy: .public) runs on the framework's display: \(String(describing: error), privacy: .public)"
            )
            return nil
        }
    }

    // The Mac's input is read at most once a run, so that the status and saved memory say what the configuration got;
    // a restore keeps the saved run's source or its lack of one (ADR-0144 point 8).
    static func soundState(for spec: VirtualMachineSpec, host: FrameworkSoundHost?) -> FrameworkSoundState? {
        guard spec.takesSound else { return nil }
        return FrameworkSoundState(
            settings: spec.sound ?? .quiet,
            thisRun: (spec.frameworkSound ?? .silent).built { host?.hasInput() == true },
            access: host?.microphoneAccess())
    }

    // Apple's "Installing macOS on a virtual machine"; the auxiliary storage is made for the image's hardware model.
    public func installMacOS(for spec: VirtualMachineSpec, progress: @escaping @Sendable (Double) -> Void) async throws
    {
        guard case .macOS(let boot) = spec.boot, let restoreImage = boot.restoreImage else {
            throw VirtualizationError.installationFailed("the spec has no restore image")
        }
        let configuration: VZVirtualMachineConfiguration
        do {
            let image = try await VZMacOSRestoreImage.image(from: restoreImage)
            guard let requirements = image.mostFeaturefulSupportedConfiguration, requirements.hardwareModel.isSupported
            else {
                throw StartFailure.restoreImage(.unsupported(build: image.buildVersion))
            }
            try requirements.hardwareModel.dataRepresentation.write(to: boot.hardwareModel, options: .atomic)
            _ = try VZMacAuxiliaryStorage(
                creatingStorageAt: boot.auxiliaryStorage, hardwareModel: requirements.hardwareModel)
            // The installer's machine has no console, and with osmatesd's silent streams no sink or source.
            configuration = try VirtualMachineConfigurationBuilder(macGuestTools: macGuestTools).makeConfiguration(
                for: spec, networkAttachment: nil, console: nil)
        } catch let error as VirtualizationError {
            throw error
        } catch let error as StartFailure {
            throw error
        } catch let error as NSError where error.domain == VZErrorDomain {
            throw RestoreImageProblem(frameworkCode: error.code).map(StartFailure.restoreImage)
                ?? VirtualizationError.installationFailed(error.localizedDescription)
        } catch {
            throw VirtualizationError.installationFailed(error.localizedDescription)
        }
        let disk = spec.disks.first(where: { !$0.readOnly })?.image
        do {
            // A refusal past the framework's macOS machines tries again with a new machine and installer (ADR-0104).
            try await FrameworkRefusal.retrying {
                let installer = VZMacOSInstaller(
                    virtualMachine: VZVirtualMachine(configuration: configuration), restoringFromImageAt: restoreImage)
                let observation = installer.progress.observe(\.fractionCompleted) { installation, _ in
                    progress(installation.fractionCompleted)
                }
                defer { observation.invalidate() }
                try await installer.install()
            }
        } catch let error as StartFailure {
            throw error
        } catch {
            // The installer has no pause, so its machine is not watched for room; a volume under the reserve is why.
            if let disk, let reading = VolumeMonitor.freeSpace(disk), reading.available < reserve(spec.id) {
                throw StartFailure.noRoom(volume: FrameworkRefusal.volume(holding: disk), available: reading.available)
            }
            let error = error as NSError
            if error.domain == VZErrorDomain, let problem = RestoreImageProblem(frameworkCode: error.code) {
                throw StartFailure.restoreImage(problem)
            }
            if FrameworkRefusal.isOutOfDiskSpace(error), let disk {
                throw StartFailure.noRoom(volume: FrameworkRefusal.volume(holding: disk), available: nil)
            }
            throw VirtualizationError.installationFailed(error.localizedDescription)
        }
    }
}

// The person's way from the machine's window to the guest.
@MainActor
public enum VirtualizationDisplayInput {
    // The framework's view, which hands keys and the pointer to the framework's devices.
    case framework(PersonInput)
    // The accelerated GPU's display: the view sends the person's pointer, and `keys` the person's keys, as the
    // window's input, which the guest agent's keyboard and tablet take (ADR-0175).
    case accelerated(AcceleratedInputView, keys: @Sendable (KeyTransition) -> Void)
}
