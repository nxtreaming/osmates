import Foundation
import OSMatesDomain
import Testing

// The bundle's `clock`: decimal seconds from the Mac's UTC clock, within what a 32-bit clock holds (ADR-0065).
@Suite struct RealTimeClockOffsetTests {
    func offset(_ text: String) -> Int64? {
        RealTimeClockOffset(Data(text.utf8))?.seconds
    }

    @Test func readsSeconds() {
        #expect(offset("25200\n") == 25200)
        #expect(offset("-28800") == -28800)
        #expect(offset("0\n") == 0)
        #expect(offset("-4294967295") == -4_294_967_295)
        #expect(offset("4294967295\n") == 4_294_967_295)
    }

    @Test func refusesAnythingElse() {
        for text in [
            "", "\n", "-", "abc", "1.5", " 7", "7 ", "7\n\n", "+7", "4294967296", "-4294967296", "99999999999",
        ] {
            #expect(offset(text) == nil, "\(text.debugDescription)")
        }
    }

    // No zone is more than 14 hours from UTC (ADR-0065).
    @Test func takesAZonesOffset() {
        for seconds in [0, 25200, -25200, 20700, 50400, -50400] {
            #expect(RealTimeClockOffset(zoneOffset: seconds)?.seconds == Int64(seconds))
        }
        for seconds in [50401, -50401, Int.max, Int.min] {
            #expect(RealTimeClockOffset(zoneOffset: seconds) == nil, "\(seconds)")
        }
    }

    @Test func encodesWhatItReads() {
        for seconds: Int64 in [0, 25200, -28800] {
            let encoded = RealTimeClockOffset(seconds: seconds).encoded
            #expect(encoded == Data("\(seconds)\n".utf8))
            #expect(RealTimeClockOffset(encoded)?.seconds == seconds)
        }
    }
}
