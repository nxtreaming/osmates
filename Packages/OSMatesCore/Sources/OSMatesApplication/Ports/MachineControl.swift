import Foundation
import OSMatesDomain

public protocol MachineControl: Sendable {
    // With a size, a picture at most that many pixels on its long side, taken without starting the display's frame
    // stream (ADR-0047); without, one image pixel per guest pixel. Displays count from 0 (ADR-0188).
    func screenshot(display: Int, maxPixelSize: Int?) async throws -> Screenshot
    func displayState(display: Int) async throws -> DisplayState
    func waitForDisplay(_ condition: DisplayCondition, timeout: Duration, display: Int) async throws -> DisplayWait
    // Points are guest pixels of what the display shows when the actions run. What the actions leave down is the
    // caller's until it lets go or ends (ADR-0074). An agent's input stops at the person's (ADR-0077 point 9). A frame
    // keeps pointer actions to its epoch (ADR-0108).
    func perform(_ actions: [InputAction], by caller: InputCaller, origin: InputOrigin, frame: FrameID?) async throws
    // The caller's session with osmatesd ended: what only it holds goes up, after the input already queued.
    func callerEnded(_ caller: InputCaller) async throws
    // The person asked for the machine's window; returns once the window has their attention (ADR-0074).
    func showWindow() async throws
    // An agent's lease begins; true when the person used the window within `MachineLease.recentInput`, so that it
    // starts paused.
    func beginControl(_ state: ControlState) async throws -> Bool
    // What the window shows of the lease; nil once nobody drives the machine.
    func showControl(_ state: ControlState?) async throws
    // A display from 0; only display 0's size is the machine's (ADR-0226).
    func resizeDisplay(_ display: DisplaySpec, on index: Int) async throws -> DisplayResizeResult
    // Not whole when the snapshot has no memory and the guest's cached data was not written to its disks first; with
    // memory, the path it was saved on.
    func snapshot(into directory: URL, includingMemory: Bool) async throws -> SnapshotTaken
    // Waits for the guest agent while the guest boots; a request that can be sent again waits only for an agent that
    // answers (ADR-0071).
    func guest(_ request: GuestRequest) async throws -> GuestReply
    // The agent once it answers, waiting at most `wait` and 30 s; otherwise what the guest did meanwhile.
    func waitForAgent(upTo wait: Duration) async throws -> GuestAgentWait
    // At once, without waiting for an agent that is not connected.
    func agentStatus() async -> GuestAgentStatus
    // What the worker has logged while running the machine.
    func workerLog() async throws -> String
    // A setting that changes while the machine runs, before osmatesd records it.
    func apply(_ change: MachineSettingChange) async throws
    // The machine's whole policy, as its run's path takes it: in the filter, or its network taken off or put back on
    // (ADR-0086 decision 4).
    func applyEgress(_ policy: EgressPolicy, over revision: Int) async throws -> EgressApplied
    // Under a new revision, so that no change sent before applies after it (ADR-0086 decision 13).
    func settleEgress() async throws -> AppliedEgress
    // The run's policy, path and what its filter counted.
    func egressStatus() async throws -> EgressStatus
    func clipboardStatus() async throws -> ClipboardStatus
    // The machine's sound with its counters; nil on an engine without sound (ADR-0099).
    func soundStatus() async throws -> SoundStatus?
    // The machine's camera with its counters; nil on an engine without one (ADR-0198).
    func cameraStatus() async throws -> CameraStatus?
    // A recording's video of the display, which takes frames only while `session` holds the lease and the person has
    // not paused it; one a session (ADR-0101 point 13).
    func startVideo(into file: URL, session: AgentSessionID, limits: VideoLimits) async throws
    // The session's video ended now, or as it ended by itself or with the machine; nil without one.
    func stopVideo(session: AgentSessionID) async throws -> VideoSummary?
    // What the guest sees of the machine's shares (ADR-0043).
    func shares() async throws -> [ShareStatus]
    // The run's drives as they are now, which osmatesd records (ADR-0152).
    func discDrives() async throws -> [DiscDrive]
    // The devices macOS gives OSMates as this run sees them, and those it remembers, which osmatesd records after an
    // attach or a detach (ADR-0191).
    func usbDevices() async throws -> USBDeviceListing
    func attachUSB(_ device: USBDeviceSelector) async throws -> USBDeviceChange
    func detachUSB(_ device: USBDeviceSelector) async throws -> USBDeviceChange
    // Nil while the machine is paused, and on an engine that cannot tell (ADR-0076).
    func activity() async throws -> MachineActivity?
    // Nil before the worker's first read and after the machine ends (ADR-0149).
    func memory() async throws -> MachineMemory?
    // Each display's connection and place on the guest's desktop; nil for a machine of one display (ADR-0226).
    func machineDisplays() async throws -> MachineDisplays?
    // Has the agent mount the shares again, for content the guest keeps stale (ADR-0082).
    func remountShares() async throws -> ShareMount
    // The person's pause, from `osmates vm pause` as from the window; resume refuses a hold of the host's (ADR-0048).
    func pause() async throws
    func resume() async throws
    // Turns the machine off at once without asking the guest, also while a stop waits for Windows, and ends a macOS
    // installation; the worker then ends (ADR-0060, ADR-0063).
    func powerOff() async throws
    // osmatesd's stop: the guest is asked to shut down, and the worker ends with the machine. Returns once the stop
    // began. A worker asked to quit asks first or follows the Quit setting instead (ADR-0091).
    func stop() async throws
    // Saves the machine's memory and devices to its suspension place and turns it off; returns once it is saved.
    func suspend() async throws -> Suspension
    // Nil when the machine can suspend now, which an update's plan offers (ADR-0093 point 6).
    func suspendRefusal() async throws -> SuspendRefusal?
    // The machine's forwards as the worker serves them (ADR-0084).
    func forwards() async throws -> [ForwardStatus]
    // The Mac's end of a stream to the guest's localhost:port through its agent, once the agent connected it.
    func openGuestStream(port: UInt16) async throws -> FileHandle
    // osmatesd's view for a device named `viewer`: the worker's end of the view's socket (ADR-0174).
    func openView(_ view: UUID, viewer: String) async throws -> FileHandle
    // osmatesd's answer to a program's request, which the agent hands to the program; false once it had gone or no
    // agent answers (ADR-0131).
    func answerGuest(_ id: GuestHostCallID, _ answer: GuestHostAnswer) async throws -> Bool
    // Returns once the run holds nothing of the network, so that vmnet takes its subnet again (ADR-0078).
    func leaveSharedNetwork() async throws
    func joinSharedNetwork(_ join: SharedNetworkJoin) async throws
    // Where the filter hands the TLS flows of the machine's grants, as osmatesd serves them; nil: nowhere (ADR-0160).
    func setCredentialRoutes(_ routes: CredentialRoutes?) async throws
    // The credential proxy's records, which the worker's log, Network Activity and events take as its filter's.
    func noteEgress(_ records: [EgressRecord]) async throws
    // The person's install with approval, or removal, of the credential authority in the guest's trust.
    func setTrust(_ request: GuestTrustRequest) async throws -> GuestTrustState
    // osmatesd's firmware update only: BitLocker through the agent, which no client's request reaches (ADR-0172).
    func bitLocker(_ request: BitLockerRequest) async throws -> BitLockerAnswer
    // Until the agent of the app's build answers, BitLocker's screen or a stop code shows, or `timeout` ends; Windows'
    // update work on the screen extends it to `FirmwareUpdate.longestBootWait`.
    func waitForWindowsBoot(timeout: Duration) async throws -> WindowsBootWait
    // A Windows machine's apps in Mac windows of their own; `opening` is an app the worker opens once it is on, for a
    // launcher the person started. A refusal is the state with its reason (ADR-0249 point 2).
    func setSeamless(_ on: Bool, opening: String?) async throws -> SeamlessState
    func seamlessState() async throws -> SeamlessState
    // The worker's endpoint for one app's launcher, or for its own windows without an app (ADR-0249 point 13).
    func seamlessEndpoint(app: String?, opened: Bool) async throws -> SeamlessEndpoint
}

