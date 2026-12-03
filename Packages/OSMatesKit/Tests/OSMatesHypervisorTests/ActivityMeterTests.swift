import Darwin
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

@Suite struct ActivityMeterTests {
    // Apple silicon's 24 MHz counter.
    static let timebase = mach_timebase_info_data_t(numer: 125, denom: 3)
    static let second: UInt64 = 24_000_000

    static func process(at seconds: UInt64, cpu: UInt64 = 0, energy: UInt64? = 0) -> ActivityMeter.ProcessSample {
        ActivityMeter.ProcessSample(at: seconds * second, cpuTime: cpu, energy: energy)
    }

    static func sample(_ cpus: [ActivityMeter.VCPUSample?], process: ActivityMeter.ProcessSample)
        -> ActivityMeter.Sample
    {
        ActivityMeter.Sample(cpus: cpus, process: process)
    }

    @Test func sharesTheVCPUsTimeTheGuestDidNotWait() throws {
        let start = Self.sample(
            [.init(at: 10 * Self.second, idle: 0), .init(at: 10 * Self.second, idle: 2 * Self.second)],
            process: Self.process(at: 10))
        let end = Self.sample(
            [.init(at: 15 * Self.second, idle: Self.second), .init(at: 15 * Self.second, idle: 7 * Self.second)],
            process: Self.process(at: 15))
        let activity = try #require(ActivityMeter.activity(from: start, to: end, timebase: Self.timebase))
        #expect(activity.guestCPUs == 2)
        #expect(abs((activity.guestBusy ?? 0) - 0.4) < 1e-9)
        #expect(activity.elapsed == .milliseconds(5_000))
    }

    // Off, at a trapped WFI, or held: the wait counts as idle as of the read, and once it ends the record is dated
    // at its end.
    @Test func countsAVCPUInAnEngineWaitAsIdle() throws {
        var record = ActivityRecord()
        record.record(waited: 5 * Self.second, at: 10 * Self.second)
        #expect(record.sample(at: 12 * Self.second) == .init(at: 10 * Self.second, idle: 5 * Self.second))
        record.beginIdle(waited: 6 * Self.second, at: 11 * Self.second)
        #expect(record.sample(at: 14 * Self.second) == .init(at: 14 * Self.second, idle: 9 * Self.second))
        record.endIdle(at: 15 * Self.second)
        #expect(record.sample(at: 17 * Self.second) == .init(at: 15 * Self.second, idle: 10 * Self.second))
        record.record(waited: 7 * Self.second, at: 18 * Self.second)
        #expect(record.sample(at: 19 * Self.second) == .init(at: 18 * Self.second, idle: 11 * Self.second))
        record.endIdle(at: 20 * Self.second)
        #expect(record.sample(at: 20 * Self.second) == .init(at: 18 * Self.second, idle: 11 * Self.second))
    }

    // A vCPU's record is no sample until the vCPU first writes it. The meter reads every vCPU as of one moment, which
    // can come before a wait that a vCPU began while the meter read the others: it counts from the wait's start.
    @Test func samplesAWaitThatBeganAfterTheMeterRead() {
        var record = ActivityRecord()
        #expect(record.sample(at: 10 * Self.second) == nil)
        record.record(waited: 5 * Self.second, at: 10 * Self.second)
        record.beginIdle(waited: 6 * Self.second, at: 12 * Self.second)
        #expect(record.sample(at: 11 * Self.second) == .init(at: 12 * Self.second, idle: 6 * Self.second))
        #expect(record.sample(at: 12 * Self.second) == .init(at: 12 * Self.second, idle: 6 * Self.second))
        #expect(record.sample(at: 13 * Self.second) == .init(at: 13 * Self.second, idle: 7 * Self.second))
    }

