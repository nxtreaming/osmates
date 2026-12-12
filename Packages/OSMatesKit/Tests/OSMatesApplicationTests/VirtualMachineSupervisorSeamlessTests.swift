import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// A Windows machine's apps alone through its worker, the launcher that starts it, and its launchers following its name,
// its deletion and its setting (ADR-0249 points 2, 12, 13 and 15).
extension VirtualMachineSupervisorTests {
    final class RecordedLaunchers: MachineLaunchers {
        let calls = Mutex<[String]>([])

        func machineRenamed(_ machine: VirtualMachineID, from old: String, to new: String) async {
            calls.withLock { $0.append("renamed \(old) \(new)") }
        }

        func machineDeleted(_ machine: VirtualMachineID, name: String) async {
            calls.withLock { $0.append("deleted \(name)") }
        }

        func launchersTurnedOff(_ machine: VirtualMachineID, name: String) async {
            calls.withLock { $0.append("off \(name)") }
        }
    }

    @Test func showsAWindowsMachinesAppsAloneThroughItsWorker() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.seamless.withLock { $0 = SeamlessState(machine: "win", on: false, windows: 2, apps: 1) }

        let state = try await supervisor.setSeamless(machine: "win", on: true)

        #expect(state.on && state.windows == 2)
        #expect(control.seamlessRequests.withLock { $0.map { "\($0.on) \($0.opening ?? "-")" } } == ["true -"])
        #expect(try await supervisor.info(of: "win").seamless?.on == true)
    }

    @Test func offIsAStoppedMachinesStateAndOnNeedsItRunning() async throws {
        let supervisor = makeSupervisor()
        _ = try await windowsMachine(supervisor)

        #expect(try await supervisor.setSeamless(machine: "win", on: false).on == false)
        await #expect(throws: ServiceError.machineNotRunning("win")) {
            try await supervisor.setSeamless(machine: "win", on: true)
        }
        #expect(control.seamlessRequests.withLock { $0 }.isEmpty)
    }

    @Test func onlyWindowsOnTheEngineShowsItsAppsAlone() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)

        await #expect(throws: ServiceError.self) { try await supervisor.setSeamless(machine: "dev", on: true) }
        await #expect(throws: ServiceError.self) { try await supervisor.change(.appLaunchers(true), of: "dev") }
        #expect(control.seamlessRequests.withLock { $0 }.isEmpty)
    }

    @Test func aLauncherStartsItsMachineAndGetsTheWorkersEndpoint() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        control.seamlessEndpointValue.withLock { $0 = SeamlessEndpoint("worker") }
        let started = launcher.launched.count
        let connect = Task {
            try await supervisor.seamlessEndpoint(
                forLauncherOf: machine.id, app: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", opened: true)
        }
        try await eventually(timeout: .seconds(30), every: .milliseconds(10)) { launcher.launched.count > started }
        _ = try await supervisor.checkIn(machine.id, worker: 12, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)

        let endpoint = try await connect.value

        #expect(endpoint.value as? String == "worker")
        #expect(
            control.seamlessRequests.withLock { $0.map { "\($0.on) \($0.opening ?? "-")" } } == [
                "true Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"
            ])
        #expect(
            control.seamlessEndpoints.withLock { $0.map { "\($0.app ?? "-") \($0.opened)" } } == [
                "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App true"
            ])
    }

    // A launcher opened while its machine stops is refused with the machine's name, as the person knows it.
    @Test func aLauncherWhileItsMachineStopsNamesIt() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        try await supervisor.stop(machine.id)

        await #expect {
            _ = try await supervisor.seamlessEndpoint(forLauncherOf: machine.id, app: "a", opened: true)
        } throws: { error in
            (error as? ServiceError)?.description == "win is stopping."
        }
        #expect(control.seamlessEndpoints.withLock { $0 }.isEmpty)
    }

    @Test func aRefusalOfTheWorkerReachesTheLauncher() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.seamlessRefusal.withLock { $0 = "Nobody is signed in." }

        await #expect(throws: ServiceError.guestFeatureUnavailable("Nobody is signed in.")) {
            _ = try await supervisor.seamlessEndpoint(forLauncherOf: machine.id, app: "a", opened: false)
        }
        #expect(control.seamlessEndpoints.withLock { $0 }.isEmpty)
    }

    @Test func launchersFollowTheMachinesNameItsSettingAndItsDeletion() async throws {
        let supervisor = makeSupervisor()
        let launchers = RecordedLaunchers()
        await supervisor.keepLaunchers(with: launchers)
        _ = try await windowsMachine(supervisor)

        _ = try await supervisor.change(.rename(name: "work", hostName: nil), of: "win")
        let info = try await supervisor.change(.appLaunchers(false), of: "work")
        #expect(info.configuration?.appLaunchers == false)
        _ = try await supervisor.change(.appLaunchers(true), of: "work")
        #expect(try await supervisor.info(of: "work").configuration?.appLaunchers == nil, "absent is on")
        try await supervisor.deleteMachine(named: "work")

        #expect(launchers.calls.withLock { $0 } == ["renamed win work", "off work", "deleted work"])
    }
}
