import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// The worker's reading of a guest's capture connection: every field bounded, every rule of the stream kept, anything
// else a violation that closes it (ADR-0174).
@Suite struct CaptureMessageTests {
    typealias Fuzz = CaptureFramesFuzz

    func taken(_ messages: [CaptureMessage], credits: Int = 2, full: Bool = true) throws -> [CaptureEvent] {
        var stream = CaptureStream(formats: [.bgra, .yuv420v], maximumPixels: 5_184_000)
        _ = stream.give(credits)
        if full { _ = stream.askFull() }
        return try messages.map { try stream.take($0) }
    }

    @Test func everyMessageWritesBackAsItself() throws {
        let messages: [CaptureMessage] = [
            Fuzz.format(1280, 800), Fuzz.format(2880, 1800, mode: (5120, 3200), .yuv420v),
            Fuzz.rect(32, 64, 32, 32), Fuzz.end(9, full: true, token: 3), .held(.screenRecordingNotAllowed),
            .want(credits: 2), .full(token: 4),
        ]
        for message in messages {
            #expect(try Fuzz.decoded(message.encoded) == message)
        }
        #expect(messages.filter(\.isGuests).count == 5)
    }

    @Test func aFullFrameAfterTheFormatThenChangesAgainstCredits() throws {
        let events = try taken([
            Fuzz.format(64, 64), Fuzz.rect(0, 0, 64, 32), Fuzz.rect(0, 32, 64, 32), Fuzz.end(1, full: true),
            Fuzz.rect(32, 32, 32, 32), Fuzz.end(2, full: false),
        ])
        #expect(events.count == 6)
        #expect(throws: CaptureViolation.noCredit) {
            try taken(
                [
                    Fuzz.format(64, 64), Fuzz.rect(0, 0, 64, 64), Fuzz.end(1, full: true), Fuzz.rect(0, 0, 32, 32),
                ], credits: 1)
        }
    }

    @Test func theStreamsOrderIsKept() {
        let refused: [([CaptureMessage], CaptureViolation)] = [
            ([Fuzz.rect(0, 0, 64, 64)], .unexpected("a rect before a format")),
            (
                [Fuzz.format(64, 64), Fuzz.rect(0, 0, 32, 32), Fuzz.end(1, full: false)],
                .unexpected("a partial frame after a format")
            ),
            ([Fuzz.format(64, 64), Fuzz.rect(0, 0, 64, 32), Fuzz.end(1, full: true)], .fullFrameNotWhole),
            ([Fuzz.format(64, 64), Fuzz.rect(0, 0, 64, 64), Fuzz.end(2, full: true)], .sequenceOutOfOrder),
            ([Fuzz.format(64, 64), Fuzz.rect(0, 0, 64, 64), Fuzz.end(1, full: true, token: 2)], .tokenOutOfOrder),
            ([Fuzz.format(64, 64), Fuzz.end(1, full: true)], .unexpected("a frame without a rect")),
            ([.held(.locked), Fuzz.rect(0, 0, 64, 64)], .unexpected("a rect before a format")),
            (
                [Fuzz.format(64, 64), Fuzz.rect(0, 0, 32, 32), Fuzz.format(64, 64)],
                .unexpected("a format inside a frame")
            ),
            ([.want(credits: 1)], .notTheGuests),
        ]
        for (messages, violation) in refused {
            #expect(throws: violation, "\(messages)") { try taken(messages) }
        }
    }

    @Test func rectsLieInTheirFormatWithTheirBytes() {
        let refused: [([CaptureMessage], CaptureViolation)] = [
            ([Fuzz.format(64, 64), Fuzz.rect(60, 0, 8, 8)], .rectOutsideFormat),
            (
                [Fuzz.format(64, 64), .rect(CaptureRect(x: 0, y: 0, width: 0, height: 4, pixels: Data()))],
                .rectOutsideFormat
            ),
            (
                [Fuzz.format(64, 64), .rect(CaptureRect(x: 0, y: 0, width: 2, height: 2, pixels: Data(count: 15)))],
                .wrongByteCount
            ),
            (
                [
                    Fuzz.format(128, 80, .yuv420v),
                    .rect(CaptureRect(x: 1, y: 0, width: 2, height: 2, pixels: Data(count: 6))),
                ],
                .oddRect
            ),
        ]
        for (messages, violation) in refused {
            #expect(throws: violation, "\(messages)") { try taken(messages) }
        }
        var manyRects: [CaptureMessage] = [Fuzz.format(64, 64), Fuzz.rect(0, 0, 64, 64), Fuzz.end(1, full: true)]
        manyRects += (0..<1025).map { Fuzz.rect($0 % 64, $0 / 64, 1, 1) }
        #expect(throws: CaptureViolation.tooManyRects) { try taken(manyRects) }
    }

    // A console that keeps its mode under another display sends that mode; macOS fits its mode into the encode cap.
    @Test func formatsTakeAnyBoundedModeAndOnlyAFitOfIt() {
        let stream = CaptureStream(formats: [.bgra, .yuv420v], maximumPixels: 5_184_000)
        let taken: [CaptureMessage] = [
            Fuzz.format(1024, 768), Fuzz.format(5120, 3200), Fuzz.format(2880, 1800, mode: (5120, 3200), .yuv420v),
            Fuzz.format(2560, 1440, mode: (5120, 2880), .yuv420v), Fuzz.format(64, 64),
        ]
        let refused: [CaptureMessage] = [
            Fuzz.format(8192, 8192), Fuzz.format(63, 800), Fuzz.format(1280, 8193), Fuzz.format(1281, 801, .yuv420v),
            Fuzz.format(2880, 1800, mode: (2560, 1600), .yuv420v),
            Fuzz.format(2000, 1800, mode: (5120, 3200), .yuv420v),
            Fuzz.format(3200, 2000, mode: (5120, 3200), .yuv420v),
        ]
        for case .format(let format) in taken {
            #expect(stream.isWithinBounds(format), "\(format)")
        }
        for case .format(let format) in refused {
            #expect(!stream.isWithinBounds(format), "\(format)")
        }
        let bgraOnly = CaptureStream(formats: [.bgra], maximumPixels: 5_184_000)
        if case .format(let format) = Fuzz.format(1280, 800, .yuv420v) {
            #expect(!bgraOnly.isWithinBounds(format))
        }
    }

    @Test func aLengthPastTheCapIsRefusedFromItsHeaderAndOnlyTheGuestsReasonsCome() {
        var reader = CaptureMessageReader()
        reader.append(Data([0x02, 0x00, 0x40, 0x00, 0x09]))
        #expect(throws: CaptureMessage.Problem.tooLarge) { try reader.next() }
        var hostReason = CaptureMessageReader()
        hostReason.append(Data([0x04, 0, 0, 0, 1, RemoteViewReason.agentNotUp.code]))
        #expect(throws: CaptureMessage.Problem.malformed) { try hostReason.next() }
        var stream = CaptureStream(formats: [.bgra], maximumPixels: 1)
        #expect(stream.give(2) == true)
        #expect(stream.give(1) == false)
    }

    // What a macOS guest's osmates-capture sends for a 128 x 64 display, as its own tests write it: a format, a full
    // frame, a change, the full frame of token 1, a held display, then its format and full frame.
    @Test func readsWhatTheMacOSCaptureSends() throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var reader = CaptureMessageReader()
        reader.append(
            try Data(contentsOf: repository.appending(path: "osmates-agent/macos/capture/Fixtures/frames.bin")))
        var stream = CaptureStream(formats: [.bgra, .yuv420v], maximumPixels: 5_184_000)
        _ = stream.give(2)
        var events: [CaptureEvent] = []
        while let message = try reader.next() {
            let event = try stream.take(message)
            if case .frame(let end) = event, end.sequence >= 2 {
                if end.sequence == 2 { _ = stream.askFull() }
                _ = stream.give(1)
            }
            if case .rect = event { continue }
            events.append(event)
        }
        #expect(reader.waitingBytes == 0)
        let pixels = ViewPixels(width: 128, height: 64)
        let format = CaptureEvent.format(
            CaptureFormat(size: pixels, mode: pixels, pixelFormat: .yuv420v, source: .macos))
        #expect(
            events == [
                format, .frame(CaptureFrameEnd(sequence: 1, isFull: true, token: 0)),
                .frame(CaptureFrameEnd(sequence: 2, isFull: false, token: 0)),
                .frame(CaptureFrameEnd(sequence: 3, isFull: true, token: 1)), .held(.displayAsleep), format,
                .frame(CaptureFrameEnd(sequence: 4, isFull: true, token: 1)),
            ])
    }

    @Test func theCorpusSeedsAreTheTargetsAndReplayCleanly() throws {
        for seed in CaptureFramesFuzz.seeds {
            seed.bytes.withUnsafeBytes { CaptureFramesFuzz.target.run($0) }
        }
    }
}
