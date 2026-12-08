import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout

// `VirtualMachineEngine` on Hypervisor.framework, for machines that boot UEFI firmware (ADR-0018).
public struct HypervisorEngine: VirtualMachineEngine {
    // Shows a machine's display in a window, which belongs to the app and sizes the display (ADR-0044, ADR-0048).
    // With where the person's keys go: the window's router hands them over, and the view takes none itself.
    public typealias DisplayPresenter =
        @MainActor (
            any HypervisorDisplayView, VirtualMachineSpec, _ personKeys: @escaping @Sendable (KeyTransition) -> Void
        ) -> Void
    // A machine's displays after the first, each for a window of its own, right after the first's (ADR-0188); a
    // machine with ports has one for each port (ADR-0226).
    public typealias FurtherDisplayPresenter = @MainActor ([DisplayWindowSource]) -> Void
    // A machine's link to its network for the whole run, which carries the Ethernet frames of its virtio-net device
    // (ADR-0042). Frames are plain Ethernet, without a virtio header or a frame check sequence.
    public struct NetworkLink: Sendable {
        // The largest frame `read` gives.
        public var maximumFrameSize: Int
        // Sends frames, which it reads only during the call.
        public var write: @Sendable ([UnsafeRawBufferPointer]) -> Void
        // Fills buffers of `maximumFrameSize` bytes with frames that wait, one a buffer, and returns their lengths.
        public var read: @Sendable ([UnsafeMutableRawBufferPointer]) -> [Int]
        // Takes what to call, on a queue of the link's own, while frames wait to be read; nil stops the calls.
        public var onReadable: @Sendable ((@Sendable () -> Void)?) -> Void
        public var stop: @Sendable () -> Void

        public init(
            maximumFrameSize: Int, write: @escaping @Sendable ([UnsafeRawBufferPointer]) -> Void,
            read: @escaping @Sendable ([UnsafeMutableRawBufferPointer]) -> [Int],
            onReadable: @escaping @Sendable ((@Sendable () -> Void)?) -> Void,
            stop: @escaping @Sendable () -> Void
        ) {
            self.maximumFrameSize = maximumFrameSize
            self.write = write
            self.read = read
            self.onReadable = onReadable
            self.stop = stop
        }

        // Carries nothing, for a device whose run left its network until it joins the next (ADR-0078, amended
        // 2026-12-08).
        public static func unlinked(maximumFrameSize: Int) -> NetworkLink {
            NetworkLink(
                maximumFrameSize: maximumFrameSize, write: { _ in }, read: { _ in [] }, onReadable: { _ in },
                stop: {})
        }
    }

    // A machine's network for its run: the link its device starts on, and another for each join after the Mac woke
    // or osmatesd restarted, on the same network unless the lease names another (ADR-0086 point 2, ADR-0109 point 8).
    // `leave` lets go of the network the run joined, so that the next join makes or rebuilds one.
    public struct NetworkBinding: Sendable {
        public var link: NetworkLink
        public var rejoin: @Sendable (NetworkLease?) async throws -> NetworkLink
        public var leave: @Sendable () async -> Void

        public init(
            link: NetworkLink, rejoin: @escaping @Sendable (NetworkLease?) async throws -> NetworkLink,
            leave: @escaping @Sendable () async -> Void = {}
        ) {
            self.link = link
            self.rejoin = rejoin
            self.leave = leave
        }
    }

    // The file server behind a machine's virtio-fs device, for its whole run (ADR-0043), which another adapter has.
    public struct FileServer: Sendable {
        // The largest request it reads and the largest reply it writes, in bytes.
        public var maximumRequest: Int
        public var maximumReply: Int
        // Answers one FUSE request into the room the driver left, and returns the reply's length: 0 for none.
        public var handle: @Sendable (UnsafeRawBufferPointer, UnsafeMutableRawBufferPointer) -> Int
        // The driver reset the device, or the machine stopped: the guest's nodes and open files go.
        public var endSession: @Sendable () -> Void
        // The folders the guest sees from now on, none of which may hold or be inside the protected ones, each with
        // why it is left out when it is. It may wait on macOS asking the person for a folder.
        public var setShares: @Sendable (_ shares: [SharedFolder], _ protected: [URL]) -> [ShareStatus]
        // The guest's session, for a saved machine, and back into a server with the same shares before its guest
        // runs (ADR-0064).
        public var saveSession: @Sendable () throws -> Data
        public var restoreSession: @Sendable (Data) throws -> Void