// An XPC endpoint, which only the XPC layer makes and opens, so that this layer needs no XPC (ADR-0249 point 13).
public struct SeamlessEndpoint: Sendable {
    public let value: any Sendable

    public init(_ value: any Sendable) {
        self.value = value
    }
}

// Who sent input: the window's own input is the person's and never comes this way.
public enum InputOrigin: String, Codable, Hashable, Sendable {
    case person
    case agent
}

extension MachineControl {
    public func perform(_ actions: [InputAction], by caller: InputCaller) async throws {
        try await perform(actions, by: caller, origin: .person)
    }

    public func perform(_ actions: [InputAction], by caller: InputCaller, origin: InputOrigin) async throws {
        try await perform(actions, by: caller, origin: origin, frame: nil)
    }
}

// The first display's, as most callers want.
extension MachineControl {
    public func screenshot(maxPixelSize: Int?) async throws -> Screenshot {
        try await screenshot(display: 0, maxPixelSize: maxPixelSize)
    }

    public func resizeDisplay(_ display: DisplaySpec) async throws -> DisplayResizeResult {
        try await resizeDisplay(display, on: 0)
    }

    public func displayState() async throws -> DisplayState {
        try await displayState(display: 0)
    }

    public func waitForDisplay(_ condition: DisplayCondition, timeout: Duration) async throws -> DisplayWait {
        try await waitForDisplay(condition, timeout: timeout, display: 0)
    }
}
