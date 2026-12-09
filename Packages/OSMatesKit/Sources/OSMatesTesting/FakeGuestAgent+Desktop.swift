import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A Windows guest's desktop as its agent lists it: windows and apps a test sets, which the host's arrangements and
// actions change as Windows would, and waits that end on a change (ADR-0249 point 5). Without a list the agent answers
// -32007, as one outside Windows does.
public final class FakeGuestDesktop: Sendable {
    public typealias Window = GuestWindowList.Window
    public typealias Frame = GuestWindowList.Frame

    private struct State {
        var windows: GuestWindowList?
        var apps: GuestAppList?
        var icons: [String: GuestAppIcon] = [:]
        // What every request answers with, such as a locked screen.
        var failure: ServiceError?
        var refusesFocus = false
        var watches: [UInt64?] = []
        var appListings: [String?] = []
        var arrangements: [[UInt64]] = []
        var actions: [(window: UInt64, action: GuestWindowAction)] = []
        var opened: [String] = []
        var iconReads: [String] = []
        var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
        var lastWaiter = 0
        // Counts changes, so a wait that begins after one does not miss it.
        var changes: UInt64 = 0
    }

    private let state = Mutex(State())

    public init() {}

    public var windows: GuestWindowList? {
        get { state.withLock { $0.windows } }
        set { alter { $0.windows = newValue } }
    }

    public var apps: GuestAppList? {
        get { state.withLock { $0.apps } }
        set { alter { $0.apps = newValue } }
    }

    public var icons: [String: GuestAppIcon] {
        get { state.withLock { $0.icons } }
        set { state.withLock { $0.icons = newValue } }
    }

    public var failure: ServiceError? {
        get { state.withLock { $0.failure } }
        set { alter { $0.failure = newValue } }
    }

    // Windows keeps the foreground from a process that may not take it.
    public var refusesFocus: Bool {
        get { state.withLock { $0.refusesFocus } }
        set { state.withLock { $0.refusesFocus = newValue } }
    }

    // Each watch's `after`, each list's `after`, each arrangement, action, open and icon read, in order.
    public var watches: [UInt64?] { state.withLock { $0.watches } }
    public var appListings: [String?] { state.withLock { $0.appListings } }
    public var arrangements: [[UInt64]] { state.withLock { $0.arrangements } }
    public var actions: [(window: UInt64, action: GuestWindowAction)] { state.withLock { $0.actions } }
    public var opened: [String] { state.withLock { $0.opened } }
    public var iconReads: [String] { state.withLock { $0.iconReads } }

    // Changes the windows as the guest would on its own, under the next generation.
    public func update(_ change: (inout GuestWindowList) -> Void) {
        alter { state in
            guard var list = state.windows else { return }
            change(&list)
            list.generation += 1
            state.windows = list
        }
    }

    // MARK: - What the agent answers

    func watch(after generation: UInt64?, waiting wait: Duration) async throws -> GuestWindowList {
        state.withLock { $0.watches.append(generation) }
        return try await parked(until: .now + min(wait, .seconds(10))) { state throws(ServiceError) in
            guard let list = state.windows else { throw Self.unavailable }
            guard list.generation == generation else { return list }
            return nil
        } timedOut: { state throws(ServiceError) in
            guard var list = state.windows else { throw Self.unavailable }
            list.woke = .time
            return list
        }
    }

    func listApps(after digest: String?, waiting wait: Duration) async throws -> GuestAppList {
        state.withLock { $0.appListings.append(digest) }
        return try await parked(until: .now + min(wait, .seconds(10))) { state throws(ServiceError) in
            guard let apps = state.apps else { throw Self.unavailable }
            return apps.digest == digest ? nil : apps
        } timedOut: { state throws(ServiceError) in
            guard let apps = state.apps else { throw Self.unavailable }
            return apps
        }
    }

    // Listed windows go front to back on the places they had among themselves, as SetWindowPos after one another
    // leaves them, and the generation moves once.
    func arrange(_ order: [UInt64]) throws -> UInt64 {
        try change { state throws(ServiceError) -> UInt64 in
            state.arrangements.append(order)
            guard var list = try Self.list(state) else { throw Self.unavailable }
            let listed = order.filter { handle in list.windows.contains { $0.handle == handle && !$0.elevated } }
            let places = list.windows.filter { listed.contains($0.handle) }.map(\.z).sorted()
            for (handle, z) in zip(listed, places) {
                if let index = list.windows.firstIndex(where: { $0.handle == handle }) {
                    list.windows[index].z = z
                }
            }
            list.windows.sort { $0.z < $1.z }
            list.generation += 1
            state.windows = list
            return list.generation
        }
    }

