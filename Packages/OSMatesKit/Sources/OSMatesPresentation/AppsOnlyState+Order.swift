import Foundation
import OSMatesDomain

// The Mac's order wins (ADR-0249 point 9): a window that becomes key or main, or an app that activates or hides, has
// the worker read the Mac's order and send it to the guest; a window the person made key on the Mac asks the guest's
// foreground too, so that keys reach it. What the Mac does to a window itself, minimising, restoring or moving it, goes
// to the guest (point 10).
extension AppsOnlyState {
    public enum WindowAction: Equatable, Sendable {
        case minimize, restore, close, focus
    }

    // A host's report of its windows: key, main, miniaturised, shown, and a frame the Mac changed itself.
    public mutating func hostReported(_ host: Host, _ windows: [AppWindowReport], at now: ContinuousClock.Instant)
        -> [Effect]
    {
        guard phase == .on, hosts.contains(host) else { return [] }
        let before = reports[host] ?? [:]
        reports[host] = Dictionary(windows.map { ($0.id, $0) }) { first, _ in first }
        var effects: [Effect] = []
        // The reporting host knows its own windows now; another's say what they said last.
        let others = reports.filter { $0.key != host && $0.value.values.contains(where: \.isKey) }
        let key = windows.first(where: \.isKey)?.id ?? others.first?.value.values.first(where: \.isKey)?.id
        let main = windows.first(where: \.isMain)?.id
        let mainChanged = main != before.values.first(where: \.isMain)?.id
        if key != keyWindow || mainChanged {
            effects.append(.readMacOrder)
        }
        // The guest has one keyboard: what the router of the host that had the key window holds goes up once another
        // host's window is key, or none is, as another Mac app became active.
        let hostWithKey = windows.contains(where: \.isKey) ? host : others.first?.key
        if let previous = keyHost, previous != hostWithKey {
            effects += letGoOfKeys(of: previous)
        }
        keyHost = hostWithKey
        if key != keyWindow {
            keyWindow = key
            if let key, !keysReach(key), focusAsked != key, list?.window(key)?.elevated == false {
                focusAsked = key
                effects.append(.act(key, .focus))
            }
        }
        for report in windows {
            effects += followMac(report, before: before[report.id])
        }
        return effects + followFrames()
    }

    // The Mac minimised or restored a window, or moved it, which the guest's state does not say yet.
    private func followMac(_ report: AppWindowReport, before: AppWindowReport?) -> [Effect] {
        guard let list, let window = list.window(report.id) else { return [] }
        var effects: [Effect] = []
        let minimized = window.state == .minimized
        if let before, before.isMiniaturized != report.isMiniaturized, report.isMiniaturized != minimized {
            effects += report.isMiniaturized ? [.act(report.id, .minimize)] : [.act(report.id, .restore)]
            if !report.isMiniaturized {
                effects.append(.act(report.id, .focus))
            }
        }
        if let frame = report.frame, !minimized, let outer = guestFrame(of: frame, for: window) {
            effects.append(.act(report.id, .place(outer)))
        }
        return effects
    }