        public init(
            maximumRequest: Int, maximumReply: Int,
            handle: @escaping @Sendable (UnsafeRawBufferPointer, UnsafeMutableRawBufferPointer) -> Int,
            endSession: @escaping @Sendable () -> Void,
            setShares: @escaping @Sendable (_ shares: [SharedFolder], _ protected: [URL]) -> [ShareStatus],
            saveSession: @escaping @Sendable () throws -> Data,
            restoreSession: @escaping @Sendable (Data) throws -> Void
        ) {
            self.maximumRequest = maximumRequest
            self.maximumReply = maximumReply
            self.handle = handle
            self.endSession = endSession
            self.setShares = setShares
            self.saveSession = saveSession
            self.restoreSession = restoreSession
        }
    }

    // The Mac's battery, which another adapter reads (ADR-0050).
    public struct PowerSource: Sendable {
        // What macOS reports now; nil on a Mac without a battery.
        public var battery: @Sendable () -> HostBattery?
        // Takes what to call, on a queue of the source's own, once now and whenever the battery may have changed; nil
        // stops the calls once one in progress has ended.
        public var onChange: @Sendable ((@Sendable () -> Void)?) -> Void

        public init(
            battery: @escaping @Sendable () -> HostBattery?,
            onChange: @escaping @Sendable ((@Sendable () -> Void)?) -> Void
        ) {
            self.battery = battery
            self.onChange = onChange
        }
    }

    // A recording's video, which another adapter writes from the display's frames: the file, the size it keeps and
    // its limits (ADR-0101 point 13).
    public typealias VideoMaker =
        @Sendable (_ file: URL, _ width: Int, _ height: Int, _ limits: VideoLimits, _ frames: @escaping VideoFrames)
        throws -> any VideoRecording
    // The display's newest picture when its frame is not `after`.
    public typealias VideoFrames = @Sendable (_ after: FrameID?) async -> (image: CGImage, frame: FrameID)?
    // The worker's picture for a machine's views: the framebuffer's images on their frame ids, placed in the display
    // `display` reads (ADR-0174 point 3).
    public typealias ViewSourceMaker =
        @Sendable (_ frames: @escaping VideoFrames, _ display: @escaping @Sendable () async -> DisplayState?)
        -> any ViewSource

    // The Mac's sound devices, which another adapter drives (ADR-0099). Samples are 16-bit at 48 kHz: stereo out,
    // mono in. A stream starts on a queue of the machine's sound, never on a vCPU or with the USB controller's lock.
    public struct SoundHost: Sendable {
        public struct Output: Sendable {
            // Takes interleaved frames without waiting; what does not fit is dropped.
            public var write: @Sendable (UnsafeBufferPointer<Int16>) -> Void
            // Frames taken and not yet played.
            public var buffered: @Sendable () -> Int
            // It plays at its device's pace, which the guest's feedback follows; a file takes what comes.
            public var isPaced: Bool
            public var device: @Sendable () -> String?
            public var latency: @Sendable () -> SoundLatency?
            public var underruns: @Sendable () -> Int
            public var stop: @Sendable () -> Void

            public init(
                write: @escaping @Sendable (UnsafeBufferPointer<Int16>) -> Void,
                buffered: @escaping @Sendable () -> Int, isPaced: Bool, device: @escaping @Sendable () -> String?,
                latency: @escaping @Sendable () -> SoundLatency?, underruns: @escaping @Sendable () -> Int,
                stop: @escaping @Sendable () -> Void
            ) {
                self.write = write
                self.buffered = buffered
                self.isPaced = isPaced
                self.device = device
                self.latency = latency
                self.underruns = underruns
                self.stop = stop
            }
        }

        public struct Input: Sendable {
            // Frames ready to read.
            public var available: @Sendable () -> Int
            // Fills the buffer with what is ready, at most its size, and returns the frames it wrote.
            public var read: @Sendable (UnsafeMutableBufferPointer<Int16>) -> Int
            // It records at its device's pace; a file gives what is asked.
            public var isPaced: Bool
            public var device: @Sendable () -> String?
            public var latency: @Sendable () -> SoundLatency?
            public var stop: @Sendable () -> Void

