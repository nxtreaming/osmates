import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesPlatform

// The Mac's internal battery from IOKit's power sources, as `pmset` sees it too (ADR-0050).
@Suite(.timeLimit(.minutes(1))) struct HostPowerSourceTests {
    static func internalBattery(_ values: [String: Any]) -> [String: Any] {
        ["Type": "InternalBattery", "Current Capacity": 57, "Max Capacity": 100].merging(values) { _, new in new }
    }

    @Test func readsTheInternalBattery() {
        #expect(
            HostPowerSource.battery(in: [
                Self.internalBattery([
                    "Power Source State": "Battery Power", "Is Charging": false, "Time to Empty": 312,
                    "Time to Full Charge": 0, "Is Present": true,
                ])
            ])
                == HostBattery(
                    isPresent: true, isOnExternalPower: false, isCharging: false, charge: 57,
                    timeToEmpty: .seconds(312 * 60)))
        #expect(
            HostPowerSource.battery(in: [
                Self.internalBattery([
                    "Power Source State": "AC Power", "Is Charging": true, "Time to Empty": 0,
                    "Time to Full Charge": 45,
                ])
            ])
                == HostBattery(
                    isPresent: true, isOnExternalPower: true, isCharging: true, charge: 57,
                    timeToFull: .seconds(45 * 60)))
    }

    // -1 while macOS calculates.
    @Test func hasNoEstimateWhileMacOSCalculates() {
        let battery = HostPowerSource.battery(in: [
            Self.internalBattery(["Power Source State": "Battery Power", "Time to Empty": -1])
        ])
        #expect(battery?.timeToEmpty == nil && battery?.isOnExternalPower == false)
    }

    @Test func runsOnExternalPowerUnlessOnItsBattery() {
        #expect(
            HostPowerSource.battery(in: [Self.internalBattery(["Power Source State": "Off Line"])])?.isOnExternalPower
                == true)
        #expect(HostPowerSource.battery(in: [Self.internalBattery([:])])?.isOnExternalPower == true)
    }

    @Test func keepsEachEstimateInItsOwnDirection() {
        let discharging = HostPowerSource.battery(in: [
            Self.internalBattery(["Power Source State": "Battery Power", "Time to Full Charge": 30])
        ])
        #expect(discharging != nil && discharging?.timeToFull == nil)
        let held = HostPowerSource.battery(in: [
            Self.internalBattery(["Power Source State": "AC Power", "Is Charging": false, "Time to Empty": 200])
        ])
        #expect(held != nil && held?.timeToEmpty == nil)
    }

    @Test func keepsTheChargeAPercentage() {
        let full = HostPowerSource.battery(in: [Self.internalBattery(["Current Capacity": 120, "Max Capacity": 100])])
        #expect(full?.charge == 100)
        let unscaled = HostPowerSource.battery(in: [Self.internalBattery(["Current Capacity": 30, "Max Capacity": 0])])
        #expect(unscaled?.charge == 30)
    }

    @Test func aBatteryIsPresentUnlessMacOSSaysOtherwise() {
        #expect(HostPowerSource.battery(in: [Self.internalBattery([:])])?.isPresent == true)
        #expect(HostPowerSource.battery(in: [Self.internalBattery(["Is Present": false])])?.isPresent == false)
    }

    @Test func aUPSIsNotABattery() {
        let ups: [String: Any] = ["Type": "UPS", "Current Capacity": 90, "Max Capacity": 100]
        #expect(HostPowerSource.battery(in: [ups]) == nil)
        #expect(HostPowerSource.battery(in: []) == nil)
        #expect(HostPowerSource.battery(in: [ups, Self.internalBattery([:])])?.charge == 57)
    }

    final class Calls: Sendable {
        let count = Mutex(0)
        let ended = Mutex(false)
    }

    @Test func callsOnceAtOnceAndStopsAfterTheCallInProgress() async throws {
        let source = HostPowerSource()
        let calls = Calls()
        source.onChange { calls.count.withLock { $0 += 1 } }
        let deadline = ContinuousClock.now + .seconds(2)
        while calls.count.withLock({ $0 }) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(calls.count.withLock { $0 } >= 1)

        source.onChange {
            Thread.sleep(forTimeInterval: 0.3)
            calls.ended.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(50))
        source.onChange(nil)

        #expect(calls.ended.withLock { $0 })
    }

    // CI's runners and a Mac mini have no internal battery.
    @Test func agreesWithPmset() throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/pmset")
        process.arguments = ["-g", "batt"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()

        let battery = HostPowerSource().battery()
        guard let line = text.split(separator: "\n").first(where: { $0.contains("InternalBattery") }) else {
            #expect(battery == nil, "\(text)")
            return
        }
        let percent = try #require(line.firstMatch(of: /(\d+)%/).flatMap { Int($0.1) }, "\(text)")
        #expect(abs((battery?.charge ?? -10) - percent) <= 1, "\(text)")
        #expect(battery?.isOnExternalPower == text.contains("'AC Power'"), "\(text)")
    }
}
