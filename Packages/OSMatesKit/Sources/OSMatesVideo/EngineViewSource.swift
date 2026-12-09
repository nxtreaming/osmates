import CoreGraphics
import Foundation
import OSMatesApplication
import OSMatesDomain

// An engine machine's picture for its views: the framebuffer it draws itself, on each new frame id (ADR-0174 point 3).
public actor EngineViewSource: ViewSource {
    public typealias Frames = @Sendable (_ after: FrameID?) async -> (image: CGImage, frame: FrameID)?
    public typealias Display = @Sendable () async -> DisplayState?

    private let frames: Frames
    private let display: Display
    private let interval: Duration
    private let encoder: ViewStream.MakeEncoder
    private let canvas = ViewCanvasBuffer()
    private var hub: ViewHub?
    private var looking: Task<Void, Never>?
    private var lastFrame: FrameID?

    public init(
        frames: @escaping Frames, display: @escaping Display, interval: Duration = .milliseconds(33),
        encoder: @escaping ViewStream.MakeEncoder = ViewStream.hardwareEncoder
    ) {
        self.frames = frames
        self.display = display
        self.interval = interval
        self.encoder = encoder
    }

    public func open(_ view: UUID, write: @escaping @Sendable (ViewMessage) -> Void) async throws -> any ViewPicture {
        let hub = madeHub()
        let stream = await hub.attach(view, write: write)
        if looking == nil {
            looking = Task { [weak self] in await self?.look() }
        }
        return HubPicture(view: view, hub: hub, stream: stream) { [weak self] in await self?.viewEnded() }
    }

    private func madeHub() -> ViewHub {
        if let hub { return hub }
        let made = ViewHub(canvas: canvas, interval: interval, encoder: encoder) {}
        hub = made
        return made
    }

    private func viewEnded() async {
        guard let hub, await hub.isEmpty else { return }
        looking?.cancel()
        looking = nil
    }

    // A look each interval; a frame only when the display's frame changed, a key frame at a new epoch.
    private func look() async {
        while !Task.isCancelled {
            let started = ContinuousClock.now
            if let hub, let next = await frames(lastFrame), let shown = await display() {
                let size = ViewPixels(width: next.image.width, height: next.image.height)
                let whole = ViewPixels(width: shown.width, height: shown.height)
                if size.isWithinBounds, whole.isWithinBounds, canvas.draw(next.image) {
                    let startsAnew = lastFrame.map { $0.epoch != next.frame.epoch } ?? true
                    lastFrame = next.frame
                    await hub.changed(
                        CanvasChange(
                            epoch: next.frame.epoch, display: whole, mode: size, size: size, startsAnew: startsAnew))
                }
            }
            try? await Task.sleep(until: started + interval)
        }
    }
}
