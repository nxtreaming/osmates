import AppKit
import Metal
import OSMatesSeamlessWire
import os

// The Mac windows of one host: a launcher's app, or the worker's windows of apps without one (ADR-0249). It applies
// the worker's set of windows, draws its frames, sends the person's pointer and keys, and tells the worker what the
// Mac did to its windows.
@MainActor
public final class SeamlessHost {
    public struct Hello: Hashable, Sendable {
        public var build: String
        // Nil for the worker's own host.
        public var app: String?
        // The person opened the launcher, so the worker opens the app unless it has windows.
        public var opened: Bool

        public init(build: String, app: String?, opened: Bool) {
            self.build = build
            self.app = app
            self.opened = opened
        }
    }

    // A change the Mac made that the guest has not followed yet; the guest's older word waits this long for it.
    private struct MacChange<Value> {
        var value: Value
        var at: ContinuousClock.Instant
    }

    public var welcomed: (_ machineName: String, _ appName: String?) -> Void = { _, _ in }
    // Once, when the worker ends the session or it fails; not after `stop`.
    public var ended: (_ reason: String?) -> Void = { _ in }
    public var windowsChanged: (_ count: Int) -> Void = { _ in }

    private let transport: any SeamlessHostTransport
    private let hello: Hello
    private let device: (any MTLDevice)?
    private let renderer: SeamlessRenderer
    private let keys = SeamlessKeys()
    private var windows: [UInt64: SeamlessWindow] = [:]
    private var specs: [UInt64: HostWindowSpec] = [:]
    private var observers: [UInt64: [any NSObjectProtocol]] = [:]
    private var appObservers: [any NSObjectProtocol] = []
    // The frame each window was last given, and the minimised state last asked of AppKit.
    private var placed: [UInt64: NSRect] = [:]
    private var minimizing: [UInt64: Bool] = [:]
    private var macFrames: [UInt64: MacChange<NSRect>] = [:]
    private var macMinimized: [UInt64: MacChange<Bool>] = [:]
    private var movedByMac: Set<UInt64> = []
    private var needsDraw: Set<UInt64> = []
    private var cursor = NSCursor.arrow
    // A window the worker brought forward while the app was not active, which is key once it is.
    private var keyOnActivation: UInt64?
    private var isRunning = false
    private var reportDue = false
    private var drawDue = false

