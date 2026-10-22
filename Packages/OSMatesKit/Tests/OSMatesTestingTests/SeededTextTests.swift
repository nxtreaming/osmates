import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite struct SeededTextTests {
    @Test func seededTextIsPrintableAndSafeForTheCommandLine() {
        for seed: UInt64 in [1, 42, 3501, 3502, 1 << 63] {
            let text = SeededText.printable(count: 10_000, seed: seed)
            #expect(text.count == 10_000)
            #expect(text.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) }, "\(seed)")
            #expect(!text.contains("\\n") && text.first != "-" && text.first != " " && text.last != " ", "\(seed)")
            #expect(SeededText.printable(count: 10_000, seed: seed) == text)
        }
    }

    // The probe's texts, which Notepad took exact at the keyboard's pace once its spell check was off (ADR-0066), and
    // which fit one request.
    @Test func theTypingStepTypesTheProbedTexts() {
        let probed: [(seed: UInt64, sha256: String, changes: Int)] = [
            (3501, "3a51911f917f44f2e2b8ff43c5c428517046fdd101e6db06373f9af64c5c9de5", 2496),
            (3502, "484bfc8f48be51e2a896f5e52d7b18883e61ea6b8d658aef87f3f1b92bb4b267", 2516),
        ]
        for (seed, sha256, changes) in probed {
            let text = SeededText.printable(count: 1000, seed: seed)
            let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            #expect(digest == sha256, "\(seed)")
            #expect(InputAction.typingDuration(of: [.type(text)]) == InputAction.keyInterval * changes, "\(seed)")
        }
    }
}