    // Two vCPUs busy for 3 s, then in an engine wait for the last 2 s of the 5 s, without a new record from the
    // framework: 60 percent. Idle never passes a vCPU's span.
    @Test func countsAWaitStillGoingAtTheSampleAsIdle() throws {
        var records = [ActivityRecord(), ActivityRecord()]
        for index in records.indices {
            records[index].record(waited: 0, at: 10 * Self.second)
        }
        let start = Self.sample(records.map { $0.sample(at: 10 * Self.second) }, process: Self.process(at: 10))
        for index in records.indices {
            records[index].beginIdle(waited: 0, at: 13 * Self.second)
        }
        let end = Self.sample(records.map { $0.sample(at: 15 * Self.second) }, process: Self.process(at: 15))
        let activity = try #require(ActivityMeter.activity(from: start, to: end, timebase: Self.timebase))
        #expect(abs((activity.guestBusy ?? 0) - 0.6) < 1e-9)

        let overcounted = Self.sample(
            [.init(at: 15 * Self.second, idle: 9 * Self.second), .init(at: 15 * Self.second, idle: 0)],
            process: Self.process(at: 15))
        let clamped = try #require(ActivityMeter.activity(from: start, to: overcounted, timebase: Self.timebase))
        #expect(abs((clamped.guestBusy ?? 0) - 0.5) < 1e-9)
    }

    @Test func reportsMacCPUAndWatts() throws {
        let cpus: [ActivityMeter.VCPUSample?] = [.init(at: 0, idle: 0)]
        let later: [ActivityMeter.VCPUSample?] = [.init(at: 5 * Self.second, idle: Self.second)]
        let start = Self.sample(cpus, process: Self.process(at: 0, cpu: 1_000_000_000, energy: 2_000_000_000))
        let end = Self.sample(later, process: Self.process(at: 5, cpu: 3_500_000_000, energy: 7_000_000_000))
        let activity = try #require(ActivityMeter.activity(from: start, to: end, timebase: Self.timebase))
        #expect(abs(activity.macCPU - 0.5) < 1e-9)
        #expect(abs((activity.watts ?? 0) - 1.0) < 1e-9)

        let stood = Self.sample(later, process: Self.process(at: 5, cpu: 3_500_000_000, energy: 2_000_000_000))
        #expect(ActivityMeter.activity(from: start, to: stood, timebase: Self.timebase)?.watts == nil)
        let untold = Self.sample(later, process: Self.process(at: 5, cpu: 3_500_000_000, energy: nil))
        #expect(ActivityMeter.activity(from: start, to: untold, timebase: Self.timebase)?.watts == nil)
        let unavailable = Self.sample([nil], process: Self.process(at: 5, cpu: 3_500_000_000))
        #expect(ActivityMeter.activity(from: start, to: unavailable, timebase: Self.timebase) == nil)
        var record = ActivityRecord()
        record.markUnavailable()
        #expect(record.sample(at: 0) == nil)
    }

    // ADR-0221: before macOS 27 no vCPU reads its time at WFI, and the meter still gives the Mac's CPU and power.
    @Test func givesTheMacsSideWithoutTheGuestsTime() throws {
        let start = Self.sample([nil, nil], process: Self.process(at: 0, cpu: 1_000_000_000, energy: 2_000_000_000))
        let end = Self.sample([nil, nil], process: Self.process(at: 5, cpu: 3_500_000_000, energy: 7_000_000_000))
        let activity = try #require(
            ActivityMeter.activity(from: start, to: end, timebase: Self.timebase, readsGuestTime: false))
        #expect(activity.guestBusy == nil && activity.guestCPUs == 2)
        #expect(abs(activity.macCPU - 0.5) < 1e-9)
        #expect(abs((activity.watts ?? 0) - 1.0) < 1e-9)
        #expect(ActivityMeter.activity(from: start, to: end, timebase: Self.timebase) == nil)
    }

    @Test func readsTheTimeAtWFIOnlyWhereTheMacHasIt() {
        #expect(VirtualCPU.waitTimeReader(on: .floor) == nil)
        if #available(macOS 27.0, *) {
            #expect(VirtualCPU.waitTimeReader(on: .everyFeature) != nil)
        }
    }
}
