import Foundation
import OSMatesDomain

// Reads the text on a machine's screen on the Mac, so that agents need not read it from pixels (ADR-0036), and a
// worker can read Windows' update and stop screens (ADR-0060).
public protocol TextRecognizer: Sendable {
    func recognizeText(in png: Data) async throws -> [ScreenText]
    // Readies the recognizer before the first read that must be quick.
    func prepare() async
}

extension TextRecognizer {
    public func prepare() async {}
}
