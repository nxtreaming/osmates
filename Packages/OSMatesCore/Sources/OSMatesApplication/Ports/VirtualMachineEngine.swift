import Foundation
import OSMatesDomain

public protocol VirtualMachineEngine: Sendable {
    // `networkPath` is the run's for its whole life: the framework's own attachment or the worker's filter, which an
    // engine run always takes (ADR-0086). `discs` are the discs in the spec's drives as the runner opened them.
    // `macOS` is this Mac's as osmatesd read it, which the engine's gates follow with `#available` (ADR-0221).
    func makeMachine(
        for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?, networkPath: EgressPath, discs: MachineDiscs,
        macOS: HostMacOS
    ) async throws -> any RunningMachine
    // Installs macOS from the spec's restore image into its empty disk and auxiliary storage. `progress` receives the
    // fraction done.
    func installMacOS(for spec: VirtualMachineSpec, progress: @escaping @Sendable (Double) -> Void) async throws
}

extension VirtualMachineEngine {
    // With every drive empty, on a Mac with every feature.
    public func makeMachine(for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?, networkPath: EgressPath)
        async throws -> any RunningMachine
    {
        try await makeMachine(
            for: spec, sharedNetwork: sharedNetwork, networkPath: networkPath, discs: MachineDiscs(),
            macOS: .everyFeature)
    }
}

// The discs a run starts with, by drive from 0, and the folder no share reaches where Virtualization.framework's clones
// of them go, as MachineAssignment.discClones names it; without one the framework takes no disc (ADR-0152).
public struct MachineDiscs: Sendable {
    public var discs: [OpenedDisc?]
    public var clones: URL?
    // The machine has nothing else to boot: a disc the engine cannot take fails the start.
    public var startsFromThem: Bool

    public init(discs: [OpenedDisc?] = [], clones: URL? = nil, startsFromThem: Bool = false) {
        self.discs = discs
        self.clones = clones
        self.startsFromThem = startsFromThem
    }

    public func disc(inDrive index: Int) -> OpenedDisc? {
        discs.indices.contains(index) ? discs[index] : nil
    }
}

// What an eject did: the disc is out, the guest that holds it was asked for it, or the drive had none.
public enum DiscEject: Sendable, Equatable {
    case ejected
    case askedGuest
    case empty
}

