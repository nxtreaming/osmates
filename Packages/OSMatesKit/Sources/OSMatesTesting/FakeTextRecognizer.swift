import Foundation
import OSMatesApplication
import OSMatesDomain

public struct FakeTextRecognizer: TextRecognizer {
    public var lines: [ScreenText]

    public init(_ lines: [ScreenText] = []) {
        self.lines = lines
    }

    public func recognizeText(in png: Data) async throws -> [ScreenText] {
        lines
    }
}
