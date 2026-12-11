import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import Metal
import OSMatesDomain
import OSMatesScanout
import os

// A display's frames as IOSurfaces another process can read, for the app windows of the apps-only view (ADR-0249
// point 7). Each reader answers for each frame it was handed; a surface is filled again only once every reader let
// its frame go.
@MainActor
public protocol DisplaySurfaces: AnyObject {
    // Begins filling surfaces; `frame` comes for each new frame the display shows, and for the one it shows now.
    func start(_ frame: @escaping @MainActor (DisplaySurfaceFrame) -> Void)
    func stop()
    func release(_ frame: DisplaySurfaceFrame, reader: Int)
    func addReader() -> Int
    func removeReader(_ reader: Int)
    // The frame the display shows now, filled again though nothing changed, for a reader that missed it.
    func fillAgain()
    // Called, later on the main actor, when a new frame finds every surface held.
    var everySurfaceHeld: (@MainActor () -> Void)? { get set }
}

public struct DisplaySurfaceFrame: Sendable {
    public let surface: IOSurface
    // Which of the surfaces it is; a slot's surface is replaced when the display's size changes.
    public let slot: Int
    public let number: UInt64
    public let width: Int
    public let height: Int

    public init(surface: IOSurface, slot: Int, number: UInt64, width: Int, height: Int) {
        self.surface = surface
        self.slot = slot
        self.number = number
        self.width = width
        self.height = height
    }
}

// Three surfaces at the display's size, made again when it changes. Readers hold the frame each was last handed
// until they release it; a reader that comes later holds nothing.
struct SurfaceRing {
    static let count = 3

    struct Slot {
        let surface: IOSurface
        var number: UInt64 = 0
        var holders: Set<Int> = []
        // The surface as a texture of the GPU that presents into it.
        var texture: (device: ObjectIdentifier, texture: any MTLTexture)?
    }

    private(set) var slots: [Slot] = []
    private(set) var width = 0
    private(set) var height = 0
    private(set) var readers: Set<Int> = []
    private var nextReader = 0
    private var last = SurfaceRing.count - 1
    // The slot the GPU draws into now, which nothing else takes.
    var filling: Int?

    // The next slot nobody holds after the last filled, at this size; nil while every one is held or the surfaces
    // cannot be made.
    mutating func free(width: Int, height: Int) -> Int? {
        if slots.isEmpty || width != self.width || height != self.height {
            guard filling == nil else { return nil }
            let surfaces = (0..<Self.count).compactMap { _ in Self.surface(width: width, height: height) }
            guard surfaces.count == Self.count else { return nil }
            slots = surfaces.map { Slot(surface: $0) }
            (self.width, self.height) = (width, height)
            last = Self.count - 1
        }
        for step in 1...Self.count {
            let slot = (last + step) % Self.count
            if slots[slot].holders.isEmpty && filling != slot { return slot }
        }
        return nil
    }

    // Every reader holds the slot's new frame.
    mutating func filled(_ slot: Int, number: UInt64) {
        slots[slot].number = number
        slots[slot].holders = readers
        last = slot
    }

    // Whether the slot is free now; a release of a frame the slot no longer holds changes nothing.
    @discardableResult
    mutating func release(slot: Int, number: UInt64, surface: IOSurface, reader: Int) -> Bool {
        guard slots.indices.contains(slot), slots[slot].number == number, slots[slot].surface === surface else {
            return false
        }
        slots[slot].holders.remove(reader)
        return slots[slot].holders.isEmpty
    }

    mutating func keep(_ texture: any MTLTexture, of device: ObjectIdentifier, in slot: Int) {
        slots[slot].texture = (device, texture)
    }

    mutating func addReader() -> Int {
        nextReader += 1
        readers.insert(nextReader)
        return nextReader
    }

    mutating func removeReader(_ reader: Int) {
        readers.remove(reader)
        for slot in slots.indices {
            slots[slot].holders.remove(reader)
        }
    }

    static func surface(width: Int, height: Int) -> IOSurface? {
        guard width > 0, height > 0 else { return nil }
        let row = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4)
        return IOSurface(properties: [
            .width: width, .height: height, .bytesPerElement: 4, .bytesPerRow: row, .allocSize: row * height,
            .pixelFormat: kCVPixelFormatType_32BGRA,
        ])
    }
}

// Fills the next free surface on each new frame the display wakes it for, never on a timer: the 2D GPU's or the
// ramfb's image is drawn in, and an accelerated GPU's scanout is presented into a texture made on the surface, both
// without the guest's cursor, which the Mac's pointer wears (ADR-0226).
@MainActor
final class FrameSurfaces: DisplaySurfaces {
    private let display: MachineDisplay
    private var ring = SurfaceRing()
    private var handler: (@MainActor (DisplaySurfaceFrame) -> Void)?
    private var watcher: Int?
    private var lastFrame: FrameID?
    private var number: UInt64 = 0
    // A frame came while every surface was held or the GPU was drawing.
    private var isWaiting = false
    private var fillingSince: ContinuousClock.Instant?
    private var sharedEvent: (device: ObjectIdentifier, event: any MTLSharedEvent)?
    var everySurfaceHeld: (@MainActor () -> Void)?
    private let listener = MTLSharedEventListener(
        dispatchQueue: DispatchQueue(label: "com.osmates.surfaces", qos: .userInteractive))

