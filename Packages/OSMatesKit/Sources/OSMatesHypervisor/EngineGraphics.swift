import Foundation
import OSMatesDomain
import OSMatesGPU
import os

// What a run with the accelerated GPU starts with: its renderer, and the high PCI window for the host-visible region
// when this Mac's guest addresses reach it (ADR-0193).
struct EngineGraphics {
    let gpu: VirglGPU
    let highWindow: Range<UInt64>?
}

extension HypervisorMachine {
    private static let graphicsLogger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    // `accelerated` is the run's 3D setting. The 2D GPU stays without it, on the basic display, without a renderer
    // that starts, and for a restore: no run with the accelerated GPU saves its memory, so saved memory is a 2D run's.
    static func acceleratedGraphics(
        for spec: VirtualMachineSpec, accelerated: Bool, displays: Int, restoring: Bool, limits: HypervisorLimits,
        makeRenderer: HypervisorEngine.GPURendererMaker?
    ) -> EngineGraphics? {
        guard accelerated, spec.hasVirtioGPU, let display = spec.display, displays > 0 else { return nil }
        let name = spec.name
        guard !restoring else {
            graphicsLogger.notice("\(name, privacy: .public) restores on the 2D GPU, which its saved memory has")
            return nil
        }
        guard let makeRenderer else {
            graphicsLogger.error("\(name, privacy: .public) runs on the 2D GPU: this process has no GPU renderer")
            return nil
        }
        guard
            let initial = AcceleratedVirtioGPU.displays(
                display, count: displays, system: spec.guestSystem, highDynamicRange: spec.highDynamicRange == true)
        else {
            graphicsLogger.error(
                "\(name, privacy: .public) runs on the 2D GPU: no EDID describes \(display.width) x \(display.height)")
            return nil
        }
        let window = MemoryMap.highPCIMemory(memorySize: spec.memorySize)
        let highWindow = limits.holds(window) ? window : nil
        if highWindow == nil {
            graphicsLogger.notice(
                "The GPU has no host-visible region: its window ends at \(window.upperBound >> 30) GiB, past this Mac's \(limits.maximumAddressBits)-bit guest addresses"
            )
        }
        let gpu = VirglGPU(
            displays: initial, hostVisible: highWindow != nil, highDynamicRange: spec.highDynamicRange == true)
        do {
            try gpu.start(renderer: makeRenderer)
        } catch {
            graphicsLogger.error(
                "\(name, privacy: .public) runs on the 2D GPU: \(String(describing: error), privacy: .public)")
            return nil
        }
        let capsets = gpu.capsets.map { GPUProtocol.Capset.name(of: $0) }.joined(separator: ", ")
        graphicsLogger.notice("The GPU offers the capability sets \(capsets, privacy: .public)")
        return EngineGraphics(gpu: gpu, highWindow: highWindow)
    }
}
