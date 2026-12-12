import Foundation
import OSMatesDomain

// Which host shows which guest window, and how (ADR-0249 points 8 and 13): an app's windows go to its launcher's
// session once it is connected, wait up to 2 s for it after the worker asked osmatesd to open it, and otherwise stay in
// the worker's own host. A window owned by another goes where the first window of its chain goes, so that a dialog
// stays with its window.
extension AppsOnlyState {
    static let keyKinds: Set<GuestWindowList.Kind> = [.main, .owned, .popup]
    static let listedKinds: Set<GuestWindowList.Kind> = [.main, .owned]

    // Every host the view gave windows to or has a session of.
    var hosts: Set<Host> {
        Set(sent.keys).union(sessions.map { Host.launcher(app: $0) })
    }

    func app(of window: GuestWindowList.Window) -> String {
        guard let list else { return window.app }
        var root = window
        for _ in 0..<list.windows.count {
            guard root.ownedBy != 0, let above = list.window(root.ownedBy) else { break }
            root = above
        }
        return root.app
    }

    func hasWindows(_ app: String) -> Bool {
        guard let list else { return false }
        return SeamlessPolicy.shown(list).contains { self.app(of: $0) == app }
    }

    // Nil while the app's launcher may still answer.
    func host(ofApp app: String) -> Host? {
        if sessions.contains(app) { return .launcher(app: app) }
        if launcherApps.contains(app), !fallback.contains(app) { return nil }
        return .worker
    }

    func host(of handle: UInt64) -> Host? {
        guard let window = list?.window(handle) else { return nil }
        return host(ofApp: app(of: window))
    }

    // MARK: - Launchers (ADR-0249 point 13)

    // osmatesd's answer to the guest's apps: the ones that have a launcher now, none while the setting is off.
    public mutating func launchersChanged(_ apps: Set<String>, at now: ContinuousClock.Instant) -> [Effect] {
        launcherApps = apps
        return windowsChanged(at: now)
    }

    // A session that takes over from an earlier one of the app, as a launcher opened anew does, gets every window again.
    public mutating func sessionConnected(app: String, at now: ContinuousClock.Instant) -> [Effect] {
        let host = Host.launcher(app: app)
        guard phase != .off else { return [.endHost(host, reason: reason)] }
        var effects: [Effect] = []
        if !sessions.insert(app).inserted {
            sent[host] = nil
            reports[host] = nil
            if activeHost == host {
                activeHost = nil
            }
            effects += letGoOfKeys(of: host)
        }
        launcherWaits[app] = nil
        fallback.remove(app)
        return effects + windowsChanged(at: now)
    }

    // A launcher's hello: this build's, for the app its endpoint was made for; nil when it is.
    public static func helloRefusal(build: String, app: String?, workerBuild: String, endpointApp: String) -> String? {
        guard build == workerBuild else { return "a launcher of another build (\(build))" }
        guard app == endpointApp else { return "a launcher of another app" }
        return nil
    }

    // The Dock menu's Open App: the app opens, unless it has windows, which come to the front with their host active.
    public mutating func openApp(_ app: String, at now: ContinuousClock.Instant) -> [Effect] {
        guard phase == .on, let list else { return [] }
        let windows = SeamlessPolicy.shown(list).filter { self.app(of: $0) == app && $0.state != .minimized }
        guard !windows.isEmpty else {
            return hasWindows(app) ? restoreFront(of: app) : [.openApp(app)]
        }
        pendingFront.formUnion(windows.map(\.handle))
        let effects = windowsChanged(at: now)
        guard let host = host(ofApp: app) else { return effects }
        // The worker runs the Dock menu, so it hands the activation to a launcher itself.
        return effects + [host == .worker ? .activate(host) : .yield(.worker, to: host)]
    }

    // Only minimised windows: the front-most of them is restored, which brings it forward.
    private func restoreFront(of app: String) -> [Effect] {
        guard let list,
            let window = SeamlessPolicy.shown(list).first(where: { self.app(of: $0) == app && $0.kind == .main })
        else { return [] }
        return [.act(window.handle, .restore), .act(window.handle, .focus)]
    }

    public struct ShownWindow: Equatable, Sendable {
        public var host: Host
        public var app: String
        public var spec: AppWindowSpec
    }

    // Each host's app windows as it was last sent them, the worker's first.
    public var shownWindows: [ShownWindow] {
        let order = [Host.worker] + sessions.sorted().map { Host.launcher(app: $0) }
        return order.flatMap { host in
            (sent[host] ?? []).map { spec in
                ShownWindow(host: host, app: list?.window(spec.id).map { app(of: $0) } ?? "", spec: spec)
            }
        }
    }