// A machine lives until the process that built it exits.
public protocol RunningMachine: Sendable {
    // Finishes when the machine has stopped.
    var events: AsyncStream<MachineEvent> { get }
    // The person's pointer on the machine's window, at pixels of what the display showed, in the order it moved, for
    // the runner to send as any caller's input (ADR-0043), with the held pointer's relative mouse and the trackpad's
    // pinch (ADR-0113). Finishes when the machine has stopped; an engine whose view takes the person's input itself
    // has none.
    var windowInputs: AsyncStream<WindowInput> { get }
    var isRunning: Bool { get async }
    // A number that grows as the guest writes to its disks: the bytes on the engine, the disk images' changes on
    // Virtualization.framework; nil where unknown (ADR-0071).
    var diskWrites: UInt64? { get async }
    // What the guest and the machine's process did over the last few seconds; nil on an engine that cannot tell, and
    // until it can (ADR-0076).
    var activity: MachineActivity? { get async }
    // Whether `requestStop` reaches the guest now: not while Virtualization.framework restores, pauses or saves the
    // machine. The engine's press waits out a hold of its vCPUs.
    var canRequestStop: Bool { get async }
    func start() async throws
    // Starts the machine where a save of it left it instead of booting it (ADR-0013, ADR-0064). `onceRead` runs once
    // the whole state loaded and before the guest runs, as a suspension's folder goes then; when it throws, the
    // machine does not run. Throws `MachineRestoreFailure.notRestored` when the state did not load and the machine is as it
    // was, so that osmatesd can boot its disk instead (ADR-0079).
    // `detached`: the network device has no attachment when the guest runs, and the restore's link cycle is left out
    // (ADR-0086 decision 3).
    func restore(
        from savedState: SavedStateFiles, detached: Bool, onceRead: @escaping @Sendable () throws -> Void
    ) async throws -> RestoredMemory
    // Whether the machine can save its memory: Virtualization.framework tells of its configuration (ADR-0064).
    var memorySaving: MemorySaving { get async }
    // The virtio GPU the engine gave this run; nil without one, or on an engine that has no choice of GPU (ADR-0193).
    var virtioGPU: VirtioGPUKind? { get async }
    // Saves the running machine into `files` with its guest held, then `commit`, then turns it off without the guest
    // running again: the events end with `suspended`. A save or a commit that fails lets the guest run on (ADR-0064).
    func suspend(into files: SavedStateFiles, commit: @escaping @Sendable (SavedMachine) throws -> Void) async throws
        -> SavedMachine
    func requestStop() async throws
    func stop() async throws
    // The person's pause: the guest is held, its clock stands still, until `resume`. The machine reports
    // `paused(.person)` unless the host already holds it, and `resumed` once nothing holds it (ADR-0048).
    func pause() async throws
    func resume() async throws
    // Lifts a hold the host took before the guest's writes could fail, and the person's pause, for the guest's
    // shutdown, for `limit` at most; throws when there is none to lift or the volume has too little room (ADR-0073).
    func resumeForShutdown(within limit: Duration) async throws
    // Holds the guest for the Mac's sleep, its counter standing still, after the host's holds and the person's pause in
    // what the machine reports: true once no vCPU runs it or the framework holds it paused, false when it cannot be held
    // now, as while Virtualization.framework starts or restores it. A second hold changes nothing (ADR-0109).
    func holdForHostSleep() async -> Bool
    func releaseHostSleep() async
    // The guest sees its link drop and come back, and renews its address. A detached run keeps the new network without
    // its link (ADR-0086).
    func reconnectNetwork(to sharedNetwork: NetworkLease?) async throws
    // Lets go of every reference to osmatesd's network: vmnet keeps a subnet while any interface runs on it (ADR-0078).
    func leaveNetwork() async
    // Takes the network device's attachment off, as a cable pulled: the guest's link goes down, and no link cycle or
    // join that waited puts one back. Its disconnect is no lost network. Nothing on an engine, whose runs are always
    // filtered (ADR-0086).
    func detachNetwork() async
    // A new attachment of the run's kind on a detached device, on its current network.
    func attachNetwork() async
    // Displays count from 0, the one every machine with a display has; a machine on the engine may have more, and an
    // index past them throws `DisplayError.noSuchDisplay` (ADR-0188), a port without a monitor
    // `DisplayError.notConnected` (ADR-0226).
    func screenshot(display: Int, maxPixelSize: Int?) async throws -> Screenshot
    func displayState(display: Int) async throws -> DisplayState
    // Display 0's, read without a capture; nil while nothing counts frames, as on Virtualization.framework (ADR-0009).
    var countedFrame: FrameID? { get async }
    func waitForDisplay(_ condition: DisplayCondition, timeout: Duration, display: Int) async throws -> DisplayWait
    // Actions arrive already validated against the display; pasting is the runner's. A cancelled task stops at the next
    // key change or pointer step and leaves what is down for `releaseHeldInput` (ADR-0066, ADR-0085). With a frame,
    // pointer actions run only in its epoch while the display is not resizing, as the read whose size scales the points
    // shows (ADR-0108).
    func perform(_ actions: [InputAction], shown frame: FrameID?) async throws
    // A view's input, the person's, mapped and in the caller's input turn: each press, move, scroll and character
    // reaches the machine only through `deadline.admit`, so none lands after its view ended or past its 10 seconds;
    // releases go unchecked. Throws `InputError.inputExpired` at the step the gate refused (ADR-0174 point 12).
    func performViewInput(_ actions: [InputAction], shown frame: FrameID?, deadline: InputDeadline) async throws
    // The machine's picture for views, made once a run; throws without a display (ADR-0174 point 3).
    func viewSource() async throws -> any ViewSource
    // The window's relative mouse and pinch, which only the engine's window makes.
    func perform(_ pointer: WindowPointer) async throws
    // Every key, modifier and button the machine's keyboard and pointer hold goes up in the guest, without waiting
    // behind input that has yet to reach it.
    func releaseHeldInput() async
    // A new size and scale for a display of the running machine, from 0, of the display rule (ADR-0044); an index past
    // the machine's displays throws `DisplayError.noSuchDisplay`, a port without a monitor `DisplayError.notConnected`
    // (ADR-0226).
    func resizeDisplay(_ index: Int, to display: DisplaySpec) async throws -> DisplayDeviceResult
    // Which of the GPU's ports have a monitor, port 0 always among them, as monitors plug in and out while the guest
    // runs; throws on a machine without ports (ADR-0226).
    func setConnectedDisplays(_ connected: Set<Int>) async throws
    // The desktop's layout the guest agent reported, which every display's pointer maps by, or why the agent can't read
    // it; nil goes back to the engine's guess, which display 0 alone takes the pointer by (ADR-0226).
    func setDesktopLayout(_ layout: DesktopLayout?, source: DesktopLayoutSource) async
    // Each display's connection, size, place and the guest's cursor on it; nil for an engine of one display.
    func machineDisplays() async -> MachineDisplays?
    // From the agent's request for the mode to its answer, for at most `limit`, the display is between two sizes. An
    // answer starts a new epoch even at the same size; a refusal or a timeout does not (ADR-0108, ADR-0136).
    func guestStepBegan(within limit: Duration) async
    func guestStepEnded(answered: Bool) async
    // Pauses, saves memory if asked, flushes and clones the disks, then resumes (ADR-0013); a machine the person paused
    // stays paused. Memory goes into the folder's SavedStateFiles on either engine (ADR-0064).
    func snapshot(into directory: URL, includingMemory: Bool) async throws
    // Throws while nothing in the guest answers yet, for example during boot.
    func connectGuestAgent() async throws -> GuestAgentConnection
    // A macOS creation's set-up agent (ADR-0080); throws while it does not listen, and on an engine without macOS.
    func connectSetUpAgent() async throws -> GuestAgentConnection
    // A Linux guest agent's DNS connection (ADR-0015, amended); throws `GuestDNSOpenFailure` for what the agent said,
    // `.unavailable` on an engine without one, and other errors while nothing answers.
    func openGuestDNS() async throws -> any GuestDNSChannel
    // The folders the guest sees from now on, in the order given, each with why it is left out when the worker cannot
    // open it or its real path holds or is inside one of `protected` (ADR-0043). Throws on an engine without shares.
    func setShares(_ shares: [SharedFolder], outside protected: [URL]) async throws -> [ShareStatus]
    // The real-time clock counts `offset` from the Mac's UTC clock from now on, and the machine keeps it as it keeps
    // what the guest sets (ADR-0065). Throws on an engine whose clock the host does not keep.
    func setRealTimeClock(_ offset: RealTimeClockOffset) async throws
    // The person's sound settings (ADR-0099); a Virtualization machine keeps them for its next start, as its streams
    // hold for the run (ADR-0144). Throws on a machine without sound.
    func setSound(_ settings: SoundSettings) async throws
    // Whether an agent's lease drives the machine, which keeps the Mac's microphone and camera from the guest (ADR-0099,
    // ADR-0198), apart from the settings so that neither change undoes the other; a Virtualization machine only shows
    // it. Nothing on a machine without sound or a camera.
    func setAgentDrives(_ drives: Bool) async
    // Nil on a machine without sound.
    func soundStatus() async -> SoundStatus?
    // The person's camera settings, which the guest's camera follows at once (ADR-0198). Throws on a machine without
    // one. `setAgentDrives` holds the Mac's camera from the guest too.
    func setCamera(_ settings: CameraSettings) async throws
    // Nil on a machine without a camera.
    func cameraStatus() async -> CameraStatus?
    // A video of the display into a new file, held until told otherwise (ADR-0101 point 13). Throws without a display,
    // or without the Mac's hardware HEVC encoder.
    func recordVideo(display: Int, into file: URL, limits: VideoLimits) async throws -> any VideoRecording

