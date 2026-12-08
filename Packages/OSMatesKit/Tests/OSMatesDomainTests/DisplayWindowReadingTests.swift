import Foundation
import OSMatesDomain
import Testing

// The worker's line of what a window shows of its display, which the release soak reads back (ADR-0245).
@Suite struct DisplayWindowReadingTests {
    @Test func aLineReadsBackAsItWasLogged() throws {
        let readings = [
            DisplayWindowReading(
                display: 0, width: 1432, height: 888, screenScale: 2, shown: DisplaySpec(width: 1432, height: 888)),
            DisplayWindowReading(
                display: 1, width: 1132.5, height: 748, screenScale: 2,
                shown: DisplaySpec(width: 2265, height: 1496, scale: 2)),
        ]
        #expect(
            readings[0].description
                == "Display 0's window: 1432 x 888 points on a screen at scale 2, showing 1432 x 888 pixels at scale 1")
        #expect(readings[1].description.contains("1132.5 x 748 points"))
        for reading in readings {
            let logged = "2026-12-08T10:00:00Z OSMatesWorker[123] notice worker: \(reading)"
            #expect(DisplayWindowReading(line: logged) == reading)
        }
    }

    @Test func anotherLineIsNoReading() {
        #expect(DisplayWindowReading(line: "Display 2880 x 1800 at scale 2: had its driver's acknowledgement") == nil)
        #expect(DisplayWindowReading(line: "Display 0's window: wide points") == nil)
    }
}
