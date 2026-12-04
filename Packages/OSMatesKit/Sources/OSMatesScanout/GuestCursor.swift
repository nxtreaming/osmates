import AppKit
import CoreGraphics
import OSMatesGPU
import Synchronization

// A cursor's shape as the guest set it, its pixels and its hot spot in the guest's pixels; each new one has the next
// serial (ADR-0226).
public struct GuestCursorShape: @unchecked Sendable, Equatable {
    // A CGImage is immutable, so the shape crosses threads as it is.
    public let image: CGImage
    public let hotX: Int
    public let hotY: Int
    public let serial: UInt64

    public init(image: CGImage, hotX: Int, hotY: Int, serial: UInt64) {
        self.image = image
        self.hotX = hotX
        self.hotY = hotY
        self.serial = serial
    }

    public static func == (lhs: GuestCursorShape, rhs: GuestCursorShape) -> Bool {
        lhs.serial == rhs.serial
    }

    // A renderer's read: B8G8R8A8 rows from the top, premultiplied by their alpha.
    public static func image(of pixels: GPUPixels) -> CGImage? {
        guard pixels.width > 0, pixels.height > 0, pixels.bytes.count >= pixels.bytesPerRow * pixels.height,
            let provider = CGDataProvider(data: pixels.bytes as CFData)
        else { return nil }
        return CGImage(
            width: pixels.width, height: pixels.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: pixels.bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

// The machine's cursor shape, which all its displays share: the latest one the guest set on any port, while some
// port shows one; none while none does, as when the guest hides its cursor or draws its own (ADR-0226).
public final class GuestCursorShapes: Sendable {
    private struct State {
        var serial: UInt64 = 0
        var latest: GuestCursorShape?
        var showing: Set<Int> = []
        var watchers: [Int: @Sendable (GuestCursorShape?) -> Void] = [:]
        var nextWatcher = 0

        var shape: GuestCursorShape? {
            showing.isEmpty ? nil : latest
        }
    }

    private let state = Mutex(State())

    public init() {}

    public var shape: GuestCursorShape? {
        state.withLock { $0.shape }
    }

    // A port's new shape; on the GPU's thread. The same pixels and hot spot again, as a guest sets them when its
    // cursor enters another output, are no new shape.
    public func set(_ image: CGImage, hotX: Int, hotY: Int, on port: Int) {
        change { state in
            state.showing.insert(port)
            if let latest = state.latest, latest.hotX == hotX, latest.hotY == hotY, Self.samePixels(latest.image, image)
            {
                return
            }
            state.serial += 1
            state.latest = GuestCursorShape(image: image, hotX: hotX, hotY: hotY, serial: state.serial)
        }
    }

    private static func samePixels(_ one: CGImage, _ other: CGImage) -> Bool {
        guard one.width == other.width, one.height == other.height, one.bytesPerRow == other.bytesPerRow,
            one.bitmapInfo == other.bitmapInfo, let first = one.dataProvider?.data,
            let second = other.dataProvider?.data
        else { return false }
        return CFEqual(first, second)
    }

    // The port shows no cursor.
    public func hide(on port: Int) {
        change { $0.showing.remove(port) }
    }

    // No port shows one, as after the GPU's reset.
    public func hideAll() {
        change { $0.showing.removeAll() }
    }

    // `handler` gets each change, on the caller's thread, and at once what it is now.
    public func watch(_ handler: @escaping @Sendable (GuestCursorShape?) -> Void) -> Int {
        let (token, shape) = state.withLock { state in
            state.nextWatcher += 1
            state.watchers[state.nextWatcher] = handler
            return (state.nextWatcher, state.shape)
        }
        handler(shape)
        return token
    }

    public func stopWatching(_ token: Int) {
        _ = state.withLock { $0.watchers.removeValue(forKey: token) }
    }

    private func change(_ body: (inout State) -> Void) {
        let (changed, shape, watchers) = state.withLock { state in
            let before = state.shape
            body(&state)
            return (before != state.shape, state.shape, Array(state.watchers.values))
        }
        guard changed else { return }
        for watcher in watchers {
            watcher(shape)
        }
    }
}

// How a display's view shows the guest's cursor (ADR-0226): the Mac's pointer wears the guest's shape over the
// display, and the frames the window presents leave the cursor out while it does, so that the pointer moves with the
// person's hand at once. Capture Pointer hides the Mac's pointer and an agent that drives shows the arrow, and the
// frames draw the cursor in for both, as they do where the guest takes no pointer through the display and while the
// Mac's pointer is elsewhere. With no shape, as when the guest draws its own cursor, the Mac's pointer hides.
public enum GuestCursor {
    public enum MacPointer: Equatable {
        case guest(GuestCursorShape)
        case arrow
        case hidden
    }

    public struct Look: Equatable {
        public var pointer: MacPointer
        public var drawsCursorIn: Bool

        public init(pointer: MacPointer, drawsCursorIn: Bool) {
            self.pointer = pointer
            self.drawsCursorIn = drawsCursorIn
        }
    }

    // `pointerInside`: the Mac's pointer is over the display's picture in the active app.
    public static func look(
        shape: GuestCursorShape?, takesPointer: Bool, agentDrives: Bool, holdsPointer: Bool, pointerInside: Bool
    ) -> Look {
        if holdsPointer {
            return Look(pointer: .hidden, drawsCursorIn: true)
        }
        if agentDrives || !takesPointer {
            return Look(pointer: .arrow, drawsCursorIn: true)
        }
        guard let shape else { return Look(pointer: .hidden, drawsCursorIn: true) }
        return Look(pointer: .guest(shape), drawsCursorIn: !pointerInside)
    }

    // The shape's size and hot spot in points of a view that shows `pixelsPerPoint` of the guest's pixels a point, so
    // that the pointer is the size of the guest's own cursor in the picture; the hot spot from the top left, as
    // NSCursor counts it.
    public static func points(of shape: GuestCursorShape, pixelsPerPoint: Double) -> (size: CGSize, hotSpot: CGPoint) {
        let ratio = pixelsPerPoint > 0 ? pixelsPerPoint : 1
        let size = CGSize(width: Double(shape.image.width) / ratio, height: Double(shape.image.height) / ratio)
        let hotX = min(max(Double(shape.hotX), 0), Double(max(shape.image.width - 1, 0))) / ratio
        let hotY = min(max(Double(shape.hotY), 0), Double(max(shape.image.height - 1, 0))) / ratio
        return (size, CGPoint(x: hotX, y: hotY))
    }

    @MainActor
    public static func cursor(of shape: GuestCursorShape, pixelsPerPoint: Double) -> NSCursor {
        let (size, hotSpot) = points(of: shape, pixelsPerPoint: pixelsPerPoint)
        return NSCursor(image: NSImage(cgImage: shape.image, size: size), hotSpot: hotSpot)
    }
}
