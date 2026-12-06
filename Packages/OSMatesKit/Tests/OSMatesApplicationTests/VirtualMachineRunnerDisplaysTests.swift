import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A Windows machine on the engine with several displays: screenshots, states and waits name one, counted from 0, and
// one it lacks is refused before the machine is asked (ADR-0188).
extension VirtualMachineRunnerDisplayTests {
    @Test func readsEachDisplayByItsIndex() async throws {
        var spec = Self.spec()
        spec.displayCount = 2
        let (runner, _, run) = try await running(spec)

        let first = try await runner.screenshot(display: 0, maxPixelSize: nil)
        let second = try await runner.screenshot(display: 1, maxPixelSize: nil)
        _ = try await runner.displayState(display: 1)
        let wait = try await runner.waitForDisplay(.stable(quiet: .milliseconds(10)), timeout: .seconds(1), display: 1)

        #expect(first.display == nil && second.display == 1)
        #expect(wait.isSatisfied)
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    // An agent's point after display 0 waits for the agent's layout on a machine with ports, and a machine without
    // them says why it takes none there (ADR-0226).
    @Test func refusesAnAgentsPointAfterDisplay0BeforeTheLayout() async throws {
        let words: [GuestOperatingSystem: String] = [
            .linux: "Display 1 takes the pointer once the guest agent reports the desktop's layout.",
            .windows: "Only display 0 takes the pointer. Windows' display driver draws one display.",
        ]
        for (system, expected) in words {
            var spec = Self.spec(system: system)
            spec.displayCount = 2
            let (runner, _, run) = try await running(spec)
            let click = InputAction.click(
                at: DisplayPoint(x: 10, y: 10, display: 1), button: .left, count: 1, modifiers: [])
            do {
                try await runner.perform([click], by: .agent, origin: .agent, frame: nil)
                Issue.record("\(system): the point was not refused")
            } catch ServiceError.invalidInput(let reason) {
                #expect(reason == expected)
            }
            engine.machines.last?.finish(with: .stopped)
            await run.value
        }
    }

    @Test func refusesADisplayTheMachineLacks() async throws {
        let (runner, _, run) = try await running()

        for call in 0..<3 {
            do {
                switch call {
                case 0: _ = try await runner.screenshot(display: 1, maxPixelSize: nil)
                case 1: _ = try await runner.displayState(display: -1)
                default:
                    _ = try await runner.waitForDisplay(.stable(quiet: .milliseconds(10)), timeout: .zero, display: 4)
                }
                Issue.record("call \(call) was not refused")
            } catch let error as ServiceError {
                guard case .invalidInput(let reason) = error else {
                    Issue.record("call \(call) failed otherwise: \(error)")
                    continue
                }
                #expect(reason.hasPrefix("The machine has one display, display 0"))
            }
        }
        #expect(try await runner.displayState(display: 0).width == 1920)
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }
}

// Each display of a Linux machine with ports takes its own size, through the agent on that display's output, and only
// display 0's is the machine's (ADR-0226).
extension VirtualMachineRunnerDisplayTests {
    @Test func aDisplayAfterTheFirstTakesItsOwnSize() async throws {
        var spec = Self.spec(system: .linux)
        spec.displayCount = 2
        let (runner, coordinator, run) = try await running(spec)
        try await settled(coordinator)
        let machine = try self.machine

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 900), on: 1)

