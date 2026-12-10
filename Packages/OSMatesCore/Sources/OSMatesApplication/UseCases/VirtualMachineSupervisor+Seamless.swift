import Foundation
import OSMatesDomain

// A Windows machine's apps in Mac windows of their own, and the launchers that start them (ADR-0249).
extension VirtualMachineSupervisor {
    static let launcherAgentWait = Duration.seconds(180)

    public func keepLaunchers(with launchers: any MachineLaunchers) {
        self.launchers = launchers
    }

    // Off for a machine that does not run is its state already; on needs it running (ADR-0249 point 2).
    public func setSeamless(machine name: String, on: Bool) async throws -> SeamlessState {
        reapExitedWorkers()
        let (configuration, record) = try await lookUp(name)
        let active = record.flatMap { $0.status.state.isFinal ? nil : $0 }
        guard let spec = active?.spec ?? configuration.map(library.spec(for:)) else {
            throw ServiceError.noSuchMachine(name)
        }
        guard AppLaunchers.takes(spec) else {
            throw ServiceError.guestFeatureUnavailable(AppLaunchersError.notOnThisMachine.description)
        }
        guard let active else {
            guard !on else { throw ServiceError.machineNotRunning(spec.name) }
            return SeamlessState(machine: spec.name, on: false, windows: 0, apps: 0)
        }
        let control = try await startedMachine(active.status.id)
        return try await control.setSeamless(on, opening: nil)
    }

    // A launcher's session: the machine starts without its window when it is off, its agent answers, the worker shows
    // its apps alone, and the launcher gets the worker's endpoint for its app (ADR-0249 point 13).
    public func seamlessEndpoint(forLauncherOf id: VirtualMachineID, app: String, opened: Bool) async throws
        -> SeamlessEndpoint
    {
        guard let machine = await library.machine(id: id) else { throw ServiceError.unknownMachine(id) }
        guard machine.hasAppLaunchers else {
            throw ServiceError.guestFeatureUnavailable(AppLaunchersError.notOnThisMachine.description)
        }
        if !isActive(id) {
            do {
                _ = try await startMachine(named: id.description, options: StartOptions(opensWindow: false))
            } catch ServiceError.alreadyRunning {
                // Another launcher of the machine started it meanwhile.
            }
        }
        let control = try await startedMachine(id)
        let deadline = now + Self.launcherAgentWait
        while try await waitForGuestAgent(of: id, upTo: VirtualMachineRunner.longestAgentWait).agent == nil {
            guard now < deadline else {
                throw ServiceError.guestAgentUnavailable(
                    "\(machine.name)'s agent did not answer within \(Self.launcherAgentWait.spoken).")
            }
        }
        let state = try await control.setSeamless(true, opening: opened ? app : nil)
        guard state.on else {
            throw ServiceError.guestFeatureUnavailable(
                state.reason ?? "\(machine.name) kept its desktop in its window.")
        }
        return try await control.seamlessEndpoint(app: app, opened: opened)
    }
}
