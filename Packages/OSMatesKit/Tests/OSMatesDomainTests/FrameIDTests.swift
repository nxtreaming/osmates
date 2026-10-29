import Foundation
import OSMatesDomain
import Testing

// A frame id names a display's epoch and its frame in it, as `<8 hexadecimal digits>-<number>` (ADR-0108).
@Suite struct FrameIDTests {
    static let frame = FrameID(epoch: DisplayEpoch(rawValue: 0x5e0c_9b21), number: 1287)

    @Test func roundTripsThroughTextAndJSON() throws {
        #expect(Self.frame.description == "5e0c9b21-1287")
        #expect(FrameID("5e0c9b21-1287") == Self.frame)
        #expect(FrameID("5E0C9B21-1287") == Self.frame)
        #expect(FrameID(epoch: DisplayEpoch(rawValue: 0xa), number: 0).description == "0000000a-0")
        let json = try JSONEncoder().encode(["frame": Self.frame])
        #expect(String(decoding: json, as: UTF8.self) == #"{"frame":"5e0c9b21-1287"}"#)
        #expect(try JSONDecoder().decode([String: FrameID].self, from: json) == ["frame": Self.frame])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([String: FrameID].self, from: Data(#"{"frame":1287}"#.utf8))
        }
    }

    @Test(arguments: [
        "5e0c9b2-1287", "5e0c9b211-1287", "5e0c9b211287", "5e0c9b21-", "5e0c9b21-+1287", "5e0c9b21--1287",
        "5e0c9b21- 1287", " 5e0c9b21-1287", "5e0c9b21-1287 ", "5e0c9g21-1287", "5e0c9b21-123456789012345678901",
        "5e0c9b21-18446744073709551616", "5e0c9b21-12-87", "", "1287",
    ])
    func refusesAnythingElse(_ text: String) {
        #expect(FrameID(text) == nil)
    }

    @Test func takesTheLargestNumber() {
        #expect(FrameID("ffffffff-18446744073709551615") == FrameID(epoch: DisplayEpoch(rawValue: .max), number: .max))
    }

    @Test func anotherEpochIsAChange() {
        let epoch = Self.frame.epoch
        #expect(FrameID(epoch: epoch, number: 1288).changed(since: Self.frame))
        #expect(FrameID(epoch: epoch.next(), number: 0).changed(since: Self.frame))
        #expect(FrameID(epoch: epoch.next(), number: 1287).changed(since: Self.frame))
        #expect(!Self.frame.changed(since: Self.frame))
        #expect(!FrameID(epoch: epoch, number: 1286).changed(since: Self.frame))
    }

    @Test func theNextEpochWraps() {
        #expect(DisplayEpoch(rawValue: .max).next() == DisplayEpoch(rawValue: 0))
        #expect(DisplayEpoch(rawValue: 7).next() == DisplayEpoch(rawValue: 8))
    }
}