    // Whether a disc goes in or out while this run goes on: Virtualization.framework's only on the xHCI controller the
    // run started with (ADR-0152).
    var takesDiscs: Bool { get async }
    // Within `limit`, before the drive's own disc goes; a preparation that answers later is undone.
    func prepareDisc(_ disc: OpenedDisc, for index: Int, within limit: Duration) async throws -> any PreparedDisc
    // Puts a disc this machine prepared in drive `index`, from 0, which is empty: the runner ejects a disc first. On the
    // engine the guest sees New Media; on Virtualization.framework a USB disk arrives within `limit`.
    func insertDisc(_ disc: any PreparedDisc, into index: Int, within limit: Duration) async throws -> DiscStatus
    // Without `force`, a disc the guest holds stays in and the guest is asked to eject it, as a drive's button does; the
    // guest's own eject then comes as `discEjectedByGuest`. Virtualization.framework detaches at once.
    func ejectDisc(from index: Int, force: Bool) async throws -> DiscEject
    func discs() async -> [DiscStatus]

    // Whether this run takes passthrough USB devices, or why not: Virtualization.framework's only on the xHCI controller
    // the run started with (ADR-0191).
    var usbRefusal: USBRefusal? { get async }
    // Hands the Mac's device to the guest, as a device plugged in. Throws `USBAttachFailure` for what the engine
    // refused, or `USBRefusal` for a device this engine does not take.
    func attachUSB(_ device: HostUSBDevice) async throws
    // Takes it out of the guest, as a device unplugged; nothing when the machine does not have it.
    func detachUSB(registryID: UInt64) async throws
    // The policy's limit now, which an engine that reads every configuration of a device holds its attaches to, as it
    // held them to the spec's from the start (ADR-0086 decision 17). Returns the devices in that the limit refuses.
    func limitUSB(_ limit: USBNetworkLimit?) async -> [UInt64: USBRefusal]
}