            public init(
                available: @escaping @Sendable () -> Int,
                read: @escaping @Sendable (UnsafeMutableBufferPointer<Int16>) -> Int, isPaced: Bool,
                device: @escaping @Sendable () -> String?, latency: @escaping @Sendable () -> SoundLatency?,
                stop: @escaping @Sendable () -> Void
            ) {
                self.available = available
                self.read = read
                self.isPaced = isPaced
                self.device = device
                self.latency = latency
                self.stop = stop
            }
        }

        // `problem` tells why a running stream ended, as when its device went away.
        public var startOutput: @Sendable (_ problem: @escaping @Sendable (String) -> Void) throws -> Output
        public var startInput: @Sendable (_ problem: @escaping @Sendable (String) -> Void) throws -> Input
        // macOS's answer for this process, read without asking.
        public var microphoneAccess: @Sendable () -> MicrophoneAccess
        // Asks the person through macOS; the answer comes on any thread.
        public var requestMicrophoneAccess: @Sendable (@escaping @Sendable (Bool) -> Void) -> Void

        public init(
            startOutput: @escaping @Sendable (_ problem: @escaping @Sendable (String) -> Void) throws -> Output,
            startInput: @escaping @Sendable (_ problem: @escaping @Sendable (String) -> Void) throws -> Input,
            microphoneAccess: @escaping @Sendable () -> MicrophoneAccess,
            requestMicrophoneAccess: @escaping @Sendable (@escaping @Sendable (Bool) -> Void) -> Void
        ) {
            self.startOutput = startOutput
            self.startInput = startInput
            self.microphoneAccess = microphoneAccess
            self.requestMicrophoneAccess = requestMicrophoneAccess
        }
    }

    // The Mac's cameras, which another adapter drives (ADR-0198). A capture starts on a queue of the machine's camera,
    // never on a vCPU or with the USB controller's lock.
    public struct CameraHost: Sendable {
        public struct Capture: Sendable {
            // The newest frame in the stream's format, without waiting; nil before the first.
            public var newest: @Sendable () -> Data?
            // The camera's name, as macOS gives it.
            public var device: String
            public var stop: @Sendable () -> Void

            public init(newest: @escaping @Sendable () -> Data?, device: String, stop: @escaping @Sendable () -> Void) {
                self.newest = newest
                self.device = device
                self.stop = stop
            }
        }

        // The camera named by its unique ID or name, nil for the one macOS prefers, its frames converted to the
        // stream's format and size. It may wait for the camera; it throws when the camera does not start, and
        // `ended` tells why a running capture ended, as when the camera went away.
        public var start:
            @Sendable (_ device: String?, _ stream: CameraStream, _ ended: @escaping @Sendable (String) -> Void) throws
                -> Capture
        // A black frame in the stream's format, made without a camera.
        public var blank: @Sendable (CameraStream) -> Data?
        // macOS's answer for this process, read without asking.
        public var access: @Sendable () -> CameraAccess
        // Asks the person through macOS; the answer comes on any thread.
        public var requestAccess: @Sendable (@escaping @Sendable (Bool) -> Void) -> Void

        public init(
            start: @escaping @Sendable (String?, CameraStream, @escaping @Sendable (String) -> Void) throws -> Capture,
            blank: @escaping @Sendable (CameraStream) -> Data?, access: @escaping @Sendable () -> CameraAccess,
            requestAccess: @escaping @Sendable (@escaping @Sendable (Bool) -> Void) -> Void
        ) {
            self.start = start
            self.blank = blank
            self.access = access
            self.requestAccess = requestAccess
        }
    }

    // The accelerated GPU's renderer, which the worker makes on the GPU's thread (ADR-0193). With `sharesImages`, the
    // textures the guest shares lie in shared memory its Vulkan contexts import (ADR-0193 point 11).
    public typealias GPURendererMaker = @Sendable (_ sharesImages: Bool) throws -> any GPURenderer

    // The security key's CTAPHID side for a machine whose key is on, with the sealed passkeys at the URL; it throws
    // when they cannot be opened (ADR-0199).
    public typealias SecurityKeyMaker = @Sendable (VirtualMachineSpec, URL) throws -> any SecurityKeyLink

    // The composition root passes it in: the network comes from vmnet, or from the daemon.
    public typealias NetworkBinder = @Sendable (NetworkAttachment, NetworkLease?) async throws -> NetworkBinding
    // Over the guest's serial port or socket; `frozenTime` is how long the guest's clock stood still.
    public typealias GuestAgentConnector =
        @Sendable (FileHandle, _ frozenTime: @escaping @Sendable () -> Duration) async throws -> GuestAgentConnection
    // A Linux guest agent's DNS connection, which `dns/open` turns into the guest's DNS (ADR-0015, amended).
    public typealias GuestDNSOpener = @Sendable (FileHandle) async throws -> any GuestDNSChannel

