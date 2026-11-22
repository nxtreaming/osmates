import Testing

// How a click's signposts split its time, which the Windows click step prints on every run.
struct InputLatencyTests {
    typealias Interval = SignpostStream.Interval

    static func interval(
        _ process: String, _ id: Int32, _ phase: String, _ message: String, _ begin: Double, _ end: Double
    ) -> Interval {
        Interval(
            process: process, processID: id, phase: phase, message: message, begin: UInt64(begin * 1_000_000),
            end: UInt64(end * 1_000_000))
    }

    static let call = interval("osmates", 1, "call", "input_actions", 0, 300)

    @Test func splitsAClickIntoDeliveryTheFrameAndTheReturn() throws {
        let intervals = [
            Self.call,
            Self.interval("osmates", 1, "verify", "", 45, 290),
            Self.interval("osmatesd", 2, "request", "perform", 5, 44),
            Self.interval("osmatesd", 2, "worker", "waitForDisplay", 48, 262),
            Self.interval("OSMatesWorker", 3, "synthesize", "pointerMove", 10, 20),
            Self.interval("OSMatesWorker", 3, "synthesize", "pointerDown,pointerUp", 21, 40),
            Self.interval("OSMatesWorker", 3, "request", "perform", 8, 41),
            Self.interval("OSMatesWorker", 3, "request", "waitForDisplay", 50, 260),
            // Another machine's worker, and the next call's wait.
            Self.interval("OSMatesWorker", 4, "synthesize", "keyDown", 100, 120),
            Self.interval("OSMatesWorker", 3, "request", "waitForDisplay", 310, 400),
        ]
        let split = try #require(InputLatency(call: Self.call, among: intervals))
        #expect(split.call == 300)
        #expect(split.delivered == 40, "the last synthesize of the worker that waited for the display")
        #expect(split.frameArrived == 220)
        #expect(split.returned == 40)
        #expect(
            split.description
                == "call 300.0 ms: the input delivered at 40.0 ms, the changed frame in the worker 220.0 ms later, "
                + "the call's end 40.0 ms after that")
    }

    @Test func saysWhenTheWorkerHadNoDisplayWait() throws {
        let intervals = [Self.call, Self.interval("OSMatesWorker", 3, "synthesize", "pointerDown,pointerUp", 21, 40)]
        let split = try #require(InputLatency(call: Self.call, among: intervals))
        #expect(split.delivered == 40)
        #expect(split.frameArrived == nil && split.returned == nil)
        #expect(split.description.hasSuffix("no display wait of the worker's in the call"))
        #expect(InputLatency(call: Self.call, among: [Self.call]) == nil, "no input reached a worker")
    }
}
