import Foundation

// Which of a machine's displays after the first have a window (ADR-0188). Display 0 is the machine's window itself. A
// display's window opens the first time the guest sets the display up while its port is connected, and stays while
// the machine runs and the port stays connected: a mode change or a restart turns the scanout off for a moment, and the
// window shows it dark meanwhile. A port that loses its monitor hides its window, and the guest's setting it up after
// the next connection opens it again (ADR-0226). The person's close hides it until the Dock icon brings every window
// back, or Full Screen on All Displays the ones of the screens it fills; a stop closes them all, and the next run opens
// each again when the guest sets it up.
public struct DisplayWindowSet: Equatable, Sendable {
    public enum Window: Equatable, Sendable {
        // The guest has not set the display up since its port was connected in this run.
        case waiting
        case shown
        // The person closed it.
        case closed
        // Its port has no monitor.
        case disconnected
    }

    public enum Change: Equatable, Sendable {
        case show(Int)
        case hide(Int)
    }

    // Every display's, display 0's included, which stays `.shown`.
    public private(set) var windows: [Window]

    public init(count: Int) {
        windows = [.shown] + Array(repeating: .waiting, count: max(count, 1) - 1)
    }

    public mutating func displayConnected(_ index: Int) -> [Change] {
        guard index > 0, windows.indices.contains(index), windows[index] == .disconnected else { return [] }
        windows[index] = .waiting
        return []
    }

    public mutating func displayDisconnected(_ index: Int) -> [Change] {
        guard index > 0, windows.indices.contains(index), windows[index] != .disconnected else { return [] }
        defer { windows[index] = .disconnected }
        return windows[index] == .shown ? [.hide(index)] : []
    }

    // The guest drew the display at a size, the first time when it set it up.
    public mutating func displayShown(_ index: Int) -> [Change] {
        guard index > 0, windows.indices.contains(index), windows[index] == .waiting else { return [] }
        windows[index] = .shown
        return [.show(index)]
    }

    public mutating func personClosed(_ index: Int) -> [Change] {
        guard index > 0, windows.indices.contains(index), windows[index] == .shown else { return [] }
        windows[index] = .closed
        return [.hide(index)]
    }

    // A click on the Dock icon, which shows the machine's window too, or Full Screen on All Displays for the displays
    // of the screens it fills.
    public mutating func personReopened(_ displays: Set<Int>? = nil) -> [Change] {
        windows.indices.filter { windows[$0] == .closed && displays?.contains($0) != false }.map { index in
            windows[index] = .shown
            return .show(index)
        }
    }

    public mutating func machineStopped() -> [Change] {
        windows.indices.dropFirst().compactMap { index in
            defer {
                if windows[index] != .disconnected {
                    windows[index] = .waiting
                }
            }
            return windows[index] == .shown ? .hide(index) : nil
        }
    }
}
