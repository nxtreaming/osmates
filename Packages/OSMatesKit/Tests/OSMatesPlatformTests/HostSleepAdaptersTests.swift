import Foundation
import OSMatesApplication
import OSMatesTesting
import Testing

@testable import OSMatesPlatform

private func assertions() throws -> String {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/pmset")
    process.arguments = ["-g", "assertions"]
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return text
}

// The keep-awake assertion as pmset lists it, without root or a machine (ADR-0109).
@Suite(.timeLimit(.minutes(1))) struct ActivityIdleSleepPreventionTests {
    @Test func appearsInPmsetUnderItsName() throws {
        let prevention = ActivityIdleSleepPrevention()
        let pid = ProcessInfo.processInfo.processIdentifier
        let reason = "OSMates keeps the Mac awake while test-\(UUID().uuidString.prefix(8)) runs"

        prevention.prevent(true, reason: reason)
        prevention.prevent(true, reason: reason)
        let held = PowerAssertions.workerKeepsAwake(in: try assertions(), for: pid)
        #expect(held.count == 1 && held.first?.contains(reason) == true, "\(held)")

        prevention.prevent(false, reason: reason)
        #expect(PowerAssertions.workerKeepsAwake(in: try assertions(), for: pid).isEmpty)
    }
}

// The registration with the root domain, and the answer to each notice, which need no sleep to be checked (ADR-0109).
@Suite(.timeLimit(.minutes(1))) struct SystemSleepNoticesTests {
    @Test func registersAndLetsGo() {
        var notices: SystemSleepNotices? = SystemSleepNotices()
        #expect(notices?.isRegistered == true)
        notices = nil
    }

    @Test func answersEachNoticeOnce() async {
        let (events, continuation) = AsyncStream.makeStream(of: HostSleepEvent.self)
        let receiver = SystemSleepNotices.Receiver(continuation)
        let allowed = Locked<[Int]>([])
        receiver.allow = { notification in allowed.withLock { $0.append(notification) } }
        func send(_ message: UInt32, _ notification: Int) {
            receiver.receive(message, UnsafeMutableRawPointer(bitPattern: notification))
        }

        send(SystemSleepNotices.canSystemSleep, 1)
        send(SystemSleepNotices.systemWillSleep, 2)
        send(SystemSleepNotices.systemHasPoweredOn, 3)
        // kIOMessageSystemWillNotSleep and kIOMessageSystemWillPowerOn.
        send(0xE000_0290, 4)
        send(0xE000_0320, 5)
        #expect(allowed.value == [1])
        continuation.finish()
        send(SystemSleepNotices.systemWillSleep, 6)
        #expect(allowed.value == [1, 6], "a sleep nobody follows any more is answered at once")

        var received: [HostSleepEvent] = []
        for await event in events {
            received.append(event)
        }
        #expect(received.count == 2)
        guard received.count == 2, case .willSleep(let ready) = received[0], case .awake = received[1] else {
            Issue.record("a sleep, then a full wake")
            return
        }
        ready()
        ready()
        #expect(allowed.value == [1, 6, 2])
    }
}

// This Mac's own path, which the readiness check after a wake waits for (ADR-0109).
@Suite(.timeLimit(.minutes(1))) struct PathMonitorInternetPathTests {
    @Test func readsThisMacsPath() async throws {
        let path = PathMonitorInternetPath()
        let deadline = ContinuousClock.now + .seconds(2)
        while path.steadiness() == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let steady = try #require(path.steadiness(), "a Mac with a network")
        try await Task.sleep(for: .milliseconds(100))
        #expect(try #require(path.steadiness()) > steady)
    }
}
