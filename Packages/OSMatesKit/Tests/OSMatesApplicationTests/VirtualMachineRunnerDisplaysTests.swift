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