    static let macChangeWait = Duration.seconds(2)
    // A point either way, as the guest's pixels round a frame the Mac set.
    static let frameSlack = 1.0

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "apps-only")

    public init(
        transport: any SeamlessHostTransport, hello: Hello, device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()
    ) {
        self.transport = transport
        self.hello = hello
        self.device = device
        renderer = SeamlessRenderer(device: device)
        renderer.released = { [weak self] frame in self?.send(.released(slot: frame.slot, number: frame.number)) }
        renderer.presented = { [weak self] in self?.drawSoon() }
        keys.window = { [weak self] event in self?.keyWindow(of: event) }
        keys.send = { [weak self] key in self?.send(.key(key)) }
        if device == nil {
            Self.logger.error("No Metal device draws the app windows")
        }
    }

    public var windowCount: Int { windows.count }

    public var hasKeyWindow: Bool {
        (NSApp.keyWindow as? SeamlessWindow).map { windows[$0.id] === $0 } ?? false
    }

    public func start() throws {
        guard !isRunning else { return }
        isRunning = true
        do {
            try transport.start(
                receiving: { [weak self] delivery in self?.receive(delivery) },
                ended: { [weak self] reason in self?.finish(reason) })
        } catch {
            isRunning = false
            throw error
        }
        keys.start()
        observeApp()
        send(.hello(build: hello.build, app: hello.app, opened: hello.opened))
        send(.active(NSApp.isActive))
    }

    // Closes every window and the session, without `ended`.
    public func stop() {
        guard isRunning else { return }
        isRunning = false
        transport.cancel()
        keys.stop()
        appObservers.forEach(NotificationCenter.default.removeObserver)
        appObservers = []
        for id in Array(windows.keys) {
            close(id)
        }
        windowsChanged(0)
    }

    // False when the message is out of the wire's bounds, as a paste too large is.
    @discardableResult
    public func send(_ message: HostMessage) -> Bool {
        guard isRunning else { return false }
        do {
            try transport.send(message)
            return true
        } catch {
            Self.logger.error("The window host dropped a message: \(error, privacy: .public)")
            return false
        }
    }

    // Edit > Paste: the pasteboard as it is now; false, with the system's beep, when it holds nothing to paste.
    @discardableResult
    public func paste(from pasteboard: NSPasteboard = .general) -> Bool {
        guard let paste = SeamlessPaste.read(from: pasteboard), send(.paste(paste)) else {
            NSSound.beep()
            return false
        }
        return true
    }

    // MARK: - The worker's messages

    private func receive(_ delivery: WorkerDelivery) {
        guard isRunning else { return }
        switch delivery.message {
        case .welcome(let machineName, let appName):
            welcomed(machineName, appName)
        case .surface(let slot, _, _):
            if let surface = delivery.surface {
                renderer.replace(slot: slot, with: surface)
            }
        case .frame(let slot, let number):
            guard renderer.frame(SeamlessRenderer.Frame(slot: slot, number: number)) else { return }
            needsDraw = Set(windows.keys)
            drawNow()
        case .windows(let list):
            apply(list)
        case .activate:
            NSApp.activate()
        case .yield(let process):
            // The active app activates the other itself, which macOS 14's activation takes from the active app alone.
            _ = NSRunningApplication(processIdentifier: process)?.activate(from: .current, options: [])
        case .cursor(let wire):
            setCursor(SeamlessCursor.cursor(of: wire))
        case .keySteps(let serial, let menus):
            keys.steps(serial: serial, menus: menus)
        case .beep:
            NSSound.beep()
        case .attention:
            NSApp.requestUserAttention(.informationalRequest)
        case .end(let reason):
            finish(reason)
        }
    }

    private func finish(_ reason: String?) {
        guard isRunning else { return }
        stop()
        ended(reason)
    }

    // MARK: - Windows

    private func apply(_ list: [HostWindowSpec]) {
        let listed = Set(list.map(\.id))
        for id in windows.keys where !listed.contains(id) {
            close(id)
        }
        let now = ContinuousClock.now
        for spec in list {
            let window = windows[spec.id] ?? make(spec.id)
            update(window, to: spec, from: specs[spec.id], at: now)
            specs[spec.id] = spec
        }
        for spec in list {
            minimize(spec, at: now)
        }
        if !NSApp.isHidden {
            arrange(list)
        }
        windowsChanged(windows.count)
        drawSoon()
        reportSoon()
    }

    private func make(_ id: UInt64) -> SeamlessWindow {
        let window = SeamlessWindow(id: id, device: device)
        window.act = { [weak self] action in self?.send(.act(window: id, action: action)) }
        window.seamlessView.pointer = { [weak self] pointer in self?.send(.pointer(pointer)) }
        window.seamlessView.cursor = cursor
        windows[id] = window
        observe(window)
        return window
    }

    private func update(
        _ window: SeamlessWindow, to spec: HostWindowSpec, from old: HostWindowSpec?, at now: ContinuousClock.Instant
    ) {
        let id = spec.id
        let frame = NSRect(x: spec.frame.x, y: spec.frame.y, width: spec.frame.width, height: spec.frame.height)
        if let change = macFrames[id] {
            if Self.isClose(change.value, frame) || now - change.at >= Self.macChangeWait {
                macFrames[id] = nil
            }
        }
        if macFrames[id] == nil, !(placed[id].map { Self.isClose($0, frame) } ?? false) {
            placed[id] = frame
            window.setFrame(frame, display: false)
        }
        window.takesKey = spec.canBecomeKey
        window.ignoresMouseEvents = spec.ignoresInput
        if old?.content != spec.content || old?.crop != spec.crop || old?.cornerRadius != spec.cornerRadius {
            window.seamlessView.place(content: spec.content, crop: spec.crop, cornerRadius: spec.cornerRadius)
            window.invalidateShadow()
            needsDraw.insert(id)
        }
        if old?.title != spec.title {
            window.title = spec.title
        }
        if old?.title != spec.title || old?.listed != spec.listed {
            window.isExcludedFromWindowsMenu = !spec.listed
            if spec.listed {
                NSApp.changeWindowsItem(window, title: spec.title, filename: false)
            } else {
                NSApp.removeWindowsItem(window)
            }
        }
    }

    // A window the person restored from the Dock stays restored while the guest restores it, and one minimised stays.
    private func minimize(_ spec: HostWindowSpec, at now: ContinuousClock.Instant) {
        let id = spec.id
        guard let window = windows[id] else { return }
        if let change = macMinimized[id] {
            guard change.value != spec.minimized, now - change.at < Self.macChangeWait else {
                macMinimized[id] = nil
                return minimize(spec, at: now)
            }
            return
        }
        guard window.isMiniaturized != spec.minimized, minimizing[id] != spec.minimized else { return }
        minimizing[id] = spec.minimized
        if spec.minimized {
            window.miniaturize(nil)
        } else {
            window.deminiaturize(nil)
        }
    }

    // The front-most window stays where it is, or comes forward when the worker says so, and each next one goes right
    // below the one before: the rest of the Mac's windows keep their places.
    private func arrange(_ list: [HostWindowSpec]) {
        let shown = list.filter { !$0.minimized && windows[$0.id]?.isMiniaturized == false }
        let desired = SeamlessOrder.frontToBack(shown).compactMap { windows[$0] }
        guard let first = desired.first else { return }
        let forward = shown.contains(where: \.front)
        let onScreen = (NSWindow.windowNumbers(options: []) ?? []).map(\.intValue)
        let current = onScreen.compactMap { number in desired.first { $0.windowNumber == number } }
        if !forward, current.count == desired.count, zip(current, desired).allSatisfy({ $0 === $1 }) {
            return
        }
        if forward || !first.isVisible {
            first.orderFront(nil)
        }
        for (above, window) in zip(desired, desired.dropFirst()) {
            window.order(.below, relativeTo: above.windowNumber)
        }
        guard forward, let key = shown.first(where: { $0.front && $0.canBecomeKey }).flatMap({ windows[$0.id] })
        else { return }
        if NSApp.isActive {
            keyOnActivation = nil
            if !key.isKeyWindow {
                key.makeKey()
            }
        } else {
            keyOnActivation = key.id
        }
    }

    private func close(_ id: UInt64) {
        guard let window = windows.removeValue(forKey: id) else { return }
        observers.removeValue(forKey: id)?.forEach(NotificationCenter.default.removeObserver)
        specs[id] = nil
        if keyOnActivation == id {
            keyOnActivation = nil
        }
        placed[id] = nil
        minimizing[id] = nil
        macFrames[id] = nil
        macMinimized[id] = nil
        movedByMac.remove(id)
        needsDraw.remove(id)
        NSApp.removeWindowsItem(window)
        window.orderOut(nil)
        window.close()
    }

    private func setCursor(_ cursor: NSCursor) {
        self.cursor = cursor
        for window in windows.values {
            window.seamlessView.cursor = cursor
        }
        let number = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        if NSApp.isActive, windows.values.contains(where: { $0.windowNumber == number }) {
            cursor.set()
        }
    }

    private func keyWindow(of event: NSEvent) -> UInt64? {
        let window = (NSApp.keyWindow as? SeamlessWindow) ?? (event.window as? SeamlessWindow)
        guard let window, windows[window.id] === window else { return nil }
        return window.id
    }

    // MARK: - What the Mac did

    private func observe(_ window: SeamlessWindow) {
        let id = window.id
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ body: @escaping @MainActor (SeamlessHost) -> Void) -> any NSObjectProtocol
        {
            center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.windows[id] != nil else { return }
                    body(self)
                }
            }
        }
        let report: @MainActor (SeamlessHost) -> Void = { $0.reportSoon() }
        observers[id] = [
            on(NSWindow.didBecomeKeyNotification, report),
            on(NSWindow.didResignKeyNotification, report),
            on(NSWindow.didBecomeMainNotification, report),
            on(NSWindow.didResignMainNotification, report),
            on(NSWindow.didMiniaturizeNotification) { $0.miniaturized(id) },
            on(NSWindow.didDeminiaturizeNotification) { $0.miniaturized(id) },
            on(NSWindow.didMoveNotification) { $0.moved(id) },
            on(NSWindow.didResizeNotification) { $0.moved(id) },
            on(NSWindow.didChangeOcclusionStateNotification) { host in
                host.needsDraw.insert(id)
                host.drawSoon()
                host.reportSoon()
            },
        ]
    }

    private func observeApp() {
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ body: @escaping @MainActor (SeamlessHost) -> Void) -> any NSObjectProtocol
        {
            center.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isRunning else { return }
                    body(self)
                }
            }
        }
        appObservers = [
            on(NSApplication.didBecomeActiveNotification) { host in
                host.makeKeyOnActivation()
                host.send(.active(true))
                host.reportSoon()
            },
            on(NSApplication.didResignActiveNotification) { host in
                host.send(.active(false))
                host.reportSoon()
            },
            on(NSApplication.didHideNotification) { $0.reportSoon() },
            on(NSApplication.didUnhideNotification) { host in
                host.needsDraw = Set(host.windows.keys)
                host.drawSoon()
                host.reportSoon()
            },
        ]
    }

    private func makeKeyOnActivation() {
        guard let id = keyOnActivation else { return }
        keyOnActivation = nil
        guard let window = windows[id], window.canBecomeKey, window.isVisible, !window.isKeyWindow else { return }
        window.makeKey()
    }

    private func miniaturized(_ id: UInt64) {
        guard let window = windows[id] else { return }
        if minimizing[id] != window.isMiniaturized {
            macMinimized[id] = MacChange(value: window.isMiniaturized, at: .now)
        }
        minimizing[id] = window.isMiniaturized
        if !window.isMiniaturized {
            needsDraw.insert(id)
            drawSoon()
        }
        reportSoon()
    }

    // A move or resize the host did not make, as window tiling's, goes to the guest with the window's frame.
    private func moved(_ id: UInt64) {
        guard let window = windows[id], !(placed[id].map { Self.isClose($0, window.frame) } ?? false) else { return }
        placed[id] = window.frame
        macFrames[id] = MacChange(value: window.frame, at: .now)
        movedByMac.insert(id)
        reportSoon()
    }

    private func reportSoon() {
        guard !reportDue else { return }
        reportDue = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.reportDue = false
                self?.report()
            }
        }
    }

    private func report() {
        guard isRunning else { return }
        let states = windows.values.sorted { $0.id < $1.id }.map { window in
            let frame = movedByMac.contains(window.id) ? window.frame : nil
            return HostWindowState(
                id: window.id, windowNumber: window.windowNumber, isKey: window.isKeyWindow,
                isMain: window.isMainWindow, isMiniaturized: window.isMiniaturized,
                isVisible: window.isVisible && window.occlusionState.contains(.visible),
                frame: frame.map { WireRect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) })
        }
        movedByMac = []
        send(.windows(states))
    }

    // MARK: - Drawing

    private func drawSoon() {
        guard !drawDue, !needsDraw.isEmpty else { return }
        drawDue = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.drawDue = false
                self?.drawNow()
            }
        }
    }

    // A window that is not on screen, or waits for a drawable, draws once it is or has one.
    private func drawNow() {
        guard isRunning else { return }
        let views = needsDraw.compactMap { windows[$0]?.seamlessView }.filter(\.takesFrame)
        for view in renderer.draw(views) {
            needsDraw.remove(view.id)
        }
    }

    static func isClose(_ one: NSRect, _ other: NSRect) -> Bool {
        abs(one.minX - other.minX) <= frameSlack && abs(one.minY - other.minY) <= frameSlack
            && abs(one.width - other.width) <= frameSlack && abs(one.height - other.height) <= frameSlack
    }
}
