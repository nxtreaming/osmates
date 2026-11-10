import Foundation
import OSMatesDomain
import OSMatesTesting

@testable import OSMatesGuestAgent

// A guest's capture connection as the worker reads it, after two credits and a full request: every rect the stream
// takes lies in its format with its exact bytes, no frame passes the rect cap, and each message writes back as itself
// (ADR-0103, ADR-0174).
enum CaptureFramesFuzz {
    static let target = FuzzTarget(
        name: "capture-frames", maximumSize: 1 << 16,
        words: [0, 1, 2, 64, 8192, 8193, UInt64(CaptureMessage.maximumPayload), 0x4247_5241, 0x3432_3076],
        tokens: [[0x01, 0, 0, 0, 13], [0x02], [0x03, 0, 0, 0, 17], [0x04, 0, 0, 0, 1], [0x42, 0x47, 0x52, 0x41]],
        seeds: seeds
    ) { bytes in
        var reader = CaptureMessageReader()
        reader.append(Data(bytes))
        var stream = CaptureStream(formats: [.bgra, .yuv420v], maximumPixels: 5_184_000)
        _ = stream.give(2)
        _ = stream.askFull()
        var rects = 0
        while true {
            let message: CaptureMessage?
            do {
                message = try reader.next()
            } catch {
                return
            }
            guard let message else { return }
            guard (try? decoded(message.encoded)) == message else {
                fatalError("capture-frames: a message that does not write back as itself")
            }
            let event: CaptureEvent
            do {
                event = try stream.take(message)
            } catch {
                return
            }
            switch event {
            case .format(let format):
                guard format.size.isWithinBounds, format.size.count <= CaptureMessage.maximumPixels else {
                    fatalError("capture-frames: a format past the bounds")
                }
            case .rect(let rect):
                guard let format = stream.format, rect.x + rect.width <= format.size.width,
                    rect.y + rect.height <= format.size.height,
                    rect.pixels.count == format.pixelFormat.bytes(width: rect.width, height: rect.height)
                else { fatalError("capture-frames: a rect outside its format or of other bytes") }
                rects += 1
                guard rects <= CaptureMessage.maximumRects else { fatalError("capture-frames: past the rect cap") }
            case .frame:
                rects = 0
                _ = stream.give(1)
            case .held:
                break
            }
        }
    }

    static func decoded(_ data: Data) throws -> CaptureMessage? {
        var reader = CaptureMessageReader()
        reader.append(data)
        return try reader.next()
    }

    static func format(_ width: Int, _ height: Int, mode: (Int, Int)? = nil, _ pixels: CapturePixelFormat = .bgra)
        -> CaptureMessage
    {
        let mode = mode.map { ViewPixels(width: $0.0, height: $0.1) } ?? ViewPixels(width: width, height: height)
        return .format(
            CaptureFormat(
                size: ViewPixels(width: width, height: height), mode: mode, pixelFormat: pixels,
                source: pixels == .bgra ? .x11 : .macos))
    }

    static func rect(_ x: Int, _ y: Int, _ width: Int, _ height: Int, _ pixels: CapturePixelFormat = .bgra)
        -> CaptureMessage
    {
        .rect(
            CaptureRect(
                x: x, y: y, width: width, height: height,
                pixels: Data(repeating: 0x5A, count: pixels.bytes(width: width, height: height))))
    }

    static func end(_ sequence: UInt64, full: Bool, token: UInt64 = 1) -> CaptureMessage {
        .end(CaptureFrameEnd(sequence: sequence, isFull: full, token: token))
    }

    static func stream(_ messages: [CaptureMessage]) -> [UInt8] {
        Array(messages.reduce(Data()) { $0 + $1.encoded })
    }

    static let seeds: [FuzzSeed] = [
        FuzzSeed("full-bgra", stream([format(64, 64), rect(0, 0, 64, 64), end(1, full: true)])),
        FuzzSeed(
            "rects-420v",
            stream([
                format(128, 80, mode: (256, 160), .yuv420v), rect(0, 0, 128, 40, .yuv420v),
                rect(0, 40, 128, 40, .yuv420v), end(1, full: true), rect(32, 16, 32, 32, .yuv420v),
                end(2, full: false),
            ])),
        FuzzSeed(
            "held", stream([.held(.locked), format(64, 64), rect(0, 0, 64, 64), end(1, full: true, token: 0)])),
        FuzzSeed(
            "bands",
            stream([format(64, 64)] + (0..<64).map { rect(0, $0, 64, 1) } + [end(1, full: true)])),
        FuzzSeed(
            "odd-420v",
            stream([format(128, 80, .yuv420v), rect(0, 0, 128, 80, .yuv420v), end(1, full: true)])
                + Array(
                    CaptureMessage.rect(CaptureRect(x: 1, y: 1, width: 3, height: 3, pixels: Data(count: 13)))
                        .encoded)),
        FuzzSeed(
            "rect-past-format", stream([format(64, 64), rect(0, 0, 64, 64), end(1, full: true), rect(60, 0, 8, 8)])),
        FuzzSeed(
            "short-bytes",
            stream([format(64, 64)])
                + Array(
                    CaptureMessage.rect(CaptureRect(x: 0, y: 0, width: 64, height: 64, pixels: Data(count: 100)))
                        .encoded)),
        FuzzSeed("overflow", [0x02, 0x00, 0x40, 0x00, 0x09]),
        FuzzSeed(
            "too-many-rects",
            stream(
                [format(64, 64), rect(0, 0, 64, 64), end(1, full: true)]
                    + (0..<1025).map { rect($0 % 64, $0 / 64, 1, 1) }
                    + [end(2, full: false)])),
        FuzzSeed("past-the-canvas-cap", stream([format(8192, 8192)])),
    ]
}
