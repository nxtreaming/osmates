import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// What a helper reads of a paired Mac's view, and of its worker's, and the app of its helper: each message within its
// bounds, writing back as itself, its input inside the wire's coordinates and its text a piece one allowance takes
// (ADR-0103, ADR-0174).
enum ViewMessageFuzz {
    static let target = FuzzTarget(
        name: "view-message", maximumSize: 8192,
        words: [0, 1, 63, 64, 8191, 8192, UInt64(ViewMessage.maximumPayload), UInt64(ViewMessage.maximumPayload) + 1],
        tokens: [[0x44], [0x02], [0x01], [0x41], [0x06, 0, 0, 0], [7], Array("é".utf8)],
        seeds: seeds
    ) { bytes in
        for direction in [ViewMessage.Direction.toViewer, .toWorker] {
            var reader = ViewMessageReader(direction: direction)
            reader.append(Data(bytes))
            while let message = try? reader.next() {
                guard (try? ViewMessage.decode(message.encoded, from: direction)) == message else {
                    fatalError("view-message: a message that does not write back as itself")
                }
                if case .input(let item) = message {
                    guard item.sequence > 0, item.input.isWithinBounds else {
                        fatalError("view-message: input past its bounds")
                    }
                    if case .text(let text) = item.input,
                        ViewInputAllowance.of(.text(text)) > ViewInputAllowance.window
                    {
                        fatalError("view-message: text past one allowance")
                    }
                }
                if case .frame(let frame) = message, !frame.display.isWithinBounds || !frame.mode.isWithinBounds {
                    fatalError("view-message: a frame whose sizes are past the bounds")
                }
            }
        }
    }

    static let epoch = DisplayEpoch(rawValue: 0x0102_0304)
    static let size = ViewPixels(width: 1280, height: 800)
    static let point = ViewPoint(epoch: epoch, x: 100, y: 200)

    static let seeds: [FuzzSeed] = [
        FuzzSeed("mark", Array(ViewMessage.mark(milliseconds: 250).encoded)),
        FuzzSeed(
            "input-after",
            Array(
                ViewMessage.input(ViewInputItem(sequence: 1, after: 250, input: .buttonDown(.left, at: point))).encoded)
        ),
        FuzzSeed(
            "text-after",
            Array(ViewMessage.input(ViewInputItem(sequence: 2, after: 500, input: .text("héllo"))).encoded)),
        FuzzSeed(
            "keys",
            Array(
                ViewMessage.input(ViewInputItem(sequence: 3, after: 500, input: .keyDown(.command))).encoded
                    + ViewMessage.input(ViewInputItem(sequence: 4, after: 500, input: .keyUp(.command))).encoded)),
        FuzzSeed(
            "scroll",
            Array(
                ViewMessage.input(
                    ViewInputItem(sequence: 5, after: 750, input: .scroll(at: point, deltaX: 0, deltaY: 2))
                )
                .encoded)),
        FuzzSeed(
            "frame",
            Array(
                ViewMessage.frame(
                    ViewFrame(
                        sequence: 1, epoch: epoch, display: size, mode: ViewPixels(width: 1024, height: 768),
                        isKeyFrame: true, data: Data([0, 0, 0, 2, 0x65, 0x88]))
                ).encoded)),
        FuzzSeed(
            "stream",
            Array(
                ViewMessage.stream(ViewStreamFormat(size: size, parameterSets: Data([1, 0x64, 0, 0x1F, 0xFF]))).encoded)
        ),
        FuzzSeed(
            "lease-held-ack",
            Array(
                ViewMessage.lease(ControlSummary(holder: "“claude-code”", name: "claude-code", isPaused: false)).encoded
                    + ViewMessage.held(.locked).encoded + ViewMessage.ack(sequence: 1, dropped: false).encoded)),
    ]
}