    // A Mac window's frame as the guest window's outer frame in the virtual screen's pixels, to the nearest pixel. The
    // Mac window shows the cut part of the outer frame: moved at its size, the whole window moves with it; resized, a
    // side still at the edge of the shown area keeps what was cut off past it, so the next list shows what the Mac did.
    func guestFrame(of rect: MacRect, for window: GuestWindowList.Window) -> GuestWindowList.Frame? {
        guard let layout, let list else { return nil }
        let points = Double(layout.scale)
        let pixel = { (value: Double) -> Int in
            Int(min(max(value * points, -32767), 32767).rounded())
        }
        let mac = GuestWindowList.Frame(
            left: pixel(rect.x - layout.origin.x), top: pixel(layout.origin.y - rect.maxY),
            right: pixel(rect.maxX - layout.origin.x), bottom: pixel(layout.origin.y - rect.y))
        guard mac.width > 0, mac.height > 0 else { return nil }
        let outer = list.onDisplay(window.outer)
        let shown = layout.cut(outer) ?? outer
        let area = layout.shownArea
        // Points round to a pixel either way.
        let near = { (one: Int, other: Int) in abs(one - other) <= 1 }
        let frame: GuestWindowList.Frame
        if near(mac.width, shown.width), near(mac.height, shown.height) {
            let (dx, dy) = (mac.left - shown.left, mac.top - shown.top)
            frame = GuestWindowList.Frame(
                left: outer.left + dx, top: outer.top + dy, right: outer.right + dx, bottom: outer.bottom + dy)
        } else {
            frame = GuestWindowList.Frame(
                left: mac.left - (mac.left <= area.left + 1 ? shown.left - outer.left : 0),
                top: mac.top - (mac.top <= area.top + 1 ? shown.top - outer.top : 0),
                right: mac.right + (mac.right >= area.right - 1 ? outer.right - shown.right : 0),
                bottom: mac.bottom + (mac.bottom >= area.bottom - 1 ? outer.bottom - shown.bottom : 0))
        }
        let x = list.display?.x ?? 0
        let y = list.display?.y ?? 0
        let limit = { (value: Int) in min(max(value, -32767), 32767) }
        return GuestWindowList.Frame(
            left: limit(frame.left + x), top: limit(frame.top + y), right: limit(frame.right + x),
            bottom: limit(frame.bottom + y))
    }

    // A host that is no longer the active app holds no key in the guest, as the machine window's capture lets go when
    // it resigns.
    public mutating func hostActive(_ host: Host, _ isActive: Bool) -> [Effect] {
        guard phase == .on else { return [] }
        if isActive {
            activeHost = host
            return [.readMacOrder]
        }
        if activeHost == host {
            activeHost = nil
        }
        return letGoOfKeys(of: host)
    }

    // A host's Minimize, Close or Focus; a restore asks the guest's foreground after it.
    public mutating func windowAction(_ host: Host, window: UInt64, _ action: WindowAction) -> [Effect] {
        guard phase == .on, sent[host]?.contains(where: { $0.id == window }) == true else { return [] }
        switch action {
        case .minimize: return [.act(window, .minimize)]
        case .restore: return [.act(window, .restore), .act(window, .focus)]
        case .close: return [.act(window, .close)]
        case .focus:
            focusAsked = window
            return [.act(window, .focus)]
        }
    }

    // The Mac's windows front to back by window number, of every app: the order to send the guest, unless it has it
    // already or one is on its way, which the next then follows.
    public mutating func macOrder(_ windowNumbers: [Int], at now: ContinuousClock.Instant) -> [Effect] {
        guard phase == .on else { return [] }
        var handles: [Int: UInt64] = [:]
        for report in reports.values.lazy.flatMap(\.values) {
            handles[report.windowNumber] = report.id
        }
        macHandles = windowNumbers.compactMap { handles[$0] }
        return arrange()
    }

    private mutating func arrange() -> [Effect] {
        guard !arranging else {
            arrangePending = true
            return []
        }
        guard let list, let order = SeamlessPolicy.arrangement(macOrder: macHandles, list: list) else {
            return flushPointer()
        }
        // The guest's list after the last arrangement has yet to come.
        if let last = lastArrangement, last.order == order, last.answered.map({ list.generation < $0 }) ?? true {
            return flushPointer()
        }
        arranging = true
        lastArrangement = (order, nil)
        return [.arrange(order)]
    }

    // The guest answered an arrangement with its generation after it, or failed it.
    public mutating func arranged(generation: UInt64?, at now: ContinuousClock.Instant) -> [Effect] {
        arranging = false
        if let generation, lastArrangement != nil {
            lastArrangement?.answered = generation
        } else {
            lastArrangement = nil
        }
        var effects = flushPointer()
        if arrangePending {
            arrangePending = false
            effects += arrange()
        }
        return effects
    }

    // A window's action answered; a focus Windows took moves the foreground the keys wait for.
    public mutating func acted(on window: UInt64, _ action: GuestWindowAction, _ result: GuestWindowActResult?)
        -> [Effect]
    {
        guard phase == .on, action == .focus else { return [] }
        if result?.done != true, focusAsked == window {
            focusAsked = nil
        }
        guard let result else { return [] }
        foreground = result.foreground
        return flushKeysIfTheyReach()
    }
}
