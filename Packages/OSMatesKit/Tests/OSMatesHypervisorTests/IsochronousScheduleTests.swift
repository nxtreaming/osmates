import Testing

@testable import OSMatesHypervisor

@Suite struct IsochronousScheduleTests {
    typealias Schedule = IsochronousSchedule

    @Test func startsASAPAtTheFirstBoundaryAnISTAheadThenBackToBack() {
        #expect(Schedule.place(isSIA: true, frameID: 0, last: nil, rung: 5, interval: 8) == .at(24))
        #expect(Schedule.place(isSIA: true, frameID: 0, last: nil, rung: 0, interval: 8) == .at(16))
        #expect(Schedule.place(isSIA: true, frameID: 0, last: 24, rung: 30, interval: 8) == .at(32))
    }

    // After an empty ring the endpoint has no last TD, so the stream starts again from its doorbell.
    @Test func startsAgainFromTheDoorbellAfterAnEmptyRing() {
        #expect(Schedule.place(isSIA: true, frameID: 0, last: nil, rung: 1000, interval: 8) == .at(1016))
    }

    // Frame IDs within [now + IST + 1, now + 895] frames, across the 11 bits' wrap.
    @Test func placesFrameIDsInTheWindow() {
        #expect(Schedule.place(isSIA: false, frameID: 3, last: nil, rung: 0, interval: 8) == .at(24))
        #expect(Schedule.place(isSIA: false, frameID: 2, last: nil, rung: 0, interval: 8) == .missed)
        #expect(Schedule.place(isSIA: false, frameID: 895, last: nil, rung: 0, interval: 8) == .at(895 * 8))
        #expect(Schedule.place(isSIA: false, frameID: 896, last: nil, rung: 0, interval: 8) == .missed)
        #expect(Schedule.place(isSIA: false, frameID: 5, last: nil, rung: 2040 * 8, interval: 8) == .at(2053 * 8))
    }

    // Judged when rung, a TD MFINDEX + IST + 10 microframes ahead keeps its frame; judged 3 ms later it would not.
    @Test func judgesTheWindowWhenTheTDIsRung() {
        let frame = (16 + 10 + 7) / 8
        #expect(Schedule.place(isSIA: false, frameID: frame, last: nil, rung: 0, interval: 8) == .at(32))
        #expect(Schedule.place(isSIA: false, frameID: frame, last: nil, rung: 24, interval: 8) == .missed)
    }

    @Test func missesAnIntervalAlreadyTaken() {
        #expect(Schedule.place(isSIA: false, frameID: 4, last: 32, rung: 0, interval: 8) == .missed)
        #expect(Schedule.place(isSIA: false, frameID: 5, last: 32, rung: 0, interval: 8) == .at(40))
    }

    @Test func boundsIntervalsAndTDs() {
        #expect(Schedule.interval(context: 1, descriptor: 8) == 8)
        #expect(Schedule.interval(context: 16, descriptor: 8) == 16)
        #expect(Schedule.byteLimit(maxPayload: 4096, packetSize: 196) == 196)
        #expect(Schedule.byteLimit(maxPayload: 98, packetSize: 196) == 98)
        #expect(Schedule.trbsPerTD == 8 && Schedule.trbsPerWake == 1024 && Schedule.judgedLimit == 896)
    }

    @Test func wrapsEvery16384Microframes() {
        #expect(Schedule.nextWrap(after: 0) == 16384)
        #expect(Schedule.nextWrap(after: 16383) == 16384)
        #expect(Schedule.nextWrap(after: 16384) == 32768)
        #expect(Schedule.lastWrap(atOrBefore: 16383) == 0)
        #expect(Schedule.lastWrap(atOrBefore: 16384) == 16384)
        #expect(Schedule.lastWrap(atOrBefore: 40000) == 32768)
    }
}