extension RunningMachine {
    public var virtioGPU: VirtioGPUKind? {
        get async { nil }
    }

    public func perform(_ actions: [InputAction]) async throws {
        try await perform(actions, shown: nil)
    }

    // Only OSMates' own engine has a camera (ADR-0198).
    public func setCamera(_ settings: CameraSettings) async throws {
        throw CameraError.notOnThisMachine
    }

    public func cameraStatus() async -> CameraStatus? {
        nil
    }

    public func openGuestDNS() async throws -> any GuestDNSChannel {
        throw GuestDNSOpenFailure.unavailable
    }

    // An engine whose display follows only its own device has no guest step.
    public func guestStepBegan(within limit: Duration) async {}
    public func guestStepEnded(answered: Bool) async {}

    // An engine of one display has no ports and maps no layout.
    public func setConnectedDisplays(_ connected: Set<Int>) async throws {
        guard connected.isSubset(of: [0]) else {
            throw DisplayError.noSuchDisplay(index: connected.max() ?? 0, count: 1)
        }
    }

    public func setDesktopLayout(_ layout: DesktopLayout?, source: DesktopLayoutSource) async {}

    public func machineDisplays() async -> MachineDisplays? {
        nil
    }

    // An engine without passthrough takes no device.
    public var usbRefusal: USBRefusal? {
        get async { .notOnThisEngine }
    }

    public func attachUSB(_ device: HostUSBDevice) async throws {
        throw USBRefusal.notOnThisEngine
    }

    public func detachUSB(registryID: UInt64) async throws {}

    // An engine that sees only the configuration macOS reports, which the runner judges, as Virtualization.framework.
    public func limitUSB(_ limit: USBNetworkLimit?) async -> [UInt64: USBRefusal] {
        [:]
    }
}

// What the person's use of the machine's window sends; agents' input is never one of these (ADR-0113).
public enum WindowInput: Hashable, Sendable {
    case action(InputAction)
    case pointer(WindowPointer)
}

// What only the engine's window makes, which no input action carries.
public enum WindowPointer: Hashable, Sendable {
    // While the window holds the pointer.
    case mouse(MouseReport)
    // A pinch's step: Control and the vertical wheel at a pixel, positive notches down; `ends` lets its Control up.
    case zoom(at: DisplayPoint, notches: Double, ends: Bool)
}

// A report of the relative mouse: motion in guest pixels, positive right and down, the buttons down after it, and
// the wheel's notches as a scroll's, positive right and down (ADR-0113).
public struct MouseReport: Hashable, Sendable {
    public var deltaX: Int
    public var deltaY: Int
    public var buttons: Set<MouseButton>
    public var wheelX: Double
    public var wheelY: Double

    public init(
        deltaX: Int = 0, deltaY: Int = 0, buttons: Set<MouseButton> = [], wheelX: Double = 0, wheelY: Double = 0
    ) {
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.buttons = buttons
        self.wheelX = wheelX
        self.wheelY = wheelY
    }

    public var moves: Bool {
        deltaX != 0 || deltaY != 0
    }

    public var turnsTheWheel: Bool {
        wheelX != 0 || wheelY != 0
    }
}

// A recording's video, which takes frames only while it is not held; between, the file stays on its last frame.
public protocol VideoRecording: Sendable {
    func hold(_ held: Bool) async
    // A video that ended by itself, at its budget or a failure, keeps its own end.
    func finish(_ end: VideoEnd) async -> VideoSummary
    // Times are on the frames' clock; a video whose limits keep no inputs ignores it.
    func note(
        _ input: TrajectoryInput, seq: UInt64?, from start: ContinuousClock.Instant, to end: ContinuousClock.Instant
    ) async
}