    func act(on handle: UInt64, _ action: GuestWindowAction) throws -> GuestWindowActResult {
        try change { state throws(ServiceError) -> GuestWindowActResult in
            state.actions.append((handle, action))
            guard var list = try Self.list(state) else { throw Self.unavailable }
            guard let index = list.windows.firstIndex(where: { $0.handle == handle }), !list.windows[index].elevated
            else { return GuestWindowActResult(done: false, foreground: list.foreground) }
            switch action {
            case .focus:
                guard !state.refusesFocus else { return GuestWindowActResult(done: false, foreground: list.foreground) }
                list.foreground = handle
            case .place(let outer):
                let borders = SeamlessPolicy.borders(list.windows[index])
                list.windows[index].outer = outer
                list.windows[index].frame = Frame(
                    left: outer.left + borders.left, top: outer.top + borders.top, right: outer.right - borders.right,
                    bottom: outer.bottom - borders.bottom)
            case .minimize: list.windows[index].state = .minimized
            case .restore: list.windows[index].state = .normal
            case .maximize: list.windows[index].state = .maximized
            case .close: list.windows.remove(at: index)
            }
            list.generation += 1
            state.windows = list
            return GuestWindowActResult(done: true, foreground: list.foreground)
        }
    }

    func icon(of id: String) throws -> GuestAppIcon {
        try state.withLock { state throws(ServiceError) -> GuestAppIcon in
            state.iconReads.append(id)
            if let failure = state.failure { throw failure }
            guard let icon = state.icons[id] else { throw .guestRequestFailed("no app \(id) in the apps folder") }
            return icon
        }
    }

    func open(_ id: String) throws {
        try state.withLock { state throws(ServiceError) in
            state.opened.append(id)
            if let failure = state.failure { throw failure }
            guard state.apps?.apps.contains(where: { $0.id == id }) == true else {
                throw .guestRequestFailed("no app \(id) in the apps folder")
            }
        }
    }

    private static let unavailable = ServiceError.guestFeatureUnavailable("windows/watch is not available here.")

    private static func list(_ state: State) throws(ServiceError) -> GuestWindowList? {
        if let failure = state.failure { throw failure }
        return state.windows
    }

    // MARK: - Parked requests

    // Answers with `ready` once it gives a value, or with `timedOut` at the deadline; a failure the test sets ends it.
    private func parked<Value: Sendable>(
        until deadline: ContinuousClock.Instant, ready: (State) throws(ServiceError) -> Value?,
        timedOut: (State) throws(ServiceError) -> Value
    ) async throws -> Value {
        while true {
            let (answer, seen) = try state.withLock { state throws(ServiceError) -> (Value?, UInt64) in
                if let failure = state.failure { throw failure }
                if let value = try ready(state) { return (value, state.changes) }
                guard ContinuousClock.now >= deadline else { return (nil, state.changes) }
                return (try timedOut(state), state.changes)
            }
            if let answer { return answer }
            try Task.checkCancellation()
            await change(after: seen, until: deadline)
        }
    }

