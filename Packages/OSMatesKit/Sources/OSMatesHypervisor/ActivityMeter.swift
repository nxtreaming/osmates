import Darwin
import Foundation
import Hypervisor
import OSMatesDomain
import Synchronization

// What a vCPU did, in mach_absolute_time ticks: the time Hypervisor.framework counted it waiting at WFI when last read,
// and the time it waited in the engine, off, at a trapped WFI or a PSCI suspend, or held at the gate (ADR-0076).
struct ActivityRecord: Equatable, Sendable {
    // Hypervisor.framework's count, read at `recordedAt`.
    private(set) var waited: UInt64 = 0
    private(set) var recordedAt: UInt64 = 0
    // The engine waits that ended.
    private(set) var engineIdle: UInt64 = 0
    private(set) var idleSince: UInt64?
    private(set) var isUnavailable = false

    mutating func record(waited: UInt64, at time: UInt64) {
        self.waited = waited
        recordedAt = time
    }

    // With the count read as the wait begins, which stands still until it ends: the vCPU runs no guest meanwhile.
    mutating func beginIdle(waited: UInt64, at time: UInt64) {
        record(waited: waited, at: time)
        idleSince = time
    }

    mutating func endIdle(at time: UInt64) {
        guard let since = idleSince else { return }
        engineIdle += time &- since
        recordedAt = time
        idleSince = nil
    }

    mutating func markUnavailable() {
        isUnavailable = true
    }

    // During an engine wait, as of `now`; otherwise as of the last record. Nil before the first record. A wait that
    // began after `now`, while the meter read the other vCPUs, counts from its start.
    func sample(at now: UInt64) -> ActivityMeter.VCPUSample? {
        guard !isUnavailable, recordedAt != 0 else { return nil }
        guard let since = idleSince, now > since else {
            return ActivityMeter.VCPUSample(at: recordedAt, idle: waited + engineIdle)
        }
        return ActivityMeter.VCPUSample(at: now, idle: waited + engineIdle + (now - since))
    }
}

// Every 5 seconds, what a running machine's guest and its process did since the time before (ADR-0076). Its timer runs
// on the machine's queue, which alone touches `cpus`, `timer` and `previous`; `latest` is under its Mutex.
final class ActivityMeter: @unchecked Sendable {
    struct VCPUSample: Equatable, Sendable {
        var at: UInt64
        var idle: UInt64
    }

    // The worker's own: only this engine runs the guest in the worker's process, and the figures share the vCPUs'
    // moment.
    struct ProcessSample: Equatable, Sendable {
        var at: UInt64
        // User and system time, in nanoseconds.
        var cpuTime: UInt64
        // In nanojoules; nil when the Mac does not tell.
        var energy: UInt64?

        // getrusage's documented CPU time, and rusage_info_v6's energy, whose meaning only its name gives (ADR-0002's
        // grey area, with IntegrationTests.HypervisorEngine as its canary).
        static func current(at now: UInt64) -> ProcessSample {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            func nanoseconds(_ time: timeval) -> UInt64 {
                UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_usec) * 1000
            }
            var information = rusage_info_v6()
            let result = withUnsafeMutablePointer(to: &information) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
                }
            }
            return ProcessSample(
                at: now, cpuTime: nanoseconds(usage.ru_utime) + nanoseconds(usage.ru_stime),
                energy: result == 0 ? information.ri_energy_nj : nil)
        }
    }

    // A vCPU without one could not read its count, or has not yet.
    struct Sample: Equatable, Sendable {
        var cpus: [VCPUSample?]
        var process: ProcessSample
    }

    static let interval = DispatchTimeInterval.seconds(5)
    // How long the vCPUs get to leave the guest and read their counts once kicked.
    static let settling = DispatchTimeInterval.milliseconds(20)

    private let queue: DispatchQueue
    // False where the vCPUs cannot read their time at WFI: the meter gives the Mac's side alone (ADR-0221).
    private let readsGuestTime: Bool
    private var cpus: [VirtualCPU] = []
    private var timer: (any DispatchSourceTimer)?
    private var previous: Sample?
    private let latest = Mutex<MachineActivity?>(nil)
    private let timebase: mach_timebase_info_data_t = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return timebase
    }()

    init(queue: DispatchQueue, readsGuestTime: Bool = true) {
        self.queue = queue
        self.readsGuestTime = readsGuestTime
    }

    // Nil until the second sample.
    var activity: MachineActivity? {
        latest.withLock { $0 }
    }

    func start(_ cpus: [VirtualCPU]) {
        queue.async { [self] in
            self.cpus = cpus
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: Self.interval, leeway: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.requestSamples() }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            cpus = []
        }
    }

    // A vCPU in the guest reads its count when the kick takes it out; one waiting at WFI inside the framework is
    // kicked out of the wait too. Those waiting in the engine are left alone.
    private func requestSamples() {
        guard readsGuestTime else { return read() }
        for cpu in cpus {
            cpu.requestSample()
        }
        var handles = cpus.filter(\.isPoweredOn).map(\.handle)
        if !handles.isEmpty {
            hv_vcpus_exit(&handles, UInt32(handles.count))
        }
        queue.asyncAfter(deadline: .now() + Self.settling) { [weak self] in self?.read() }
    }

    private func read() {
        guard timer != nil else { return }
        let now = mach_absolute_time()
        let sample = Sample(
            cpus: cpus.map { readsGuestTime ? $0.sample(at: now) : nil }, process: .current(at: now))
        if let previous {
            let activity = Self.activity(
                from: previous, to: sample, timebase: timebase, readsGuestTime: readsGuestTime)
            latest.withLock { $0 = activity }
        }
        previous = sample
    }

    // Each vCPU's time between its two samples, less the part it was idle, over all of their time; nil when a vCPU
    // could not read its count. The process's CPU time and energy per second of the same moments; no watts when the
    // energy stood still while the CPU time grew, as a counter that does not count would. Without `readsGuestTime`,
    // the process's alone.
    static func activity(
        from start: Sample, to end: Sample, timebase: mach_timebase_info_data_t, readsGuestTime: Bool = true
    ) -> MachineActivity? {
        guard !start.cpus.isEmpty, start.cpus.count == end.cpus.count, end.process.at > start.process.at else {
            return nil
        }
        var guestBusy: Double?
        if readsGuestTime {
            var span: UInt64 = 0
            var busy: UInt64 = 0
            for (first, last) in zip(start.cpus, end.cpus) {
                guard let first, let last else { return nil }
                let cpuSpan = last.at > first.at ? last.at - first.at : 0
                let idle = min(cpuSpan, last.idle > first.idle ? last.idle - first.idle : 0)
                span += cpuSpan
                busy += cpuSpan - idle
            }
            guard span > 0 else { return nil }
            guestBusy = Double(busy) / Double(span)
        }
        let wall = Double(end.process.at - start.process.at) * Double(timebase.numer) / Double(timebase.denom)
        let cpuTime = end.process.cpuTime > start.process.cpuTime ? end.process.cpuTime - start.process.cpuTime : 0
        var watts: Double?
        if let first = start.process.energy, let last = end.process.energy, last > first || cpuTime == 0 {
            watts = Double(last >= first ? last - first : 0) / wall
        }
        return MachineActivity(
            elapsed: Milliseconds(.nanoseconds(Int64(wall))), guestCPUs: start.cpus.count,
            guestBusy: guestBusy, macCPU: Double(cpuTime) / wall, watts: watts)
    }
}
