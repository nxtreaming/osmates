import Foundation
import Testing

@testable import OSMatesHypervisor

@Suite struct SoundRateTests {
    // The guest sends what the feedback asks each millisecond; the Mac renders 5 ms at a time at 48 kHz +/- 300 ppm.
    @Test(arguments: [300.0, -300.0, 0.0]) func feedbackFollowsTheMacDevice(ppm: Double) {
        var feedback = FeedbackRate()
        var level = 480.0
        var owed = 0.0
        var values: [UInt32] = []
        var levels: [Double] = []
        for millisecond in 0..<4000 {
            let value = feedback.value(level: Int(level))
            values.append(value)
            owed += Double(value) / 65536
            let frames = owed.rounded(.down)
            owed -= frames
            level += frames
            if millisecond % 5 == 4 {
                level -= 240 * (1 + ppm / 1_000_000)
                // Halfway through a burst, as the ring's level averages.
                if millisecond >= 2000 { levels.append(level + 120) }
            }
        }
        #expect(levels.allSatisfy { abs($0 - 480) <= 48 }, "within 1 ms of the target")
        #expect(values.allSatisfy { (47 << 16...49 << 16).contains($0) })
        var still = FeedbackRate()
        let atTarget = still.value(level: 480)
        let unpaced = still.value(level: nil)
        #expect(atTarget == 0x0030_0000 && unpaced == 0x0030_0000)
    }

    // The Mac gives 48 kHz +/- 300 ppm in 5 ms parts; the guest takes 47, 48 or 49 frames each millisecond, and over
    // each 10 s as much as the Mac gave, within a frame.
    @Test(arguments: [300.0, -300.0, 1000.0]) func inputPacketsStayWithinOneSlot(ppm: Double) {
        var sizer = InputPacketSizer()
        var level = 480
        var given = 0
        var taken = 0
        var owed = 0.0
        var sizes: Set<Int> = []
        var marks: [(given: Int, taken: Int)] = []
        for millisecond in 0..<60_000 {
            if millisecond % 5 == 0 {
                owed += 240 * (1 + ppm / 1_000_000)
                let frames = Int(owed)
                owed -= Double(frames)
                level += frames
                given += frames
            }
            let frames = sizer.frames(level: level)
            sizes.insert(frames)
            level -= frames
            taken += frames
            if millisecond % 10_000 == 0 { marks.append((given, taken)) }
        }
        #expect(sizes.isSubset(of: [47, 48, 49]))
        for (earlier, later) in zip(marks.dropFirst(), marks.dropFirst(2)) {
            #expect(abs((later.given - earlier.given) - (later.taken - earlier.taken)) <= 1)
        }
        var unpaced = InputPacketSizer()
        let frames = unpaced.frames(level: nil)
        #expect(frames == 48)
    }

    @Test func outputGateStartsAndStops() {
        var gate = OutputGate()
        func sound(_ silent: Bool = false, canOpen: Bool = true, at time: Duration) -> Bool {
            gate.packet(isSilent: silent, canOpen: canOpen, at: time)
        }
        func stops(at time: Duration) -> Bool {
            gate.check(at: time)
        }
        #expect(!sound(true, at: .seconds(0)), "zeros start nothing")
        #expect(!sound(canOpen: false, at: .seconds(0)), "muted")
        #expect(sound(at: .seconds(1)))
        #expect(!sound(at: .milliseconds(1001)), "already open")
        gate.close()
        #expect(!sound(at: .milliseconds(1500)), "a second start within 1 s")
        #expect(sound(at: .milliseconds(2000)))
        // 30 s of zeros while packets flow.
        for second in 3...31 {
            _ = sound(true, at: .seconds(second))
            #expect(!stops(at: .seconds(second)))
        }
        _ = sound(true, at: .seconds(32))
        #expect(stops(at: .seconds(32)))
        // Packets that stop close it 2 s later.
        #expect(sound(at: .seconds(40)))
        #expect(!stops(at: .milliseconds(41_900)))
        #expect(stops(at: .seconds(42)))
    }

    @Test func peakIsTheLastSecondsLoudest() {
        var meter = PeakMeter()
        meter.add(16384, at: .seconds(10))
        #expect(meter.peak(at: .milliseconds(10_500)).map { abs($0 + 6.02) < 0.01 } == true)
        #expect(meter.peak(at: .milliseconds(11_100)) == nil)
    }
}
