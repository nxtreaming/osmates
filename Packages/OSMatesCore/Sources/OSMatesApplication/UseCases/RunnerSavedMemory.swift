import Foundation
import OSMatesDomain

// Virtualization.framework does not load the saved memory of a Linux guest that left its USB controller without a
// driver, so such memory is never saved: every save of memory, a snapshot's or a suspend's, asks first (ADR-0079).
extension VirtualMachineRunner {
    // Nil when the memory can be saved. A guest whose agent can answer is asked now; one the person holds paused, or
    // whose agent does not answer, stands on what its agent last named in this run.
    func savedMemoryRefusal() async -> SavedMemoryRefusal? {
        let attached = attachedUSBNames
        if !attached.isEmpty { return .usbDevicesAttached(attached) }
        // The save itself asks the agent to stop the GPU (ADR-0248).
        if memorySaving == .whileGuestStopsGPU {
            if pauseReason != nil { return .gpuWhilePaused }
            return readyAgent() == nil ? .gpuWithoutAgent : nil
        }
        guard memorySaving == .whileGuestDrivesUSB else { return nil }
        if pauseReason == nil, let agent = readyAgent() {
            await askUSBControllers(agent)
        }
        guard let usbControllers else { return .notToldByAgent }
        return SavedMemoryRefusal(controllers: usbControllers)
    }

    // At each connection of the agent, so that a machine the person pauses later has an answer, and the window offers
    // Suspend once the guest drives its controller.
    func startUSBControllersCheck() {
        guard memorySaving == .whileGuestDrivesUSB, let agent = readyAgent() else { return }
        Task { [weak self] in await self?.askUSBControllers(agent) }
    }

    private func askUSBControllers(_ agent: any GuestAgent) async {
        do {
            usbControllers = try await withTimeout(timing.heartbeatTimeout) { try await agent.usbControllers() }
        } catch {
            log("The guest agent did not name its USB controllers: \(error)")
        }
        await publishCanSuspend()
    }
}
