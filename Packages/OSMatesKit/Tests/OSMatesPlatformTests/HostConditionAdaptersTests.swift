import AppKit
import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesPlatform

// The Mac's memory pressure, thermal state and displays as macOS tells them, without loading or heating the Mac: a
// notification center of the test's own stands in for the system's posts (ADR-0170).
@Suite(.timeLimit(.minutes(1))) struct HostConditionAdaptersTests {
    @Test func readsMemoryPressureEvents() {
        #expect(DispatchMemoryPressure.level(of: .normal) == .normal)
        #expect(DispatchMemoryPressure.level(of: .warning) == .warning)
        #expect(DispatchMemoryPressure.level(of: .critical) == .critical)
        #expect(DispatchMemoryPressure.level(of: [.warning, .critical]) == .critical)
    }

    @Test func registersForMemoryPressureAndLetsGo() {
        var pressure: DispatchMemoryPressure? = DispatchMemoryPressure()
        #expect(pressure != nil)
        pressure = nil
    }

    @Test func readsEveryThermalState() {
        let states: [ProcessInfo.ThermalState] = [.nominal, .fair, .serious, .critical]
        #expect(states.map(ProcessInfoThermalState.level(of:)) == ThermalLevel.allCases)
    }

    @Test func givesTheThermalStateThenEachChange() async {
        let center = NotificationCenter()
        let state = Locked(ProcessInfo.ThermalState.fair)
        let thermal = ProcessInfoThermalState(center: center, read: { state.value })
        var levels = thermal.levels.makeAsyncIterator()
        #expect(await levels.next() == .fair)

        state.withLock { $0 = .serious }
        center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: ProcessInfo.processInfo)
        #expect(await levels.next() == .serious)
        state.withLock { $0 = .nominal }
        center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: ProcessInfo.processInfo)
        #expect(await levels.next() == .nominal)
    }

    @Test func readsTheMacsOwnThermalState() async {
        let thermal = ProcessInfoThermalState()
        var levels = thermal.levels.makeAsyncIterator()
        #expect(await levels.next() == ProcessInfoThermalState.level(of: ProcessInfo.processInfo.thermalState))
    }

    @Test func tellsEachChangeOfTheDisplays() async {
        let center = NotificationCenter()
        let screens = ScreenParameterChanges(center: center)
        var changes = screens.changes.makeAsyncIterator()
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(await changes.next() != nil)
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(await changes.next() != nil)
    }
}
