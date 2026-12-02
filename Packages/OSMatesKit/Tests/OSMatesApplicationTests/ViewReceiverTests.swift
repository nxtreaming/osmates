import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// A view's frames on the viewing Mac: acknowledged only once the decoder admitted them, in order, at most 2 waiting,
// and a flush that drops what waits and asks for a key frame (ADR-0174 point 11).
@Suite(.timeLimit(.minutes(1))) struct ViewReceiverTests {
    static let size = ViewPixels(width: 1920, height: 1200)

    final class Sent: Sendable {
        let messages = Mutex<[ViewMessage]>([])
        let shown = Mutex<[UInt64]>([])

        var acks: [ViewMessage] {
            messages.withLock { $0.filter { if case .ack = $0 { true } else { false } } }
        }

        var keyFrameAsks: Int {
            messages.withLock { $0.filter { $0 == .keyFrame }.count }
        }
    }

    func receiver(_ decoder: FakeFrameDecoder, _ sent: Sent) -> ViewReceiver {
        ViewReceiver(
            decoder: decoder, send: { message in sent.messages.withLock { $0.append(message) } },
            shown: { frame in sent.shown.withLock { $0.append(frame.sequence) } })
    }

    static func stream(_ size: ViewPixels = size, sets: UInt8 = 1) -> ViewMessage {
        .stream(ViewStreamFormat(size: size, parameterSets: Data([1, sets])))
    }

    static func frame(_ sequence: UInt64, key: Bool = false) -> ViewMessage {
        .frame(
            ViewFrame(
                sequence: sequence, epoch: DisplayEpoch(rawValue: 1), display: size, mode: size, isKeyFrame: key,
                data: Data([0, 0, 0, 1, 0x65])))
    }

    @Test func aStalledRendererHoldsAtMostTwoFramesAndAcknowledgesNothing() async throws {
        let decoder = FakeFrameDecoder()
        let sent = Sent()
        let receiver = receiver(decoder, sent)
        #expect(await receiver.take(Self.stream()))
        #expect(await receiver.take(Self.frame(1, key: true)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { decoder.isHandingOver }
        #expect(await receiver.take(Self.frame(2)))
        #expect(await receiver.unacknowledged == 2)
        #expect(await !receiver.take(Self.frame(3)), "a third unacknowledged frame breaks the view's protocol")
        try await Task.sleep(for: .milliseconds(50))
        #expect(sent.acks.isEmpty, "nothing is acknowledged while the decoder doesn't admit")
        #expect(decoder.handedOver.count == 1, "one hand-over at a time")
        await receiver.end()
    }

    @Test func acknowledgesOnlyAfterTheDecoderAdmitsAndInOrder() async throws {
        let decoder = FakeFrameDecoder()
        let sent = Sent()
        let receiver = receiver(decoder, sent)
        _ = await receiver.take(Self.stream())
        _ = await receiver.take(Self.frame(1, key: true))
        _ = await receiver.take(Self.frame(2))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { decoder.isHandingOver }
        #expect(sent.acks.isEmpty)
        decoder.answer()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            sent.acks.count == 1 && decoder.isHandingOver
        }
        decoder.answer(.admittedWithDecodeFailures)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { sent.acks.count == 2 }
        #expect(sent.acks == [.ack(sequence: 1, dropped: false), .ack(sequence: 2, dropped: false)])
        #expect(sent.keyFrameAsks == 1, "a decode failure asks for a key frame")
        #expect(sent.shown.withLock { $0 } == [1, 2], "the newest admitted frame is the one points are made on")
        await receiver.end()
    }

    @Test func aFlushDropsWaitingFramesAcknowledgesThemDroppedAndAsksForAKeyFrame() async throws {
        let decoder = FakeFrameDecoder()
        let sent = Sent()
        let receiver = receiver(decoder, sent)
        _ = await receiver.take(Self.stream())
        _ = await receiver.take(Self.frame(1, key: true))
        _ = await receiver.take(Self.frame(2))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { decoder.isHandingOver }
        decoder.report(.needsFlush)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { sent.acks.count == 2 }
        #expect(sent.acks == [.ack(sequence: 1, dropped: true), .ack(sequence: 2, dropped: true)])
        #expect(sent.keyFrameAsks == 1)
        #expect(decoder.flushes == 1)
        #expect(decoder.handedOver.count == 1, "frame 2 never reaches the decoder")

        // Frames before the key frame go as dropped without a hand-over; the key frame goes in.
        _ = await receiver.take(Self.frame(3))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { sent.acks.count == 3 }
        #expect(sent.acks.last == .ack(sequence: 3, dropped: true))
        _ = await receiver.take(Self.frame(4, key: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { decoder.isHandingOver }
        decoder.answer()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { sent.acks.count == 4 }
        #expect(sent.acks.last == .ack(sequence: 4, dropped: false))
        #expect(decoder.handedOver.map(\.frame.sequence) == [1, 4])

        // A decoder that refuses until a flush is flushed the same way.
        _ = await receiver.take(Self.frame(5))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { decoder.isHandingOver }
        decoder.answer(.needsFlush)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { sent.acks.count == 5 }
        #expect(sent.acks.last == .ack(sequence: 5, dropped: true))
        #expect(sent.keyFrameAsks == 2 && decoder.flushes == 2)
        await receiver.end()
    }

    @Test func aDecodeFailureAfterAdmissionAsksForAKeyFrameOnly() async throws {
        let decoder = FakeFrameDecoder(admitting: true)
        let sent = Sent()
        let receiver = receiver(decoder, sent)
        _ = await receiver.take(Self.stream())
        _ = await receiver.take(Self.frame(1, key: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { sent.acks.count == 1 }
        decoder.report(.decodeFailed)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { sent.keyFrameAsks == 1 }
        #expect(decoder.flushes == 0)
        await receiver.end()
    }

    @Test func framesWaitingAtAStreamChangeKeepTheirOwnFormat() async throws {
        let decoder = FakeFrameDecoder()
        let sent = Sent()
        let receiver = receiver(decoder, sent)
        _ = await receiver.take(Self.stream(sets: 1))
        _ = await receiver.take(Self.frame(1, key: true))
        _ = await receiver.take(Self.frame(2))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { decoder.isHandingOver }
        let smaller = ViewPixels(width: 1280, height: 800)
        _ = await receiver.take(Self.stream(smaller, sets: 2))
        decoder.answer()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            sent.acks.count == 1 && decoder.isHandingOver
        }
        _ = await receiver.take(Self.frame(3, key: true))
        decoder.answer()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            sent.acks.count == 2 && decoder.isHandingOver
        }
        decoder.answer()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { sent.acks.count == 3 }
        #expect(decoder.handedOver.map(\.format.parameterSets) == [Data([1, 1]), Data([1, 1]), Data([1, 2])])
        #expect(decoder.handedOver.map(\.format.size) == [Self.size, Self.size, smaller])
        #expect(sent.acks == [1, 2, 3].map { ViewMessage.ack(sequence: $0, dropped: false) })
        await receiver.end()
    }

    @Test func aFrameBeforeAnyStreamBreaksTheProtocol() async {
        let receiver = receiver(FakeFrameDecoder(), Sent())
        #expect(await !receiver.take(Self.frame(1, key: true)))
    }
}