    public var keyAppWindow: UInt64? {
        phase == .on ? keyWindow : nil
    }

    // Whether an app window of any host is key, which the clipboard follows as the machine window's (ADR-0045).
    public var appWindowIsKey: Bool {
        phase == .on && reports.values.contains { $0.values.contains(where: \.isKey) }
    }

    // The launcher quit or its session failed: any windows it still had go to the worker's host.
    public mutating func sessionEnded(app: String, at now: ContinuousClock.Instant) -> [Effect] {
        let host = Host.launcher(app: app)
        guard sessions.remove(app) != nil else { return [] }
        sent[host] = nil
        reports[host] = nil
        quitting[app] = nil
        windowless[app] = nil
        if activeHost == host {
            activeHost = nil
        }
        fallback.insert(app)
        return letGoOfKeys(of: host) + windowsChanged(at: now)
    }

    // osmatesd could not open the app's launcher.
    public mutating func launcherFailed(app: String, at now: ContinuousClock.Instant) -> [Effect] {
        launcherWaits[app] = nil
        fallback.insert(app)
        return windowsChanged(at: now)
    }

    // A launcher's Quit: each of its main windows is asked to close, which lets the app ask to save; the session ends
    // once they are gone, and the launcher gives up after 10 s while one still shows.
    public mutating func quitApp(_ host: Host, at now: ContinuousClock.Instant) -> [Effect] {
        guard case .launcher(let app) = host, sessions.contains(app), let list else { return [] }
        quitting[app] = now + Self.quitWait
        let mains = SeamlessPolicy.shown(list).filter { $0.kind == .main && self.app(of: $0) == app }
        return mains.map { .act($0.handle, .close) } + windowsChanged(at: now)
    }

    // MARK: - The hosts' windows

    // Each host's windows as the latest list has them, sent where they changed.
    mutating func windowsChanged(at now: ContinuousClock.Instant) -> [Effect] {
        guard phase == .on, let list, let layout else { return [] }
        var effects: [Effect] = []
        var groups: [Host: [GuestWindowList.Window]] = [:]
        var apps: Set<String> = []
        for window in SeamlessPolicy.shown(list) {
            let app = app(of: window)
            apps.insert(app)
            if window.state != .minimized {
                placements[window.handle] = Placement(
                    frame: list.onDisplay(window.frame), outer: list.onDisplay(window.outer))
            }
            guard let host = host(ofApp: app) else {
                if launcherWaits[app] == nil {
                    launcherWaits[app] = now + Self.launcherWait
                    effects.append(.openLauncher(app: app))
                }
                continue
            }
            // One wholly past the visible frame, as over the taskbar, has no Mac window.
            guard isShown(window, layout: layout, list: list) else { continue }
            groups[host, default: []].append(window)
        }
        let listed = Set(list.windows.map(\.handle))
        placements = placements.filter { listed.contains($0.key) }
        for app in Array(launcherWaits.keys) where !apps.contains(app) {
            launcherWaits[app] = nil
        }
        effects += endIdleSessions(apps: apps, at: now)
        for host in ([Host.worker] + sessions.sorted().map { Host.launcher(app: $0) }) {
            let specs = (groups[host] ?? []).enumerated().map { order, window in
                spec(of: window, order: order, layout: layout, list: list)
            }
            guard sent[host] != specs else { continue }
            sent[host] = specs
            effects.append(.windows(host, specs))
            pendingFront.subtract(specs.filter(\.front).map(\.id))
        }
        return effects + followFrames()
    }

    // A session's app with no window: at once after its Quit, else 2 s after its last window went.
    private mutating func endIdleSessions(apps: Set<String>, at now: ContinuousClock.Instant) -> [Effect] {
        var effects: [Effect] = []
        for app in apps {
            windowless[app] = nil
            hadWindow.insert(app)
        }
        for app in sessions.sorted() where !apps.contains(app) {
            let since = windowless[app] ?? now
            windowless[app] = since
            guard quitting[app] != nil || (hadWindow.contains(app) && now >= since + Self.launcherIdle) else {
                continue
            }
            let host = Host.launcher(app: app)
            sessions.remove(app)
            sent[host] = nil
            reports[host] = nil
            quitting[app] = nil
            windowless[app] = nil
            hadWindow.remove(app)
            if activeHost == host {
                activeHost = nil
            }
            effects += letGoOfKeys(of: host) + [.endHost(host, reason: nil)]
        }
        return effects
    }

