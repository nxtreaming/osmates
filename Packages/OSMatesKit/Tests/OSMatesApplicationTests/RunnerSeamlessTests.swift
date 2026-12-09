import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The runner's control of the apps-only view goes to the worker's window, and the view reaches the guest's desktop
// through the runner's agent (ADR-0249 points 2 and 5).
@Suite(.timeLimit(.minutes(1))) struct RunnerSeamlessTests {
    static func isUnavailable(_ error: any Error) -> Bool {
        if case .guestFeatureUnavailable = error as? ServiceError { true } else { false }
    }

    // A worker without windows, as osmatesd's tests run one, shows no app windows.
    @Test func aWorkerWithoutTheViewRefusesIt() async throws {
        let runner = RunnerWorld().runner
        await #expect { _ = try await runner.setSeamless(true, opening: nil) } throws: { Self.isUnavailable($0) }
        await #expect { _ = try await runner.seamlessState() } throws: { Self.isUnavailable($0) }
        await #expect { _ = try await runner.seamlessEndpoint(app: nil, opened: false) } throws: {
            Self.isUnavailable($0)
        }
    }

    @Test func requestsGoToTheWorkersView() async throws {
        let asked = Locked<[String]>([])
        let spec = Fixtures.spec()
        let windows = SeamlessWindows(
            set: { on, opening in
                asked.withLock { $0.append("\(on) \(opening ?? "")") }
                return SeamlessState(machine: "Windows", on: on, windows: 2, apps: 1)
            },
            state: {
                SeamlessState(machine: "Windows", on: false, windows: 0, apps: 0, reason: "Nobody is signed in.")
            },
            endpoint: { _, _ in throw ServiceError.guestFeatureUnavailable("no sessions") })
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: FakeEngine(), hostNetwork: FakeHostNetwork([]), guestAgents: .success(FakeGuestAgent.packages),
            seamless: windows)
        #expect(
            try await runner.setSeamless(true, opening: "Paint")
                == SeamlessState(machine: "Windows", on: true, windows: 2, apps: 1))
        #expect(asked.value == ["true Paint"])
        #expect(try await runner.seamlessState().reason == "Nobody is signed in.")
        await #expect { _ = try await runner.seamlessEndpoint(app: "Paint", opened: true) } throws: {
            Self.isUnavailable($0)
        }
    }

    @Test func theViewReachesTheGuestsDesktopThroughTheAgent() async throws {
        let world = RunnerWorld()
        let windows = FakeGuestDesktop.list([FakeGuestDesktop.window(1, z: 1), FakeGuestDesktop.window(2, z: 0)])
        let desktop = Locked<FakeGuestDesktop?>(nil)
        let (machine, run) = try await world.run { guest in
            guest.desktop.windows = windows
            desktop.withLock { $0 = guest.desktop }
        }
        _ = try await world.runner.waitForAgent(upTo: .seconds(10))
        #expect(await world.runner.desktopAgentAnswers)
        #expect(try await world.runner.watchDesktop(after: nil, waiting: .seconds(1)) == windows)
        let generation = try await world.runner.arrangeDesktop([1, 2])
        #expect(generation == windows.generation + 1)
        let focused = try await world.runner.act(onGuestWindow: 1, .focus)
        #expect(focused.done && focused.foreground == 1)
        let fake = try #require(desktop.value)
        #expect(fake.arrangements == [[1, 2]])
        #expect(fake.actions.map(\.window) == [1])
        machine.finish(with: .stopped)
        await run.value
    }

    // osmatesd's launchers of the guest's apps: the icons it asks for go to it, then it says which apps have one.
    @Test func launchersFollowTheGuestsApps() async throws {
        let world = RunnerWorld()
        let paint = FakeGuestDesktop.icon(red: 0xF0)
        let notepad = FakeGuestDesktop.icon(blue: 0xF0)
        let list = FakeGuestDesktop.apps([
            GuestApp(id: "Paint", name: "Paint", icon: paint.hash),
            GuestApp(id: "Notepad", name: "Notepad", icon: notepad.hash),
        ])
        let (machine, run) = try await world.run { guest in
            guest.desktop.apps = list
            guest.desktop.icons = ["Paint": paint, "Notepad": notepad]
        }
        _ = try await world.runner.waitForAgent(upTo: .seconds(10))
        let catalog = FakeLauncherCatalog(answers: [
            LauncherIconsWanted(wanted: [paint.hash], launchers: ["Notepad"]),
            LauncherIconsWanted(wanted: [], launchers: ["Notepad", "Paint"]),
        ])
        #expect(try await world.runner.guestApps(after: nil, waiting: .seconds(1)) == list)
        #expect(try await world.runner.launchers(for: list, with: catalog) == ["Notepad", "Paint"])
        #expect(catalog.icons.value.map(\.hash) == [paint.hash])
        #expect(catalog.icons.value.first?.pixels == paint.pixels)
        #expect(catalog.lists.value == [list.digest, list.digest])
        machine.finish(with: .stopped)
        await run.value
    }

    // The setting off: no launcher, and osmatesd is not asked.
    @Test func noLaunchersWithTheSettingOff() async throws {
        var spec = Fixtures.spec()
        spec.appLaunchers = false
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: FakeEngine(), hostNetwork: FakeHostNetwork([]), guestAgents: .success(FakeGuestAgent.packages))
        _ = try await runner.checkIn()
        #expect(!(await runner.launchersOn))
        let catalog = FakeLauncherCatalog(answers: [LauncherIconsWanted(wanted: [], launchers: ["Paint"])])
        #expect(try await runner.launchers(for: FakeGuestDesktop.apps([]), with: catalog).isEmpty)
        #expect(catalog.lists.value.isEmpty)
    }

    @Test func theEndpointComesFromTheWorkersView() async throws {
        let spec = Fixtures.spec()
        let asked = Locked<[String]>([])
        let windows = SeamlessWindows(
            set: { on, _ in SeamlessState(machine: "Windows", on: on, windows: 0, apps: 0) },
            state: { SeamlessState(machine: "Windows", on: true, windows: 0, apps: 0) },
            endpoint: { app, opened in
                asked.withLock { $0.append("\(app ?? "-") \(opened)") }
                return SeamlessEndpoint("endpoint of \(app ?? "-")")
            })
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: FakeEngine(), hostNetwork: FakeHostNetwork([]), guestAgents: .success(FakeGuestAgent.packages),
            seamless: windows)
        let endpoint = try await runner.seamlessEndpoint(app: "Paint", opened: true)
        #expect(endpoint.value as? String == "endpoint of Paint")
        #expect(asked.value == ["Paint true"])
    }
}

// osmatesd's launchers as a worker reaches them, answering each list in turn.
final class FakeLauncherCatalog: LauncherCatalog {
    let answers: Locked<[LauncherIconsWanted]>
    let lists = Locked<[String]>([])
    let icons = Locked<[(hash: String, pixels: Data)]>([])
    let opened = Locked<[String]>([])

    init(answers: [LauncherIconsWanted]) {
        self.answers = Locked(answers)
    }

    func launcherApps(_ apps: [GuestApp], digest: String, of machine: VirtualMachineID) async throws
        -> LauncherIconsWanted
    {
        lists.withLock { $0.append(digest) }
        return answers.withLock { $0.isEmpty ? LauncherIconsWanted(wanted: [], launchers: []) : $0.removeFirst() }
    }

    func launcherIcon(_ icon: String, pixels: Data, of machine: VirtualMachineID) async throws {
        icons.withLock { $0.append((icon, pixels)) }
    }

    func openLauncher(of app: String, on machine: VirtualMachineID) async throws {
        opened.withLock { $0.append(app) }
    }
}
