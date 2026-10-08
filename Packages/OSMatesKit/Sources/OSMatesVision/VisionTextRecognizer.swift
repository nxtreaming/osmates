import CoreGraphics
import Foundation
import ImageIO
import OSMatesApplication
import OSMatesDomain
import Vision

// Vision's accurate text recognition, with language correction, on the Mac's own Neural Engine.
public struct VisionTextRecognizer: TextRecognizer {
    public init() {}

    public func recognizeText(in png: Data) async throws -> [ScreenText] {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw VisionError.unreadableImage }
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
}

public enum VisionError: Error, CustomStringConvertible {
    case unreadableImage
    case recognitionFailed(String)

    public var description: String {
        switch self {
        case .unreadableImage: "The screenshot cannot be read."
        case .recognitionFailed(let reason): "Text recognition failed: \(reason)"
        }
    }
}
