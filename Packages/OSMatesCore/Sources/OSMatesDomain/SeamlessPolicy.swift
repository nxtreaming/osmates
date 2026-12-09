import Foundation

// Which guest windows get a Mac window, and how order, focus, corners and borders follow from the agent's list
// (ADR-0249 points 4, 8 and 9). Points are display pixels; the list's frames are the virtual screen's.
public enum SeamlessPolicy {
    public typealias Window = GuestWindowList.Window

    public static let maximumShown = 64

    // The windows on the display, minimised ones included, at most the 64 nearest the top, front to back.
    public static func shown(_ list: GuestWindowList) -> [Window] {
        guard let display = list.display else { return [] }
        let area = GuestWindowList.Frame(
            left: display.x, top: display.y, right: display.x + display.width, bottom: display.y + display.height)
        return Array(
            list.windows.filter { $0.state == .minimized || meets($0.frame, area) }.sorted { $0.z < $1.z }
                .prefix(maximumShown))
    }

    // Whether a press at `point` would reach another window than `target`: one above it that holds the point and is
    // not its own popup, menu or tooltip.
    public static func covered(_ list: GuestWindowList, at point: DisplayPoint, target handle: UInt64) -> Bool {
        guard let target = list.window(handle) else { return false }
        return list.windows.contains { window in
            window.z < target.z && window.state != .minimized && !isOwn(window, of: target, in: list)
                && contains(list.onDisplay(window.frame), point)
        }
    }

    // Keys go to the guest only while its foreground is the key Mac window's guest window, one it owns at any depth,
    // or a window of its process.
    public static func keysReach(_ list: GuestWindowList, keyWindow handle: UInt64) -> Bool {
        guard list.foreground != 0 else { return false }
        guard list.foreground != handle else { return true }
        guard let foreground = list.window(list.foreground), let key = list.window(handle) else { return false }
        return foreground.process == key.process || isOwned(foreground, by: handle, in: list)
    }

    // The order `windows/arrange` takes from the Mac's, front to back: windows that activate and are not elevated,
    // each owned window right above the window it is owned by, topmost ones above the rest as Windows keeps them; nil
    // when the guest has them in that order already.
    public static func arrangement(macOrder: [UInt64], list: GuestWindowList) -> [UInt64]? {
        let windows = Dictionary(list.windows.map { ($0.handle, $0) }) { first, _ in first }
        var seen: Set<UInt64> = []
        let arranged = macOrder.compactMap { handle -> Window? in
            guard let window = windows[handle], window.activates, !window.elevated, seen.insert(handle).inserted
            else { return nil }
            return window
        }
        let handles = Set(arranged.map(\.handle))
        var owned: [UInt64: [Window]] = [:]
        var roots: [Window] = []
        for window in arranged {
            if window.ownedBy != 0, handles.contains(window.ownedBy) {
                owned[window.ownedBy, default: []].append(window)
            } else {
                roots.append(window)
            }
        }
        var order: [Window] = []
        var placed: Set<UInt64> = []
        func place(_ window: Window) {
            guard placed.insert(window.handle).inserted else { return }
            for child in owned[window.handle] ?? [] {
                place(child)
            }
            order.append(window)
        }
        roots.forEach(place)
        order = order.filter(\.topmost) + order.filter { !$0.topmost }
        guard order.count > 1, zip(order, order.dropFirst()).contains(where: { $0.z > $1.z }) else { return nil }
        return order.map(\.handle)
    }

    // The radius of the window's corners in Mac points: Windows 11 rounds by 8 pixels at 96 DPI, and menus and
    // tooltips by 4.
    public static func corners(_ window: Window, scale: Int) -> Double {
        let pixels: Double =
            switch window.corners {
            case .round: 8
            case .small: 4
            case .square: 0
            }
        return pixels * Double(window.dpi) / 96 / Double(max(scale, 1))
    }

    // The invisible resize borders between the window's outer rectangle and the frame people see.
    public static func borders(_ window: Window) -> PixelInsets {
        let side = { (pixels: Int) in min(max(pixels, 0), GuestWindowList.maximumBorder) }
        return PixelInsets(
            left: side(window.frame.left - window.outer.left), top: side(window.frame.top - window.outer.top),
            right: side(window.outer.right - window.frame.right),
            bottom: side(window.outer.bottom - window.frame.bottom))
    }

    // A popup, menu or tooltip owned by the window at any depth, or of its process, as a menu is often owned by none.
    private static func isOwn(_ window: Window, of target: Window, in list: GuestWindowList) -> Bool {
        guard [.popup, .menu, .tip].contains(window.kind) else { return false }
        return window.process == target.process || isOwned(window, by: target.handle, in: list)
    }

    private static func isOwned(_ window: Window, by handle: UInt64, in list: GuestWindowList) -> Bool {
        var above = window.ownedBy
        for _ in 0..<list.windows.count where above != 0 {
            if above == handle { return true }
            above = list.window(above)?.ownedBy ?? 0
        }
        return false
    }

    private static func meets(_ frame: GuestWindowList.Frame, _ area: GuestWindowList.Frame) -> Bool {
        frame.left < area.right && frame.right > area.left && frame.top < area.bottom && frame.bottom > area.top
    }

    private static func contains(_ frame: GuestWindowList.Frame, _ point: DisplayPoint) -> Bool {
        point.x >= frame.left && point.x < frame.right && point.y >= frame.top && point.y < frame.bottom
    }
}
