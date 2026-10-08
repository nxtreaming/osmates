import Foundation
import OSMatesDomain

// Reads the text on a machine's screen on the Mac, so that agents need not read it from pixels (ADR-0036).
public protocol TextRecognizer: Sendable {
    func recognizeText(in png: Data) async throws -> [ScreenText]
}