    // A present the GPU has not finished in this long is given up.
    static let staleAfter = Duration.seconds(1)
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    init(display: MachineDisplay) {
        self.display = display
    }

    func start(_ frame: @escaping @MainActor (DisplaySurfaceFrame) -> Void) {
        handler = frame
        if watcher == nil {
            watcher = display.addWatcher { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.fill() } }
            }
        }
        lastFrame = nil
        fill()
    }

    func stop() {
        watcher.map(display.removeWatcher)
        watcher = nil
        handler = nil
        isWaiting = false
    }

    func release(_ frame: DisplaySurfaceFrame, reader: Int) {
        let freed = ring.release(slot: frame.slot, number: frame.number, surface: frame.surface, reader: reader)
        if freed && isWaiting {
            fill()
        }
    }

    func addReader() -> Int {
        ring.addReader()
    }

    func removeReader(_ reader: Int) {
        ring.removeReader(reader)
        if isWaiting {
            fill()
        }
    }

    func fillAgain() {
        lastFrame = nil
        fill()
    }

    func fill() {
        guard handler != nil else { return }
        if let watcher {
            _ = display.takeWake(of: watcher)
        }
        if ring.filling != nil, let since = fillingSince, ContinuousClock.now - since >= Self.staleAfter {
            Self.logger.error("The GPU did not finish a frame for the app windows within a second")
            ring.filling = nil
            lastFrame = nil
        }
        guard ring.filling == nil else {
            isWaiting = true
            return
        }
        isWaiting = false
        let frame = display.frameWithoutCursor
        guard frame != lastFrame else { return }
        switch display.windowSource {
        case .image:
            copy(frame)
        case .scanout(let source, let isLive):
            // While the driver replaces the scanout, the last frame stays.
            if isLive {
                present(source, frame)
            }
        }
    }

    private func copy(_ frame: FrameID) {
        guard let image = display.image(cursor: false) else { return }
        guard let slot = ring.free(width: image.width, height: image.height) else {
            return waitForASurface()
        }
        guard Self.copy(image, into: ring.slots[slot].surface) else { return }
        lastFrame = frame
        number += 1
        hand(slot, number: number)
    }

    private func present(_ source: any ScanoutSource, _ frame: FrameID) {
        guard let size = display.size, let device = source.metalDevice else { return }
        guard let slot = ring.free(width: size.width, height: size.height) else {
            return waitForASurface()
        }
        let surface = ring.slots[slot].surface
        guard let texture = texture(of: slot, on: device), let event = event(on: device) else { return }
        number += 1
        let value = number
        ring.filling = slot
        fillingSince = .now
        lastFrame = frame
        let target = PresentTarget(event: event, listener: listener)
        source.present(into: texture, signal: event, value: value, cursor: false) { [weak self] drew in
            guard drew else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.presented(slot, number: value, surface: surface, drew: false) }
                }
                return
            }
            target.event.notify(target.listener, atValue: value) { _, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.presented(slot, number: value, surface: surface, drew: true) }
                }
            }
        }
    }

    private func presented(_ slot: Int, number: UInt64, surface: IOSurface, drew: Bool) {
        // A present given up on may still finish.
        guard ring.filling == slot, number == self.number else { return }
        ring.filling = nil
        fillingSince = nil
        if drew, ring.slots.indices.contains(slot), ring.slots[slot].surface === surface {
            hand(slot, number: number)
        } else {
            lastFrame = nil
        }
        if isWaiting {
            fill()
        }
    }

    // A release fills a surface later; meanwhile whoever keeps the readers drops one that hung.
    private func waitForASurface() {
        isWaiting = true
        Task { [weak self] in self?.everySurfaceHeld?() }
    }

    // A present that ends after the stop goes to no reader, so none holds its surface.
    private func hand(_ slot: Int, number: UInt64) {
        guard let handler else { return }
        ring.filled(slot, number: number)
        let frame = DisplaySurfaceFrame(
            surface: ring.slots[slot].surface, slot: slot, number: number, width: ring.width, height: ring.height)
        handler(frame)
    }

    private func texture(of slot: Int, on device: any MTLDevice) -> (any MTLTexture)? {
        let id = ObjectIdentifier(device)
        if let made = ring.slots[slot].texture, made.device == id {
            return made.texture
        }
        let surface = ring.slots[slot].surface
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: surface.width, height: surface.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else {
            Self.logger.error("The GPU made no texture of a surface for the app windows")
            return nil
        }
        ring.keep(texture, of: id, in: slot)
        return texture
    }

    private func event(on device: any MTLDevice) -> (any MTLSharedEvent)? {
        let id = ObjectIdentifier(device)
        if let sharedEvent, sharedEvent.device == id {
            return sharedEvent.event
        }
        guard let made = device.makeSharedEvent() else { return nil }
        sharedEvent = (id, made)
        return made
    }

    // The image's pixels in the surface's BGRA, opaque; false when the sizes differ.
    nonisolated static func copy(_ image: CGImage, into surface: IOSurface) -> Bool {
        guard image.width == surface.width, image.height == surface.height else { return false }
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        guard
            let context = CGContext(
                data: surface.baseAddress, width: surface.width, height: surface.height, bitsPerComponent: 8,
                bytesPerRow: surface.bytesPerRow,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return false }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return true
    }
}

// An event and its listener on their way to the GPU's thread.
private struct PresentTarget: @unchecked Sendable {
    let event: any MTLSharedEvent
    let listener: MTLSharedEventListener
}