public enum MemorySaving: Sendable, Equatable {
    case supported
    // The saved memory loads only while the guest drives the USB controller under its USB devices, such as a display's
    // keyboard and pointer: Virtualization.framework's for a Linux guest (ADR-0079 point 13).
    case whileGuestDrivesUSB
    // Only with the GPU stopped in the guest, which its agent does at the save: a Windows guest's GPU with 3D
    // acceleration on the engine, whose renderer nothing saves (ADR-0248).
    case whileGuestStopsGPU
    case unsupported(String)
}

// What a suspend saved: when, and the bytes its files take.
public struct SavedMachine: Sendable, Equatable {
    public var savedAt: Date
    public var bytes: UInt64

    public init(savedAt: Date, bytes: UInt64) {
        self.savedAt = savedAt
        self.bytes = bytes
    }
}

public enum MachineRestoreFailure: Error, Equatable, Sendable, CustomStringConvertible {
    case notRestored(String)

    public var description: String {
        switch self {
        case .notRestored(let reason): "The saved memory did not load: \(reason)"
        }
    }
}

// The host could not give the machine its network; the runner adds the firewall's state and the Mac's route before it
// reports the machine failed (ADR-0078).
public struct NetworkSetupError: Error, Sendable, CustomStringConvertible {
    public var problem: HostNetworkProblem

    public init(_ problem: HostNetworkProblem) {
        self.problem = problem
    }

    public var description: String { problem.description }
}

public enum MachineEvent: Sendable, Equatable {
    case stopped
    // A suspend saved the machine and turned it off; it ends the events in place of `stopped` (ADR-0064).
    case suspended
    case failed(String)
    case networkLost(String)
    // The machine holds its guest until what the reason names goes away, then resumes it (ADR-0046, ADR-0048).
    case paused(PauseReason)
    case resumed
    // The display shows a size of the engine's rule; the guest or a request chose it. A Mac display carries its density.
    case displayChanged(DisplaySpec)
    // The guest restarted the machine, with the PNG of what a Windows display showed just before (ADR-0060).
    // Virtualization.framework never sends it.
    case restarted(lastScreen: Data?)
    // The guest's kernel console told of a panic, its end, an oops or a disk error (ADR-0073).
    case guestKernelFault(GuestKernelFault)
    // What the window shows of the machine's sound, each time it settles in another state; the Mac's sound could not
    // start, for this reason (ADR-0099).
    case sound(SoundReport)
    case soundUnavailable(String)
    // What the window shows of the machine's camera, each time it settles in another state (ADR-0198).
    case camera(CameraReport)
    // A Windows guest on the engine shows the firmware's framebuffer 2 seconds after its GPU drew in this boot, or the
    // GPU again; the runner judges it once the agent answers (ADR-0114).
    case displaySourceChanged(DisplaySource)
    // The guest ejected `disc` from drive `index`, from 0, on the engine; a disc the machine could not take at its
    // build, which left its drive empty (ADR-0152).
    case discEjectedByGuest(drive: Int, disc: OpenedDisc)
    case discUnavailable(drive: Int, name: String, reason: DiscRefusal)
    // A passthrough device left the guest by itself: it was unplugged, or macOS took it back (ADR-0191).
    case usbDeviceLeft(registryID: UInt64)
    // A 3D driver that can have Venus contexts started on the engine's accelerated GPU, with BLOB_ALIGNMENT or without
    // it; without it, the driver places the GPU's memory on its own 4 KiB pages (ADR-0193 point 7).
    case gpuDriverReady(blobAlignment: Bool)
}

// What the display device made of a new size.
public enum DisplayDeviceResult: Sendable, Equatable {
    // The guest's display driver read it.
    case acknowledged
    // The driver takes it when it starts next, for this reason.
    case pending(String)
    case failed(String)
}

// The first display's, as most callers want.
extension RunningMachine {
    public func screenshot(maxPixelSize: Int?) async throws -> Screenshot {
        try await screenshot(display: 0, maxPixelSize: maxPixelSize)
    }

    public func displayState() async throws -> DisplayState {
        try await displayState(display: 0)
    }

    public func recordVideo(into file: URL, limits: VideoLimits) async throws -> any VideoRecording {
        try await recordVideo(display: 0, into: file, limits: limits)
    }
}