    // Whether the Mac shows any of the window: a minimised one shows in the Dock wherever it was.
    func isShown(_ window: GuestWindowList.Window, layout: SeamlessLayout, list: GuestWindowList) -> Bool {
        window.state == .minimized || layout.cut(list.onDisplay(window.outer)) != nil
    }

    // The window's place on the Mac is the part of its outer frame on the display and in the visible frame; its
    // content and crop are the part of its frame in that.
    func spec(of window: GuestWindowList.Window, order: Int, layout: SeamlessLayout, list: GuestWindowList)
        -> AppWindowSpec
    {
        let minimized = window.state == .minimized
        var placement =
            minimized
            ? placements[window.handle] ?? Self.middle(of: layout)
            : Placement(frame: list.onDisplay(window.frame), outer: list.onDisplay(window.outer))
        if layout.cut(placement.outer) == nil {
            placement = Self.middle(of: layout)
        }
        let shown = layout.cut(placement.outer) ?? placement.outer
        let points = Double(layout.scale)
        let inner = placement.frame
        let left = max(inner.left, shown.left)
        let top = max(inner.top, shown.top)
        let right = min(inner.right, shown.right)
        let bottom = min(inner.bottom, shown.bottom)
        let crop =
            right > left && bottom > top ? DisplayRect(x: left, y: top, width: right - left, height: bottom - top) : nil
        let content = crop.map { crop in
            MacRect(
                x: Double(crop.x - shown.left) / points, y: Double(shown.bottom - crop.maxY) / points,
                width: Double(crop.width) / points, height: Double(crop.height) / points)
        }
        return AppWindowSpec(
            id: window.handle,
            title: GuestText.cut(GuestText.escaped(window.title), maximumBytes: Self.titleBytes).text,
            frame: layout.macRect(of: shown), content: content ?? MacRect(x: 0, y: 0, width: 0, height: 0),
            crop: crop ?? DisplayRect(x: 0, y: 0, width: 0, height: 0),
            cornerRadius: SeamlessPolicy.corners(window, scale: layout.scale),
            canBecomeKey: window.activates && window.enabled && Self.keyKinds.contains(window.kind),
            ignoresInput: window.kind == .tip, minimized: minimized, ownedBy: window.ownedBy, order: order,
            front: pendingFront.contains(window.handle),
            listed: window.activates && Self.listedKinds.contains(window.kind))
    }

    // A window minimised before the view saw it anywhere else: half the display, in its middle.
    static func middle(of layout: SeamlessLayout) -> Placement {
        let width = layout.displayWidth / 2
        let height = layout.displayHeight / 2
        let left = (layout.displayWidth - width) / 2
        let top = (layout.displayHeight - height) / 2
        let frame = GuestWindowList.Frame(left: left, top: top, right: left + width, bottom: top + height)
        return Placement(frame: frame, outer: frame)
    }

    // Frames go while an app window shows on the Mac, and while the guest restored one its host still has minimised, so
    // that a frame waits for it as the Mac shows it; one not yet reported shows unless it is minimised.
    mutating func followFrames() -> [Effect] {
        let wanted =
            phase == .on
            && sent.contains { host, specs in
                specs.contains { spec in
                    guard let report = reports[host]?[spec.id] else { return !spec.minimized }
                    return (report.isVisible && !report.isMiniaturized) || (report.isMiniaturized && !spec.minimized)
                }
            }
        guard wanted != framesOn else { return [] }
        framesOn = wanted
        return [.frames(wanted)]
    }

    // MARK: - The guest's foreground (ADR-0249 point 9)

    // A foreground the guest moved on its own, as to a window an app opened or a dialog, comes to the front of its
    // app's windows; when one of the view's hosts is the active app, that one activates the window's host itself, in
    // one step, and otherwise the window's host bounces its Dock tile once and nothing activates. The first list brings
    // its foreground forward with the view.
    mutating func followForeground(from before: UInt64?, isFirst: Bool) -> [Effect] {
        guard let list else { return [] }
        let foreground = list.foreground
        guard foreground != 0, foreground != before, let window = list.window(foreground), window.state != .minimized,
            SeamlessPolicy.shown(list).contains(where: { $0.handle == foreground })
        else { return [] }
        guard !isFirst else {
            pendingFront.insert(foreground)
            return []
        }
        guard foreground != keyWindow, foreground != focusAsked else { return [] }
        pendingFront.insert(foreground)
        guard let host = host(ofApp: app(of: window)) else { return [] }
        guard let active = activeHost else { return [.attention(host)] }
        return active == host ? [] : [.yield(active, to: host)]
    }
}