    // Windows' agent is on the USB serial port (ADR-0028), Linux's on its vsock port (ADR-0187).
    public struct GuestAgentEndpoint: Sendable {
        public var port: UInt32
        public var connect: GuestAgentConnector
        // Without it, a Linux guest's DNS keeps the servers its network gives.
        public var openDNS: GuestDNSOpener?

        public init(port: UInt32, connect: @escaping GuestAgentConnector, openDNS: GuestDNSOpener? = nil) {
            self.port = port
            self.connect = connect
            self.openDNS = openDNS
        }
    }

    private let presentDisplay: DisplayPresenter
    private let presentFurtherDisplays: FurtherDisplayPresenter?
    private let bindNetwork: NetworkBinder
    private let guestAgent: GuestAgentEndpoint
    private let makeFileServer: @Sendable () -> FileServer
    // A Windows machine's display takes them.
    private let dropFiles: FileDropHandler
    private let dragOut: FileDragOut
    private let powerSource: PowerSource
    private let diskImages: any DiskImageCopier
    private let serialPortID: @Sendable (VirtualMachineID) -> USBDeviceID?
    private let sound: SoundHost?
    private let camera: CameraHost?
    private let makeSecurityKey: SecurityKeyMaker?
    private let openUSB: USBOpener?
    private let makeVideo: VideoMaker?
    private let makeViewSource: ViewSourceMaker?
    private let makeGPURenderer: GPURendererMaker?
    private let consoleLogs: any ConsoleLogs
    // The app's OSMatesEngineRevision, which saved states record (ADR-0093 point 12).
    private let engineRevision: String?
    private let nestedVirtualization: (any NestedVirtualizationSupport)?
    private let linearTextures: (any LinearTextureSupport)?

    // A device the person gave OSMates, opened for this worker by its registry ID, which another adapter does; it
    // throws `USBAttachFailure` (ADR-0192).
    public typealias USBOpener = @Sendable (UInt64) async throws -> any USBHostConnection

    // `serialPortID` gives one machine's serial port other IDs, for a test of the guest agent; nil keeps the
    // engine's own. Without `sound`, machines play and record silence; without `makeVideo`, they record no video;
    // without `openUSB`, they take no USB device of the Mac's; without `makeGPURenderer`, every display is the 2D
    // GPU's; without `camera`, a camera that is on gives black frames where it can and says the Mac's is unavailable;
    // without `makeSecurityKey`, a machine whose key is on does not start; without `nestedVirtualization`, no machine
    // runs its own hypervisor; without `linearTextures`, a Windows machine's 3D runs on the 2D GPU.
    public init(
        presentDisplay: @escaping DisplayPresenter, bindNetwork: @escaping NetworkBinder,
        guestAgent: GuestAgentEndpoint, makeFileServer: @escaping @Sendable () -> FileServer,
        dropFiles: @escaping FileDropHandler, dragOut: FileDragOut, powerSource: PowerSource,
        diskImages: any DiskImageCopier, consoleLogs: any ConsoleLogs,
        serialPortID: @escaping @Sendable (VirtualMachineID) -> USBDeviceID? = { _ in nil }, sound: SoundHost? = nil,
        makeVideo: VideoMaker? = nil, makeViewSource: ViewSourceMaker? = nil, engineRevision: String?,
        presentFurtherDisplays: FurtherDisplayPresenter? = nil, openUSB: USBOpener? = nil,
        makeGPURenderer: GPURendererMaker? = nil, camera: CameraHost? = nil,
        makeSecurityKey: SecurityKeyMaker? = nil, nestedVirtualization: (any NestedVirtualizationSupport)? = nil,
        linearTextures: (any LinearTextureSupport)? = nil
    ) {
        self.camera = camera
        self.linearTextures = linearTextures
        self.makeSecurityKey = makeSecurityKey
        self.nestedVirtualization = nestedVirtualization
        self.presentFurtherDisplays = presentFurtherDisplays
        self.openUSB = openUSB
        self.makeGPURenderer = makeGPURenderer
        self.makeViewSource = makeViewSource
        self.engineRevision = engineRevision
        self.sound = sound
        self.makeVideo = makeVideo
        self.consoleLogs = consoleLogs
        self.presentDisplay = presentDisplay
        self.bindNetwork = bindNetwork
        self.guestAgent = guestAgent
        self.makeFileServer = makeFileServer
        self.dropFiles = dropFiles
        self.dragOut = dragOut
        self.powerSource = powerSource
        self.diskImages = diskImages
        self.serialPortID = serialPortID
    }

