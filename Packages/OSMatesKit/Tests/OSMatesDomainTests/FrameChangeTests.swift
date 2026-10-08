import Foundation
import OSMatesDomain
import Testing

@Suite struct FrameChangeTests {
    func update(_ change: inout FrameChange, _ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { change.update($0) }
    }

    @Test func countsEveryChangedByteAfterTheBaseline() {
        var change = FrameChange()
        var frame = [UInt8](repeating: 0, count: 4096)

        #expect(!update(&change, frame), "the baseline")
        #expect(!update(&change, frame))
        frame[4093] = 1
        #expect(update(&change, frame), "one byte at the end")
        #expect(!update(&change, frame))
        #expect(change.pixels == Data(frame))
        #expect(update(&change, [UInt8](repeating: 0, count: 2048)), "a new size")
        #expect(change.pixels?.count == 2048)
    }
}