    private func change(after seen: UInt64, until deadline: ContinuousClock.Instant) async {
        let waiter = state.withLock { state in
            state.lastWaiter += 1
            return state.lastWaiter
        }
        let timer = Task { [weak self] in
            try? await Task.sleep(until: deadline)
            self?.wake(waiter)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let isCancelled = Task.isCancelled
                let waits = state.withLock { state in
                    guard !isCancelled, state.changes == seen, ContinuousClock.now < deadline else { return false }
                    state.waiters[waiter] = continuation
                    return true
                }
                if !waits { continuation.resume() }
            }
        } onCancel: {
            wake(waiter)
        }
        timer.cancel()
    }

    private func wake(_ waiter: Int) {
        state.withLock { $0.waiters.removeValue(forKey: waiter) }?.resume()
    }

    private func change<Value: Sendable>(_ body: (inout State) throws(ServiceError) -> Value) throws(ServiceError)
        -> Value
    {
        let (value, waiters) = try state.withLock { state throws(ServiceError) in
            let value = try body(&state)
            state.changes += 1
            let waiters = Array(state.waiters.values)
            state.waiters = [:]
            return (value, waiters)
        }
        for waiter in waiters { waiter.resume() }
        return value
    }

    private func alter(_ body: (inout State) -> Void) {
        let waiters = state.withLock { state in
            body(&state)
            state.changes += 1
            let waiters = Array(state.waiters.values)
            state.waiters = [:]
            return waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    // MARK: - Lists for tests

    // A window as Windows 11 lists one at 200 %: 7 pixels of resize border at the sides and the bottom.
    public static func window(
        _ handle: UInt64, z: Int, process: UInt32 = 4120,
        frame: Frame = Frame(left: 200, top: 100, right: 1400, bottom: 900), title: String = "Untitled - Notepad",
        kind: GuestWindowList.Kind = .main, ownedBy: UInt64 = 0,
        state: GuestWindowList.State = .normal, topmost: Bool = false, activates: Bool = true,
        elevated: Bool = false, app: String = "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"
    ) -> Window {
        Window(
            handle: handle, process: process, image: "Notepad.exe", app: app, title: title, titleCut: false,
            frame: frame,
            outer: Frame(left: frame.left - 7, top: frame.top, right: frame.right + 7, bottom: frame.bottom + 7),
            z: z, dpi: 192, state: state, ownedBy: ownedBy, kind: kind, topmost: topmost, activates: activates,
            enabled: true, corners: kind == .menu || kind == .tip ? .small : .round, elevated: elevated)
    }

    // A 2944 x 1920 display at 200 % with the taskbar along its bottom.
    public static func list(_ windows: [Window], generation: UInt64 = 1, foreground: UInt64? = nil) -> GuestWindowList {
        GuestWindowList(
            generation: generation, woke: .now,
            display: GuestWindowList.Display(x: 0, y: 0, width: 2944, height: 1920, dpi: 192),
            workArea: Frame(left: 0, top: 0, right: 2944, bottom: 1824),
            foreground: foreground ?? windows.min { $0.z < $1.z }?.handle ?? 0, windows: windows)
    }

    // An icon of one colour, premultiplied BGRA, with its hash.
    public static func icon(blue: UInt8 = 0x40, green: UInt8 = 0x80, red: UInt8 = 0xC0) -> GuestAppIcon {
        let side = GuestAppIcon.side
        var pixels = Data(count: side * side * 4)
        let pattern = [blue, green, red, 0xFF]
        pixels.withUnsafeMutableBytes { buffer in
            pattern.withUnsafeBytes { pattern in
                guard let base = buffer.baseAddress, let pattern = pattern.baseAddress else { return }
                memset_pattern4(base, pattern, buffer.count)
            }
        }
        return GuestAppIcon(width: side, height: side, hash: SHA256.hash(data: pixels).hexText, pixels: pixels)
    }

    // A list of apps whose digest is the hash of their ids, names and icons.
    public static func apps(_ apps: [GuestApp]) -> GuestAppList {
        let text = apps.map { "\($0.id)\u{0}\($0.name)\u{0}\($0.icon)" }.joined(separator: "\u{1}")
        return GuestAppList(digest: SHA256.hash(data: Data(text.utf8)).hexText, apps: apps)
    }
}

extension FakeGuestAgent {
    public func watchWindows(after generation: UInt64?, waiting wait: Duration) async throws -> GuestWindowList {
        try await answer("windows/watch")
        return try await desktop.watch(after: generation, waiting: wait)
    }

    public func arrangeWindows(_ order: [UInt64]) async throws -> UInt64 {
        try await answer("windows/arrange")
        return try desktop.arrange(order)
    }

    public func act(on window: UInt64, _ action: GuestWindowAction) async throws -> GuestWindowActResult {
        try await answer("windows/act")
        return try desktop.act(on: window, action)
    }

    public func listApps(after digest: String?, waiting wait: Duration) async throws -> GuestAppList {
        try await answer("apps/list")
        return try await desktop.listApps(after: digest, waiting: wait)
    }

    public func icon(ofApp id: String) async throws -> GuestAppIcon {
        try await answer("apps/icon")
        return try desktop.icon(of: id)
    }

    public func openApp(_ id: String) async throws {
        try await answer("apps/open")
        try desktop.open(id)
    }
}
