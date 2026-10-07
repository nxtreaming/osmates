import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import Observation

/// What the window shows: whether the LaunchAgent is registered, whether the service answers, and its
/// virtual machines.
@Observable
final class ServiceModel {
    private(set) var registration: LaunchAgentRegistration.Status = .notRegistered
    private(set) var status: ServiceStatus?
    private(set) var virtualMachines: [VirtualMachineStatus] = []
    private(set) var lastError: String?

    private let launchAgent: LaunchAgentRegistration
    private let connect: () throws -> any VirtualMachineService

    init(launchAgent: LaunchAgentRegistration, connect: @escaping () throws -> any VirtualMachineService) {
        self.launchAgent = launchAgent
        self.connect = connect
    }

    func register() {
        perform { try launchAgent.register() }
    }

    func unregister() async {
        do {
            try await launchAgent.unregister()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        registration = launchAgent.status
        status = nil
        virtualMachines = []
    }

    func openLoginItemsSettings() {
        launchAgent.openLoginItemsSettings()
    }

    /// Refreshes every two seconds while the calling view is visible.
    func monitor() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func refresh() async {
        registration = launchAgent.status
        guard registration == .enabled else { return }
        do {
            let service = try connect()
            status = try await service.status()
            virtualMachines = try await service.virtualMachines()
            lastError = nil
        } catch {
            status = nil
            lastError = String(describing: error)
        }
    }

    private func perform(_ operation: () throws -> Void) {
        do {
            try operation()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        registration = launchAgent.status
    }
}
