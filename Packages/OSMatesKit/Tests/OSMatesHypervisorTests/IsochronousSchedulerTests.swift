import Dispatch
import Foundation
import OSMatesExpectations
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The xHCI's isochronous thread with a scripted service and the host's uptime as the guest's counter, or a frozen one
// (ADR-0099 point 6, ADR-0070).
@Suite(.timeLimit(.minutes(1))) struct IsochronousSchedulerTests {
    // Each wake's thread name, QoS and host time, and what the next wake answers.
    final class Service: Sendable {
        struct Call {
            var name: String?
            var qos: DispatchQoS.QoSClass?
            var at: ContinuousClock.Instant
        }

        let calls = Mutex<[Call]>([])
        let answer: Mutex<@Sendable (Int) -> Duration?>
        let woken = DispatchSemaphore(value: 0)

        init(_ answer: @escaping @Sendable (Int) -> Duration?) {
            self.answer = Mutex(answer)
        }

        func call() -> Duration? {
            let call = Call(
                name: Thread.current.name, qos: DispatchQoS.QoSClass(rawValue: qos_class_self()), at: .now)
            let count = calls.withLock { calls in
                calls.append(call)
                return calls.count
            }
            let next = answer.withLock { $0 }(count)
            woken.signal()
            return next
        }

        var count: Int { calls.withLock { $0.count } }

        // Waits for the wake after `count` calls, up to `limit`.
        func waitFor(_ count: Int, within limit: Duration = .seconds(10)) -> Bool {
            let deadline = ContinuousClock.now + limit
            while self.count < count {
                let left = deadline - .now
                guard left > .zero else { return false }
                _ = woken.wait(timeout: .now() + .milliseconds(Int(left / .milliseconds(1)) + 1))
            }
            return true
        }
    }

    // The thread's waits: each one's limit, and whether a wake was there before it began. Each ends only at a wake,
    // so the count of waits says the thread waits, and a timed one ends when the test wakes it.
    final class Waits: Sendable {
        let all = Mutex<[(limit: Duration?, woken: Bool)]>([])

        func wait(on signal: DispatchSemaphore, upTo limit: Duration?) {
            let woken = signal.wait(timeout: .now()) == .success
            all.withLock { $0.append((limit, woken)) }
            if !woken {
                signal.wait()
            }
        }

        var count: Int { all.withLock { $0.count } }
    }

    static func uptime() -> Duration {
        .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)))
    }

    func scheduler(_ service: Service, guestClock: @escaping @Sendable () -> Duration = Self.uptime)
        -> IsochronousScheduler
    {
        IsochronousScheduler(guestClock: guestClock) { service.call() }
    }

    func scheduler(_ service: Service, waits: Waits) -> IsochronousScheduler {
        IsochronousScheduler(guestClock: Self.uptime, wait: waits.wait(on:upTo:)) { service.call() }
    }

    @Test func startsOnTheFirstWakeAtUserInitiatedQoS() {
        let service = Service { _ in nil }
        let scheduler = scheduler(service)
        defer { scheduler.stop() }
        Thread.sleep(forTimeInterval: 0.1)
        #expect(service.count == 0)
        scheduler.wake()
        #expect(service.waitFor(1))
        let call = service.calls.withLock { $0[0] }
        #expect(call.name == "xHCI isochronous")
        #expect(call.qos == .userInitiated)
    }

    // Parked after a wake that has nothing to wait for, until the next `wake`.
    @Test func parksOnNil() throws {
        let service = Service { _ in nil }
        let waits = Waits()
        let scheduler = scheduler(service, waits: waits)
        defer { scheduler.stop() }
        scheduler.wake()
        #expect(service.waitFor(1))
        try eventuallyOnThisThread(every: .milliseconds(1)) { waits.count == 1 }
        #expect(waits.all.withLock { $0[0].limit } == nil, "it parks")
        #expect(service.count == 1)
        scheduler.wake()
        #expect(service.waitFor(2))
    }

    // While it waits 10 s for its target, a wake for an earlier target comes at once and one for a later target does not.
    @Test func wakesEarlyOnlyForAnEarlierTarget() throws {
        let service = Service { _ in Self.uptime() + .seconds(10) }
        let waits = Waits()
        let scheduler = scheduler(service, waits: waits)
        defer { scheduler.stop() }
        scheduler.wake()
        #expect(service.waitFor(1))
        try eventuallyOnThisThread(every: .milliseconds(1)) { waits.count == 1 }
        #expect(waits.all.withLock { $0[0].limit }.map { $0 > .seconds(9) } == true)
        scheduler.wake(for: Self.uptime() + .seconds(20))
        let asked = ContinuousClock.now
        scheduler.wake(for: Self.uptime() + .milliseconds(1))
        #expect(service.waitFor(2))
        #expect(service.calls.withLock { $0[1].at } - asked < .seconds(5))
        try eventuallyOnThisThread(every: .milliseconds(1)) { waits.count == 2 }
        #expect(!waits.all.withLock { $0[1].woken }, "a later target waits")
        #expect(service.count == 2)
    }

    // A guest counter that stands still: the thread looks again every 50 ms instead of waiting for a target it would
    // never reach by that counter, and without spinning.
    @Test func rechecksWhileTheGuestsCounterStandsStill() {
        let frozen = Duration.seconds(500)
        let service = Service { count in count == 1 ? frozen : frozen + .seconds(10) }
        let scheduler = scheduler(service, guestClock: { frozen })
        defer { scheduler.stop() }
        scheduler.wake()
        #expect(service.waitFor(5, within: .seconds(5)))
        let times = service.calls.withLock { $0.map(\.at) }
        for (earlier, later) in zip(times.dropFirst(), times.dropFirst(2)) {
            #expect(later - earlier >= .milliseconds(40))
        }
    }

    // `stop` returns once the wake in progress ended, and nothing runs after.
    @Test func stopWaitsForTheThread() {
        let inWake = Mutex(false)
        let service = Service { _ in
            inWake.withLock { $0 = true }
            Thread.sleep(forTimeInterval: 0.2)
            inWake.withLock { $0 = false }
            return Self.uptime()
        }
        let scheduler = scheduler(service)
        scheduler.wake()
        let deadline = ContinuousClock.now + .seconds(10)
        while !inWake.withLock({ $0 }), ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        #expect(inWake.withLock { $0 })
        scheduler.stop()
        #expect(!inWake.withLock { $0 })
        let count = service.count
        Thread.sleep(forTimeInterval: 0.3)
        #expect(service.count == count)
        scheduler.wake()
        Thread.sleep(forTimeInterval: 0.1)
        #expect(service.count == count, "no wake after stop")
    }

    @Test func stopsBeforeItStarted() {
        let service = Service { _ in nil }
        let scheduler = scheduler(service)
        scheduler.stop()
        scheduler.wake()
        Thread.sleep(forTimeInterval: 0.1)
        #expect(service.count == 0)
    }
}
