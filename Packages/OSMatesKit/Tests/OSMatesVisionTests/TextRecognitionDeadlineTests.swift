import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import Testing

@testable import OSMatesVision

// A recognition that never answers ends at its deadline; it calls no Vision, so it runs in a virtual Mac too.
@Suite(.timeLimit(.minutes(1))) struct TextRecognitionDeadlineTests {
    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test func aRecognitionThatNeverAnswersIsTimedOut() async throws {
        let recognizer = VisionTextRecognizer(deadline: .milliseconds(200)) { _ in
            try? await ContinuousClock().sleep(until: .now + .seconds(60))
            return []
        }
        let image = try Self.png(try #require(VisionTextRecognizer.line("OSMates")))
        let started = ContinuousClock.now

        await #expect {
            _ = try await recognizer.recognizeText(in: image)
        } throws: { error in
            guard case VisionError.timedOut(let deadline) = error else { return false }
            return deadline == .milliseconds(200)
        }
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(
            VisionError.timedOut(.seconds(180)).description
                == "Text recognition did not finish within 3 minutes; try again.")
    }

    @Test func preparesWithoutWaitingPastTheDeadline() async throws {
        let recognizer = VisionTextRecognizer(deadline: .milliseconds(100)) { _ in
            try? await ContinuousClock().sleep(until: .now + .seconds(60))
            return []
        }
        let started = ContinuousClock.now

        await recognizer.prepare()

        #expect(ContinuousClock.now - started < .seconds(1))
    }
}