        #expect(result.outcome == .shown)
        #expect(machine.resizedDisplays.last == 1 && machine.guest.displayIndices.last == 1)
        #expect(try await runner.displayState(display: 1).width == 1600)
        #expect(try await runner.displayState(display: 0).width == 1920, "display 0 keeps the machine's size")
        let asked = await runner.windowAsksForDisplay(DisplaySpec(width: 1280, height: 800), display: 1)
        #expect(asked?.outcome == .shown && machine.resizedDisplays.last == 1)
        await #expect(throws: ServiceError.self) {
            _ = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 900), on: 2)
        }
        try await stop(run)
    }

    // A display plugged in while the machine runs takes its window's size, and one unplugged takes none, also after it
    // had one.
    @Test func aDisplayPluggedInWhileRunningTakesItsOwnSize() async throws {
        var spec = Self.spec(system: .linux)
        spec.displayCount = 2
        let (runner, coordinator, run) = try await running(spec)
        try await settled(coordinator)
        let machine = try self.machine

        try await runner.apply(.displayCount(3))
        let asked = await runner.windowAsksForDisplay(DisplaySpec(width: 1600, height: 900), display: 2)

        #expect(asked?.outcome == .shown)
        #expect(machine.resizedDisplays.last == 2 && machine.guest.displayIndices.last == 2)
        #expect(try await runner.displayState(display: 2).width == 1600)

        try await runner.apply(.displayCount(2))
        await #expect(throws: ServiceError.self) {
            _ = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800), on: 2)
        }
        #expect(machine.resizedDisplays.filter { $0 == 2 }.count == 1)
        try await stop(run)
    }

    // A display after the first waits for the agent, which comes once its desktop starts, and its window keeps its
    // size meanwhile.
    @Test func aDisplayAfterTheFirstWaitsForTheAgent() async throws {
        var spec = Self.spec(system: .linux)
        spec.displayCount = 2
        let (runner, _, run) = try await running(spec, prepare: { $0.isReachable = false })
        let asked = await runner.windowAsksForDisplay(DisplaySpec(width: 1600, height: 900), display: 1)
        #expect(asked?.outcome == .pending(reason: .noAgent))
        try await stop(run)
    }
}

// Full Screen on All Displays connects a port for each screen, keeps them while `vm set --displays` waits, and goes back
// to the machine's count at its end (ADR-0226).
extension VirtualMachineRunnerDisplayTests {
    @Test func fullScreenOnAllDisplaysKeepsItsPortsUntilItEnds() async throws {
        var spec = Self.spec(system: .linux)
        spec.displayCount = 2
        let (runner, coordinator, run) = try await running(spec)
        try await settled(coordinator)

        try await runner.connectFullScreenDisplays([1, 2, 3])
        #expect(try await runner.machineDisplays()?.connected == [0, 1, 2, 3])
        try await runner.apply(.displayCount(3))
        #expect(try await runner.machineDisplays()?.connected == [0, 1, 2, 3], "the count waits")
        try await runner.connectFullScreenDisplays([2])
        #expect(try await runner.machineDisplays()?.connected == [0, 2], "a screen unplugged in the middle")

        try await runner.connectFullScreenDisplays(nil)
        #expect(try await runner.machineDisplays()?.connected == [0, 1, 2], "the count it waited with")
        try await stop(run)
    }

    // A port without a monitor shows nothing: screenshots, states, waits and sizes of it are refused with the displays
    // the machine shows, as before full screen on all displays let the ports past the count be named.
    @Test func aPortWithoutAMonitorIsRefused() async throws {
        var spec = Self.spec(system: .linux)
        spec.displayCount = 2
        let (runner, coordinator, run) = try await running(spec)
        try await settled(coordinator)
        try await runner.connectFullScreenDisplays([2])
        let expected = "Display 1 isn't connected now; the machine shows displays 0 and 2."
        for call in 0..<4 {
            do {
                switch call {
                case 0: _ = try await runner.screenshot(display: 1, maxPixelSize: nil)
                case 1: _ = try await runner.displayState(display: 1)
                case 2:
                    _ = try await runner.waitForDisplay(
                        .stable(quiet: .milliseconds(10)), timeout: .zero, display: 1)
                default: _ = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800), on: 1)
                }
                Issue.record("call \(call) was not refused")
            } catch {
                #expect("\(error)".contains(expected), "call \(call): \(error)")
            }
        }
        #expect(try await runner.screenshot(display: 2, maxPixelSize: nil).display == 2)
        try await stop(run)
    }

    @Test func aMachineOfOneDisplayTakesNoFullScreenPorts() async throws {
        let (runner, _, run) = try await running(Self.spec(system: .windows))
        do {
            try await runner.connectFullScreenDisplays([1])
            Issue.record("the ports were taken")
        } catch ServiceError.invalidInput(let reason) {
            #expect(reason == "Windows' display driver draws one display.")
        }
        try await stop(run)
    }
}
