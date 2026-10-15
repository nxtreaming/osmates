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

    public init(
        state: VirtualMachineState, detail: String? = nil, pauseReason: PauseReason? = nil,
        isShutDownRequested: Bool = false, display: DisplaySpec? = nil, clipboard: ClipboardStatus? = nil,
        shortcuts: ShortcutProfile? = nil
    ) {
        self.state = state
        self.detail = detail
        self.pauseReason = pauseReason
        self.isShutDownRequested = isShutDownRequested
        self.display = display
        self.clipboard = clipboard
        self.shortcuts = shortcuts
    }
}
