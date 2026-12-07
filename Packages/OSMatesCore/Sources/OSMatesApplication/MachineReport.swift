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
    // The worker's last check of the guest's network while it runs (ADR-0078).
    public var network: GuestNetwork?
    // The machine has a suspension place and an engine that saves its memory, and a suspend saves it now (ADR-0064).
    public var canSuspend: Bool
    public var isSuspending: Bool
    // The version of the osmatesd of another build the worker meets, which ends the machine only through `end`
    // (ADR-0093 point 14).
    public var otherBuild: String?
    // An engine machine's sound settings, microphone and Mac devices, without its counters (ADR-0099).
    public var sound: SoundReport?
    // An engine machine's camera settings, state and the Mac's camera (ADR-0198).
    public var camera: CameraReport?
    // The engine's framebuffer once a fall back was recorded, a run without the virtio GPU, and the worker installing
    // the app's Windows drivers (ADR-0114).
    public var displaySource: DisplaySource?
    public var isBasicDisplay: Bool
    public var isInstallingDrivers: Bool
    // A run started in macOS Recovery, until its guest agent answers, as after a restart into macOS (ADR-0237).
    public var isInRecovery: Bool
    // A Linux guest's 3D driver needs 4 KiB pages this run does not have, so its Vulkan programs get the Mac's GPU only
    // once OSMates starts the machine again (ADR-0193 point 7).
    public var vulkanOffUntilRestart: Bool
    // The run's network path and what its policy did to it: the window's subtitle and its Network Access menu
    // (ADR-0086).
    public var egress: EgressStatus?
    // The run's DVD drives, whether a disc goes in or out while it runs, and whether a change of one is under way
    // (ADR-0152).
    public var discDrives: [DiscDrive]?
    public var takesDiscs: Bool
    public var isChangingDisc: Bool
    // A name once per open view (ADR-0174).
    public var viewers: [String]
    // A macOS guest that can use less than half of the machine's memory, as its agent last said (ADR-0177).
    public var memoryShortfall: MacOSMemoryShortfall?
    // The devices macOS gives OSMates as the run sees them, which the window's USB menu lists; nil outside a run
    // (ADR-0191).
    public var usb: USBDeviceListing?
    // The units of the desktop's layout its agent reported, nil before one: logical where the desktop scales each
    // display, pixels on X11, which has one scale, so that each display's window asks at its own (ADR-0226).
    public var desktopUnits: DesktopLayout.Units?
    // A name osmatesd gave the machine while it runs, which its windows' titles take at once (ADR-0235).
    public var name: String?

    public init(
        state: VirtualMachineState, detail: String? = nil, pauseReason: PauseReason? = nil,
        isShutDownRequested: Bool = false, display: DisplaySpec? = nil, clipboard: ClipboardStatus? = nil,
        shortcuts: ShortcutProfile? = nil, isTakingSnapshot: Bool = false, shutdownWait: ShutdownWait? = nil,
        isShutDownUnanswered: Bool = false, control: ControlState? = nil, network: GuestNetwork? = nil,
        canSuspend: Bool = false, isSuspending: Bool = false,
        otherBuild: String? = nil, sound: SoundReport? = nil, displaySource: DisplaySource? = nil,
        isBasicDisplay: Bool = false, isInstallingDrivers: Bool = false, discDrives: [DiscDrive]? = nil,
        takesDiscs: Bool = false, isChangingDisc: Bool = false, viewers: [String] = [],
        memoryShortfall: MacOSMemoryShortfall? = nil, isInRecovery: Bool = false, vulkanOffUntilRestart: Bool = false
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
        self.canSuspend = canSuspend
        self.isSuspending = isSuspending
        self.otherBuild = otherBuild
        self.sound = sound
        self.displaySource = displaySource
        self.isBasicDisplay = isBasicDisplay
        self.isInstallingDrivers = isInstallingDrivers
        self.discDrives = discDrives
        self.takesDiscs = takesDiscs
        self.isChangingDisc = isChangingDisc
        self.viewers = viewers
        self.memoryShortfall = memoryShortfall
        self.isInRecovery = isInRecovery
        self.vulkanOffUntilRestart = vulkanOffUntilRestart
    }

    // The window's subtitle says Basic Display while Windows draws on the firmware framebuffer (ADR-0114).
    public var showsBasicDisplay: Bool {
        isBasicDisplay || displaySource == .firmware
    }
}
