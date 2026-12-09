import Foundation
import OSMatesDomain

// A Windows guest's GPU with 3D acceleration keeps state in the Mac's renderer that nothing saves, so its agent stops
// the GPU in Windows before a save of memory, as a driver update does: Direct3D and Vulkan programs lose their device
// and the desktop draws on the basic display. A snapshot starts it again after its save; a restored machine at its
// agent's first hand-out (ADR-0248).
extension VirtualMachineRunner {
    // Nil once the GPU stopped, or when this run's memory needs no stop.
    func stopGPUForSave() async -> SavedMemoryRefusal? {
        guard memorySaving == .whileGuestStopsGPU else { return nil }
        guard let agent = readyAgent() else { return .gpuWithoutAgent }
        let started = ContinuousClock.now
        do {
            let stopped = try await agent.stopDevices(matching: WindowsGraphicsDriver.acceleratedGPUID)
            gpuStoppedForSave = !stopped.isEmpty
            log(
                "The guest agent stopped the GPU for the save in \(ContinuousClock.now - started): "
                    + "\(stopped.isEmpty ? "it was not running" : stopped.joined(separator: ", "))."
            )
            return nil
        } catch {
            log("The guest agent did not stop the GPU for the save: \(Self.guestWords(error))")
            return .gpuNotStopped(Self.stopFailure(error))
        }
    }

    // After a snapshot's save, whether it saved or not, and after a suspend that failed.
    func startGPUAfterSave() async {
        guard gpuStoppedForSave else { return }
        gpuStoppedForSave = false
        guard let agent = readyAgent() else {
            gpuStartIsDue = true
            return
        }
        await startStoppedGPU(with: agent)
    }

    // The memory a restore read holds the GPU stopped; Windows starts it at its next restart anyway.
    func startStoppedGPU(with agent: any GuestAgent) async {
        gpuStartIsDue = false
        do {
            let started = try await agent.startDevices(matching: WindowsGraphicsDriver.acceleratedGPUID)
            log("The guest agent started the GPU again: \(started.joined(separator: ", ")).")
        } catch {
            log(
                "The guest agent did not start the GPU again; Windows does at its next restart: \(Self.guestWords(error))"
            )
        }
        await judgeHeldDisplaySource()
    }

    private static func guestWords(_ error: any Error) -> String {
        GuestText.capped(GuestText.printable(String(describing: error)))
    }

    // The host's words: the guest's own stay in the log.
    private static func stopFailure(_ error: any Error) -> String {
        if case .guestAgentUnavailable? = error as? ServiceError { return "the agent did not answer" }
        return "Windows did not stop it"
    }
}
