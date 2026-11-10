import CoreGraphics
import Foundation

@testable import CaptureCore

// A message as the host's CaptureMessage reads it back.
enum Sent: Hashable {
    case format(size: Size, mode: Size)
    case rect(Rect, Data)
    case end(sequence: UInt64, isFull: Bool, token: UInt64)
    case held(UInt8)

    static func parse(_ bytes: Data) -> [Sent] {
        var messages: [Sent] = []
        var rest = bytes[...]
        func number(_ data: Data.SubSequence) -> UInt64 { data.reduce(0) { $0 << 8 | UInt64($1) } }
        while rest.count >= 5 {
            let start = rest.startIndex
            let type = rest[start]
            let length = Int(number(rest[start + 1..<start + 5]))
            let payload = rest[start + 5..<start + 5 + length]
            let field = { (offset: Int, width: Int) in
                number(payload[payload.startIndex + offset..<payload.startIndex + offset + width])
            }
            switch type {
            case 0x01:
                precondition(field(8, 4) == 0x3432_3076 && field(12, 1) == 3)
                messages.append(
                    .format(
                        size: Size(width: Int(field(0, 2)), height: Int(field(2, 2))),
                        mode: Size(width: Int(field(4, 2)), height: Int(field(6, 2)))))
            case 0x02:
                let rect = Rect(
                    x: Int(field(0, 2)), y: Int(field(2, 2)), width: Int(field(4, 2)), height: Int(field(6, 2)))
                messages.append(.rect(rect, Data(payload.dropFirst(8))))
            case 0x03:
                messages.append(.end(sequence: field(0, 8), isFull: field(8, 1) == 1, token: field(9, 8)))
            default:
                messages.append(.held(UInt8(field(0, 1))))
            }
            rest = rest[(start + 5 + length)...]
        }
        precondition(rest.isEmpty)
        return messages
    }
}

// An image whose bytes say where they are: Y is x + 3 y, CbCr is x + 5 (y / 2) + 128, each plus `seed`.
struct FakeImage: CaptureImage {
    var size: Size
    var seed: UInt8 = 0

    func pixels(of rects: [Rect]) -> [Data]? {
        rects.map { rect in
            var bytes = Data()
            for y in rect.y..<rect.y + rect.height {
                for x in rect.x..<rect.x + rect.width { bytes.append(UInt8(truncatingIfNeeded: x + 3 * y) &+ seed) }
            }
            for y in rect.y / 2..<(rect.y + rect.height) / 2 {
                for x in rect.x..<rect.x + rect.width {
                    bytes.append(UInt8(truncatingIfNeeded: x + 5 * y + 128) &+ seed)
                }
            }
            return bytes
        }
    }
}

final class FakeHost: CaptureHost {
    var bytes = Data()
    var updates: [(Size, Int)] = []
    var restarts: [(Size, Int)] = []
    var wakes: [Duration] = []
    var finished: CaptureEnd?
    var mode: Size? = Size(width: 1280, height: 800)
    var locked = false

    var sent: [Sent] { Sent.parse(bytes) }

    func send(_ message: Data) { bytes.append(message) }
    func update(to size: Size, generation: Int) { updates.append((size, generation)) }
    func restart(at size: Size, generation: Int) { restarts.append((size, generation)) }
    func wake(after delay: Duration) { wakes.append(delay) }
    func finish(_ end: CaptureEnd) { finished = end }
    func displayMode() -> Size? { mode }
    func isLocked() -> Bool { locked }

    func clear() { bytes = Data() }
}

// A capturer whose stream started at the host's mode, its first frame not yet asked for.
func started(
    _ host: FakeHost, maximumPixels: Int = 5_184_000, credits: Int = 0, newestFull: UInt64 = 0,
    interval: Duration = .milliseconds(33)
) -> Capturer<FakeImage> {
    let capturer = Capturer<FakeImage>(
        host: host, maximumPixels: maximumPixels,
        pacer: Pacer(interval: interval, credits: credits, newestFull: newestFull))
    capturer.start()
    if let (_, generation) = host.restarts.last {
        capturer.restarted(generation: generation, succeeded: true)
    }
    return capturer
}

func complete(_ size: Size, dirty: [CGRect] = [], seed: UInt8 = 0) -> Sample<FakeImage> {
    Sample(
        status: .complete, image: FakeImage(size: size, seed: seed), dirtyRects: dirty,
        contentRect: CGRect(x: 0, y: 0, width: Double(size.width) / 2, height: Double(size.height) / 2),
        scaleFactor: 2)
}

// The host's rules for what it reads (CaptureStream): a full frame first after each format, whole bands, sequences
// rising by one from `after`, tokens never back nor past the newest asked. Returns why not, or nil.
func breaksTheHostsRules(_ sent: [Sent], newestFull: UInt64, after: UInt64 = 0) -> String? {
    var format: Size?
    var needsFull = true
    var sequence = after
    var token: UInt64 = 0
    var reach: Int? = 0
    for message in sent {
        switch message {
        case .format(let size, _):
            format = size
            needsFull = true
        case .held:
            break
        case .rect(let rect, let pixels):
            guard let format else { return "a rect before a format" }
            guard rect.x + rect.width <= format.width, rect.y + rect.height <= format.height else { return "outside" }
            guard [rect.x, rect.y, rect.width, rect.height].allSatisfy({ $0.isMultiple(of: 2) }) else { return "odd" }
            guard pixels.count == rect.bytes else { return "bytes" }
            if let at = reach, rect.x == 0, rect.width == format.width, rect.y == at {
                reach = at + rect.height
            } else {
                reach = nil
            }
        case .end(let number, let isFull, let named):
            guard number == sequence + 1 else { return "sequence" }
            guard named >= token, named <= newestFull else { return "token" }
            if isFull {
                guard reach == format?.height else { return "a full frame not whole" }
                needsFull = false
            } else if needsFull {
                return "a partial frame after a format"
            }
            sequence = number
            token = named
            reach = 0
        }
    }
    return nil
}
