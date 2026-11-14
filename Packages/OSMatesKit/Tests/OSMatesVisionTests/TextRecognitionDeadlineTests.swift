import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesVision

// A recognition that never answers ends at its deadline, on a clock only the test moves; it calls no Vision, so it runs
// in a virtual Mac too.
@Suite(.timeLimit(.minutes(1))) struct TextRecognitionDeadlineTests {
    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // Answers only once cancelled, within the test's minute.
    static func neverAnswering(_ image: CGImage) async throws -> [ScreenText] {
        try? await ContinuousClock().sleep(until: .now + .seconds(60))
        return []
    }

    // The deadline counts once the recognition runs.
    static func counting(_ clock: ManualClock) async throws {
        try #require(
            try await Waiting.until(on: ContinuousClock(), timeout: .seconds(30), every: .milliseconds(5)) {
                clock.sleepers == 1
            })
    }

    @Test func aRecognitionThatNeverAnswersIsTimedOut() async throws {
        let clock = ManualClock()
        let recognizer = VisionTextRecognizer(
            deadline: .milliseconds(200), clock: clock, recognition: Self.neverAnswering)
        let image = try Self.png(try #require(VisionTextRecognizer.line("OSMates")))
        let ended = Locked(false)
        let recognizing = Task {
            defer { ended.withLock { $0 = true } }
            return try await recognizer.recognizeText(in: image)
        }

        try await Self.counting(clock)
        clock.advance(by: .milliseconds(199))
        #expect(clock.sleepers == 1, "the deadline has not passed")
        #expect(!ended.value, "not before the deadline")
        clock.advance(by: .milliseconds(1))
        await #expect {
            _ = try await recognizing.value
        } throws: { error in
            guard case VisionError.timedOut(let deadline) = error else { return false }
            return deadline == .milliseconds(200)
        }
        #expect(
            VisionError.timedOut(.seconds(180)).description
                == "Text recognition did not finish within 3 minutes; try again.")
    }

    @Test func preparesWithoutWaitingPastTheDeadline() async throws {
        let clock = ManualClock()
        let recognizer = VisionTextRecognizer(
            deadline: .milliseconds(100), clock: clock, recognition: Self.neverAnswering)
        let preparing = Task { await recognizer.prepare() }

        try await Self.counting(clock)
        clock.advance(by: .milliseconds(100))

        await preparing.value
    }
}
