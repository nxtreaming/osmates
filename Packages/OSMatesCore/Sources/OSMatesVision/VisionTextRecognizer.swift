import CoreGraphics
import CoreText
import Foundation
import ImageIO
import OSMatesApplication
import OSMatesDomain
import Vision

// Vision's accurate text recognition, with language correction, on the Mac's own Neural Engine, within a deadline:
// one recognition once waited without end (ADR-0060).
public struct VisionTextRecognizer: TextRecognizer {
    typealias Recognition = @Sendable (CGImage) async throws -> [ScreenText]

    private let deadline: Duration
    // The clock the deadline counts on, which tests move.
    private let clock: any Clock<Duration>
    private let recognize: Recognition

    public init(deadline: Duration = .seconds(180)) {
        self.init(deadline: deadline, recognition: Self.recognize)
    }

    init(
        deadline: Duration, clock: any Clock<Duration> = SuspendingClock(), recognition: @escaping Recognition
    ) {
        self.deadline = deadline
        self.clock = clock
        recognize = recognition
    }

    public func recognizeText(in png: Data) async throws -> [ScreenText] {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw VisionError.unreadableImage }
        return try await recognize(within: image)
    }

    // The system prepares Vision's model for each new binary on its first recognition, which takes minutes; one line
    // drawn here has it done before a read that must be quick.
    public func prepare() async {
        guard let image = Self.line("OSMates 0x32") else { return }
        _ = try? await recognize(within: image)
    }

    private func recognize(within image: CGImage) async throws -> [ScreenText] {
        let recognize = recognize
        do {
            return try await withDeadline(deadline, on: self.clock) { try await recognize(image) }
        } catch is DeadlineExceeded {
            throw VisionError.timedOut(deadline)
        }
    }

    private static func recognize(_ image: CGImage) async throws -> [ScreenText] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let observations: [RecognizedTextObservation]
        do {
            observations = try await request.perform(on: image)
        } catch {
            throw VisionError.recognitionFailed(error.localizedDescription)
        }
        let (width, height) = (Double(image.width), Double(image.height))
        return observations.compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            // Vision's boxes are normalized, from the bottom-left corner.
            let box = observation.boundingBox
            return ScreenText(
                text: candidate.string, confidence: Double(candidate.confidence),
                x: Int((box.origin.x * width).rounded()),
                y: Int(((1 - box.origin.y - box.height) * height).rounded()),
                width: Int((box.width * width).rounded()), height: Int((box.height * height).rounded()))
        }
    }

    // Black text on white, as large as a screen's.
    static func line(_ text: String) -> CGImage? {
        let (width, height) = (480, 80)
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateUIFontForLanguage(.system, 36, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font as Any,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        context.textPosition = CGPoint(x: 20, y: 25)
        CTLineDraw(line, context)
        return context.makeImage()
    }
}

public enum VisionError: Error, CustomStringConvertible {
    case unreadableImage
    case recognitionFailed(String)
    case timedOut(Duration)

    public var description: String {
        switch self {
        case .unreadableImage: "The screenshot cannot be read."
        case .recognitionFailed(let reason): "Text recognition failed: \(reason)"
        case .timedOut(let deadline):
            "Text recognition did not finish within \(deadline.formatted(.units(width: .wide))); try again."
        }
    }
}
