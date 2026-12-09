import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// A Virtualization.framework machine's picture for its views, from the guest's own capture, paced by the views'
// reservations and restarted by token after each resize span (ADR-0174 points 4 and 8).
public actor GuestScreenSource: ViewSource {
    public struct Timing: Sendable {
        public var reconnect: Duration
        public var retry: Duration
        public var linger: Duration
        public var fullFrame: Duration
        // How often the display's state is read for its spans while views are open.
        public var display: Duration

        public init(
            reconnect: Duration = .seconds(1), retry: Duration = .seconds(2), linger: Duration = .seconds(5),
            fullFrame: Duration = .seconds(3), display: Duration = .milliseconds(50)
        ) {
            self.reconnect = reconnect
            self.retry = retry
            self.linger = linger
            self.fullFrame = fullFrame
            self.display = display
        }
    }

    // A new capture connection, said hello to and opened; throws `CaptureOpenFailure.agentTooOld` for an agent without
    // the method.
    public typealias Open = @Sendable () async throws -> any CaptureChannel
    public typealias Display = @Sendable () async -> DisplayState?

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote-view")

    private let openChannel: Open
    private let display: Display
    private let interval: Duration
    private let encoder: ViewStream.MakeEncoder
    private let timing: Timing
    private let canvas = ViewCanvasBuffer()
    private var hub: ViewHub?
    private var capture: (any CaptureChannel)?
    private var reading: Task<Void, Never>?
    private var connecting: Task<Void, Never>?
    private var watching: Task<Void, Never>?
    private var lingering: Task<Void, Never>?
    private var lastClose: ContinuousClock.Instant?
    private var format: CaptureFormat?
    // A full frame since the last format, without which no view encodes.
    private var canvasReady = false
    private var rects: [CaptureRect] = []
    private var shown: DisplayState?
    private var inSpan = false
    // The full frame a span's end asked for, and when.
    private var awaiting: (token: UInt64, since: ContinuousClock.Instant)?
    private var isHeld = false
    // Credits given and not yet back as a frame this source took, whether they are out or their frame waits in the
    // connection: each needs a reservation once its frame comes.
    private var committed = 0

    public init(
        open: @escaping Open, display: @escaping Display, interval: Duration = .milliseconds(33),
        timing: Timing = Timing(), encoder: @escaping ViewStream.MakeEncoder = ViewStream.hardwareEncoder
    ) {
        openChannel = open
        self.display = display
        self.interval = interval
        self.timing = timing
        self.encoder = encoder
    }

    public func open(_ view: UUID, write: @escaping @Sendable (ViewMessage) -> Void) async throws -> any ViewPicture {
        let hub = madeHub()
        lingering?.cancel()
        lingering = nil
        if shown == nil {
            shown = await display()
        }
        if capture == nil, format == nil {
            await hub.hold(.agentNotUp)
        }
        let stream = await hub.attach(view, write: write)
        startWatching()
        connectIfNeeded()
        return HubPicture(view: view, hub: hub, stream: stream) { [weak self] in await self?.viewEnded() }
    }

    private func madeHub() -> ViewHub {
        if let hub { return hub }
        let made = ViewHub(canvas: canvas, interval: interval, encoder: encoder) { [weak self] in
            Task { await self?.topUp() }
        }
        hub = made
        return made
    }

    // MARK: - The connection

    private func connectIfNeeded() {
        guard capture == nil, connecting == nil else { return }
        let wait = lastClose.map { max(.zero, timing.reconnect - (ContinuousClock.now - $0)) } ?? .zero
        connecting = Task { [weak self] in
            if wait > .zero {
                try? await Task.sleep(for: wait)
            }
            await self?.connectNow()
        }
    }

    private func connectNow() async {
        defer { connecting = nil }
        guard let hub, !(await hub.isEmpty) else { return }
        do {
            let opened = try await openChannel()
            guard !(await hub.isEmpty) else {
                opened.close()
                return
            }
            capture = opened
            format = nil
            canvasReady = false
            rects = []
            awaiting = nil
            isHeld = false
            committed = 0
            reading = Task { [weak self] in
                do {
                    for try await event in opened.events {
                        await self?.take(event)
                    }
                    await self?.closed(nil)
                } catch {
                    await self?.closed(error)
                }
            }
            await topUp()
        } catch CaptureOpenFailure.agentTooOld {
            await hub.hold(.agentTooOld)
            retryLater()
        } catch {
            Self.logger.notice("No capture connection yet: \(String(describing: error), privacy: .public)")
            if format == nil {
                await hub.hold(.agentNotUp)
            }
            retryLater()
        }
    }

    private func retryLater() {
        lastClose = .now
        let retry = timing.retry
        connecting = Task { [weak self] in
            try? await Task.sleep(for: retry)
            await self?.retried()
        }
    }

    private func retried() async {
        connecting = nil
        guard let hub, !(await hub.isEmpty) else { return }
        connectIfNeeded()
    }

    private func closed(_ error: (any Error)?) async {
        if let error {
            Self.logger.notice("The capture connection closed: \(String(describing: error), privacy: .public)")
        }
        capture = nil
        reading = nil
        lastClose = .now
        awaiting = nil
        guard let hub, !(await hub.isEmpty) else { return }
        // The views keep the last frame under why, until the next connection's format and full frame.
        await hub.hold(.captureFailed)
        connectIfNeeded()
    }

    private func closeConnection() {
        capture?.close()
        capture = nil
        reading?.cancel()
        reading = nil
        lastClose = .now
    }

    // The last view's end closes the connection 5 seconds after, unless another opens meanwhile.
    private func viewEnded() async {
        guard let hub, await hub.isEmpty else { return }
        let linger = timing.linger
        lingering?.cancel()
        lingering = Task { [weak self] in
            try? await Task.sleep(for: linger)
            guard !Task.isCancelled else { return }
            await self?.lingered()
        }
    }

    private func lingered() async {
        lingering = nil
        guard let hub, await hub.isEmpty else { return }
        closeConnection()
        connecting?.cancel()
        connecting = nil
        watching?.cancel()
        watching = nil
    }

    // MARK: - Capture messages

    private func take(_ event: CaptureEvent) async {
        guard let hub else { return }
        switch event {
        case .format(let format):
            self.format = format
            canvasReady = false
            rects = []
            canvas.reset(to: format.size, format: format.pixelFormat)
        case .held(let reason):
            isHeld = true
            rects = []
            await hub.hold(reason)
        case .rect(let rect):
            rects.append(rect)
        case .frame(let end):
            isHeld = false
            committed = max(0, committed - 1)
            let taken = rects
            rects = []
            await frameEnded(end, rects: taken, hub: hub)
        }
        await topUp()
    }

    private func frameEnded(_ end: CaptureFrameEnd, rects: [CaptureRect], hub: ViewHub) async {
        guard let format else { return }
        // Frames during a span, and those read before the guest read a span's full request, are dropped.
        if inSpan { return }
        if let awaiting {
            guard end.isFull, end.token >= awaiting.token else { return }
            self.awaiting = nil
        }
        canvas.apply(rects, format: format.pixelFormat)
        let startsAnew = !canvasReady || end.isFull
        if end.isFull {
            canvasReady = true
        }
        guard canvasReady, let shown, let display = Self.pixels(of: shown) else { return }
        await hub.changed(
            CanvasChange(
                epoch: shown.frame.epoch, display: display, mode: format.mode, size: format.size,
                startsAnew: startsAnew))
    }

    // Credits only while a view can take a frame, counting those whose frame is on its way, and the span's own credit
    // whatever the reservations.
    private func topUp() async {
        guard let capture, let hub else { return }
        let free = await hub.freeReservations()
        guard self.capture === capture else { return }
        let wanted = min(awaiting != nil ? max(free, 1) : free, CaptureLimits.maximumCredits)
        let more = min(wanted - committed, CaptureLimits.maximumCredits - capture.credits)
        guard more > 0 else { return }
        do {
            try capture.give(more)
            committed += more
        } catch {
            Self.logger.error("A credit wasn't given: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - The display's spans

    private func startWatching() {
        guard watching == nil else { return }
        let every = timing.display
        watching = Task { [weak self] in
            while !Task.isCancelled {
                await self?.readDisplay()
                try? await Task.sleep(for: every)
            }
        }
    }

    // A span is the display between two sizes; at its end, with a new epoch or without one, the canvas waits for a
    // full frame of the token asked for then.
    private func readDisplay() async {
        guard let state = await display() else { return }
        let before = shown
        shown = state
        if state.isResizing {
            inSpan = true
            rects = []
            return
        }
        let epochChanged = before.map { $0.frame.epoch != state.frame.epoch } ?? false
        if inSpan || epochChanged {
            inSpan = false
            await askFull()
        }
        if let awaiting, !isHeld, ContinuousClock.now - awaiting.since > timing.fullFrame {
            Self.logger.notice("The guest sent no full frame within 3 seconds of a span's end; reconnecting")
            self.awaiting = nil
            closeConnection()
            connectIfNeeded()
        }
    }

    private func askFull() async {
        guard let capture else { return }
        awaiting = (capture.askFull(), .now)
        await topUp()
    }

    private static func pixels(of state: DisplayState) -> ViewPixels? {
        let pixels = ViewPixels(width: state.width, height: state.height)
        return pixels.isWithinBounds ? pixels : nil
    }
}
