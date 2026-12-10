import CoreGraphics
import Foundation
import OSMatesPresentation
import OSMatesScanout
import OSMatesSeamlessWire

// The guest's cursor shape on the Mac's pointer over the app windows, as over the machine window, since their frames
// leave it out (ADR-0226, ADR-0249 point 11): the host the pointer last moved in gets each new shape, and a host the
// pointer comes to gets the one there is now.
@MainActor
final class AppsOnlyCursor {
    typealias Host = AppsOnlyState.Host

    private let shapes: GuestCursorShapes?
    private var watch: Int?
    private var shape: GuestCursorShape?
    // The serial each host was sent, 0 for none.
    private var sent: [Host: UInt64] = [:]
    private var lastHost: Host?
    var send: (Host, WireCursor?) -> Void = { _, _ in }
    // The guest's pixels a point.
    var pixelsPerPoint: () -> Double = { 1 }

    init(shapes: GuestCursorShapes?) {
        self.shapes = shapes
    }

    func start() {
        guard watch == nil else { return }
        watch = shapes?.watch { [weak self] shape in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.changed(shape) } }
        }
    }

    func stop() {
        watch.map { shapes?.stopWatching($0) }
        watch = nil
        sent = [:]
        lastHost = nil
    }

    func forget(_ host: Host) {
        sent[host] = nil
        if lastHost == host {
            lastHost = nil
        }
    }

    func pointerMoved(in host: Host) {
        lastHost = host
        sendIfNew(to: host)
    }

    private func changed(_ shape: GuestCursorShape?) {
        self.shape = shape
        if let lastHost {
            sendIfNew(to: lastHost)
        }
    }

    private func sendIfNew(to host: Host) {
        let serial = shape?.serial ?? 0
        guard sent[host] != serial else { return }
        sent[host] = serial
        send(host, shape.flatMap { Self.wire($0, pixelsPerPoint: pixelsPerPoint()) })
    }

    // B8G8R8A8 rows from the top, premultiplied, as the wire carries a cursor.
    nonisolated static func wire(_ shape: GuestCursorShape, pixelsPerPoint: Double) -> WireCursor? {
        let image = shape.image
        let (width, height) = (image.width, image.height)
        let sides = 1...WireLimits.cursorSide
        guard sides.contains(width), sides.contains(height), pixelsPerPoint > 0 else { return nil }
        var pixels = Data(count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return WireCursor(
            width: width, height: height, hotX: min(max(shape.hotX, 0), width - 1),
            hotY: min(max(shape.hotY, 0), height - 1), pointsWide: Double(width) / pixelsPerPoint, pixels: pixels)
    }
}
