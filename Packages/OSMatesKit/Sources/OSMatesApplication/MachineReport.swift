import Foundation
import OSMatesDomain

// What a worker's machine window shows of its machine, from the runner (ADR-0048).
public struct MachineReport: Hashable, Sendable {
    public var state: VirtualMachineState
    // Why the machine stopped or failed, or a problem it reported while running.
    public var detail: String?
    public var pauseReason: PauseReason?
    // The guest was asked to shut down from the window and has not yet; it may decline.
    public var isShutDownRequested: Bool
    // What the display shows: its size, scale and density.
    public var display: DisplaySpec?
    public var clipboard: ClipboardStatus?
    // How Command reaches a Windows or Linux guest from the window; nil for a macOS guest (ADR-0054).
    public var shortcuts: ShortcutProfile?
    // A snapshot of the running machine has held it for a second or more, and still does (ADR-0053).
    public var isTakingSnapshot: Bool
    // A stop that waits for Windows (ADR-0060), or the window's Shut Down while Windows shows its update work.
    public var shutdownWait: ShutdownWait?
    // The guest still ran when the window's shut-down notice ended (ADR-0060).
    public var isShutDownUnanswered: Bool
    // The agent that drives the machine, while one does (ADR-0077 point 12).
    public var control: ControlState?
    // The worker's last check of the guest's network while it runs, and why the host gave it none (ADR-0078).
    public var network: GuestNetwork?
    public var networkProblem: HostNetworkProblem?
    // The machine has a suspension place and an engine that saves its memory, and a suspend saves it now (ADR-0064).
    public var canSuspend: Bool
    public var isSuspending: Bool
    // The version of the osmatesd of another build the worker meets, which ends the machine only through `end`
    // (ADR-0093 point 14).
    public var otherBuild: String?
    // An engine machine's sound settings, microphone and Mac devices, without its counters (ADR-0099).
    public var sound: SoundReport?

    public init(
        state: VirtualMachineState, detail: String? = nil, pauseReason: PauseReason? = nil,
        isShutDownRequested: Bool = false, display: DisplaySpec? = nil, clipboard: ClipboardStatus? = nil,
        shortcuts: ShortcutProfile? = nil, isTakingSnapshot: Bool = false, shutdownWait: ShutdownWait? = nil,
        isShutDownUnanswered: Bool = false, control: ControlState? = nil, network: GuestNetwork? = nil,
        networkProblem: HostNetworkProblem? = nil, canSuspend: Bool = false, isSuspending: Bool = false,
        otherBuild: String? = nil, sound: SoundReport? = nil
    ) {
        self.state = state
        self.detail = detail
        self.pauseReason = pauseReason
        self.isShutDownRequested = isShutDownRequested
        self.display = display
        self.clipboard = clipboard
        self.shortcuts = shortcuts
        self.isTakingSnapshot = isTakingSnapshot
        self.shutdownWait = shutdownWait
        self.isShutDownUnanswered = isShutDownUnanswered
        self.control = control
        self.network = network
        self.networkProblem = networkProblem
        self.canSuspend = canSuspend
        self.isSuspending = isSuspending
        self.otherBuild = otherBuild
        self.sound = sound
    }
}
