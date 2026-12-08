import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesGPU
import os

// What a run with the accelerated GPU starts with: its renderer, the high PCI window for the host-visible region when
// this Mac's guest addresses reach it, and the stage 2 page the VM and the region keep to (ADR-0193).
struct EngineGraphics {
    let gpu: VirglGPU
    let highWindow: Range<UInt64>?
    let granule: IPAGranule
}

extension HypervisorMachine {
    private static let graphicsLogger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    // `accelerated` is the run's 3D setting. The 2D GPU stays without it, on the basic display, without a renderer
    // that starts, and for a restore: no run with the accelerated GPU saves its memory, so saved memory is a 2D run's.
    // `linearTextures` is asked for a Windows guest alone: its driver lays out surfaces in rows of 16 bytes, which any
    // other alignment skews. A Windows guest gets the accelerated GPU only with the Direct3D capability set, which
    // needs the host-visible region: without it the 3D driver's desktop has no Direct3D device and Windows stops the
    // GPU, so such a run keeps the 2D GPU and its display driver.
    static func acceleratedGraphics(
        for spec: VirtualMachineSpec, accelerated: Bool, displays: Int, connected: Int? = nil, restoring: Bool,
        limits: HypervisorLimits, linearTextures: (any LinearTextureSupport)?,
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
        if spec.guestSystem == .windows {
            guard let linearTextures else {
                let reason = "this process can't ask how the GPU aligns its surfaces"
                graphicsLogger.error("\(name, privacy: .public) runs on the 2D GPU: \(reason, privacy: .public)")
                return nil
            }
            if let refusal = AcceleratedGraphicsError.windowsSurfaces(linearTextures.alignments) {
                let reason = refusal.description
                graphicsLogger.error("\(name, privacy: .public) runs on the 2D GPU. \(reason, privacy: .public)")
                return nil
            }
        }
        guard
            let initial = AcceleratedVirtioGPU.displays(
                display, count: displays, connected: connected, system: spec.guestSystem,
                highDynamicRange: spec.highDynamicRange == true)
        else {
            graphicsLogger.error(
                "\(name, privacy: .public) runs on the 2D GPU: no EDID describes \(display.width) x \(display.height)")
            return nil
        }
        let window = MemoryMap.highPCIMemory(memorySize: spec.memorySize)
        let highWindow = limits.holds(window) ? window : nil
        let windows = spec.guestSystem == .windows
        if highWindow == nil {
            let reason =
                "its window ends at \(window.upperBound >> 30) GiB, past this Mac's \(limits.maximumAddressBits)-bit guest addresses"
            guard !windows else {
                graphicsLogger.error(
                    "\(name, privacy: .public) runs on the 2D GPU: the GPU would have no host-visible region, as \(reason, privacy: .public)"
                )
                return nil
            }
            graphicsLogger.notice("The GPU has no host-visible region: \(reason, privacy: .public)")
        }
        let gpu = VirglGPU(
            displays: initial, limits: windows ? .windows : .standard, hostVisible: highWindow != nil,
            direct3D: windows, highDynamicRange: spec.highDynamicRange == true)
        let sharesImages = sharesImages(spec)
        if sharesImages {
            graphicsLogger.notice("\(name, privacy: .public) keeps the images its 3D driver shares in shared memory")
        }
        do {
            try gpu.start { try makeRenderer(sharesImages) }
        } catch {
            graphicsLogger.error(
                "\(name, privacy: .public) runs on the 2D GPU: \(String(describing: error), privacy: .public)")
            return nil
        }
        let capsets = gpu.capsets.map { GPUProtocol.Capset.name(of: $0) }.joined(separator: ", ")
        if windows, !gpu.capsets.contains(GPUProtocol.Capset.direct3D) {
            gpu.stop()
            graphicsLogger.error(
                "\(name, privacy: .public) runs on the 2D GPU: the renderer offers no Direct3D, only \(capsets, privacy: .public)"
            )
            return nil
        }
        graphicsLogger.notice("The GPU offers the capability sets \(capsets, privacy: .public)")
        let graphics = EngineGraphics(
            gpu: gpu, highWindow: highWindow, granule: granule(for: spec, hostVisible: highWindow != nil))
        if graphics.granule == .sixteenKiB {
            graphicsLogger.notice("\(name, privacy: .public) maps the guest's addresses in the Mac's 16 KiB pages")
        } else {
            graphicsLogger.notice(
                "\(name, privacy: .public) maps the guest's addresses in \(graphics.granule.description, privacy: .public) pages, which its 3D driver places the GPU's memory on"
            )
        }
        return graphics
    }

    // A Debug build's Windows clone with its developer's own 3D driver, whose Direct3D driver imports the surfaces it
    // shares into Venus: they lie in shared memory, which the Mac's Vulkan driver takes as host memory, and its
    // Vulkan contexts learn of external memory and a linear layout for them. Any other run keeps the renderer as the
    // signed driver and Linux guests know it (ADR-0193 point 11).
    static func sharesImages(_ spec: VirtualMachineSpec) -> Bool {
        #if DEBUG
            spec.guestSystem == .windows && spec.ownGraphicsDriver == true
        #else
            false
        #endif
    }

    // A 3D driver without BLOB_ALIGNMENT places the GPU's memory on its own 4 KiB pages, which a stage 2 of the Mac's
    // pages cannot map: the Windows 3D driver always, and a Linux guest's before 7.2, which its machine records once
    // such a driver started (ADR-0193 point 7). Any other VM keeps the Mac's 16 KiB.
    static func granule(for spec: VirtualMachineSpec, hostVisible: Bool) -> IPAGranule {
        hostVisible && (spec.guestSystem == .windows || spec.fourKiBPages == true) ? .fourKiB : .sixteenKiB
    }
}