    // Every engine run is filtered: its link is a port of the worker's filter (ADR-0086). The engine reads each disc's
    // descriptor as the runner opened it (ADR-0152).
    public func makeMachine(
        for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?, networkPath: EgressPath, discs: MachineDiscs,
        macOS: HostMacOS
    ) async throws -> any RunningMachine {
        guard case .firmware(let boot) = spec.boot else {
            throw HypervisorError.unsupported("boot methods other than firmware")
        }
        await diskImages.separateDisks(of: spec)
        var network: HypervisorMachine.Network?
        if let attachment = spec.network {
            let binding = try await bindNetwork(attachment, sharedNetwork)
            network = HypervisorMachine.Network(link: binding.link, rebind: binding.rejoin, leave: binding.leave)
        }
        let machine = try HypervisorMachine(
            spec: spec, boot: boot, powerSource: powerSource, diskImages: diskImages, network: network,
            fileServer: makeFileServer(), guestAgent: guestAgent,
            serialPortID: serialPortID(spec.id) ?? DeviceIdentifiers.serialPort, sound: sound, makeVideo: makeVideo,
            makeViewSource: makeViewSource, makeGPURenderer: makeGPURenderer, consoleLogs: consoleLogs,
            engineRevision: engineRevision, discs: discs.discs,
            openUSB: macOS.has(.usbPassthrough) ? openUSB : nil, camera: camera,
            makeSecurityKey: makeSecurityKey, nestedVirtualization: nestedVirtualization,
            linearTextures: linearTextures, macOS: macOS)
        if let display = machine.display, spec.display != nil {
            let isWindows = spec.guestSystem == .windows
            let (dropFiles, dragOut) = (isWindows ? dropFiles : nil, isWindows ? dragOut : nil)
            await MainActor.run {
                let view = FramebufferView(
                    display: display, input: { [weak machine] in machine?.windowInput($0) },
                    wheelResolution: { [weak machine] in machine?.wheelResolution(ofMouse: $0) ?? .whole },
                    guestCursor: { [weak machine] in machine?.guestCursor() }, cursorShapes: machine.cursorShapes,
                    dropFiles: dropFiles, dragOut: dragOut)
                presentDisplay(view, spec) { [weak machine] in machine?.windowInput(.action($0.action)) }
            }
        }
        if let presentFurtherDisplays, machine.displays.count > 1 {
            let displays = Array(machine.displays.enumerated().dropFirst())
            await MainActor.run {
                presentFurtherDisplays(
                    displays.map { index, display in Self.windowSource(of: display, index: index, on: machine) })
            }
        }
        return machine
    }

    public func installMacOS(for spec: VirtualMachineSpec, progress: @escaping @Sendable (Double) -> Void) async throws
    {
        throw HypervisorError.unsupported("macOS")
    }
}

extension HypervisorEngine {
    // A display after the first, whose view takes the machine's window input tagged with its index (ADR-0226).
    @MainActor
    static func windowSource(of display: MachineDisplay, index: Int, on machine: HypervisorMachine)
        -> DisplayWindowSource
    {
        let view = FramebufferView(
            display: display, index: index, input: { [weak machine] in machine?.windowInput($0) },
            wheelResolution: { [weak machine] in machine?.wheelResolution(ofMouse: $0) ?? .whole },
            guestCursor: { [weak machine] in machine?.guestCursor(display: index) },
            cursorShapes: machine.cursorShapes)
        return DisplayWindowSource(
            index: index, view: view, hooks: view.hooks, showsMacPointer: { view.showsMacPointer = $0 },
            takesPointer: { view.takesPointer },
            follow: { shown in
                display.watchSize { width, height in
                    let shownDisplay = DisplaySpec(width: width, height: height, scale: display.scale)
                    DispatchQueue.main.async { MainActor.assumeIsolated { shown(shownDisplay) } }
                }
            },
            followConnection: { changed in
                display.watchConnection { isConnected in
                    DispatchQueue.main.async { MainActor.assumeIsolated { changed(isConnected) } }
                }
            })
    }
}
