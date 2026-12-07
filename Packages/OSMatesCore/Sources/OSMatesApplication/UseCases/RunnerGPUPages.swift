import Foundation
import OSMatesDomain

// A Linux guest's pages follow its 3D driver: one that took no BLOB_ALIGNMENT places the GPU's memory on its own 4 KiB
// pages, which its machine takes from its next start, and one that took it gives the Mac's 16 KiB back. osmatesd
// records each change for a library machine or a creation's; a Windows guest's always has 4 KiB pages (ADR-0193 point
// 7).
extension VirtualMachineRunner {
    func noteGPUDriver(blobAlignment: Bool) async {
        guard let spec = assignment?.spec, spec.guestSystem != .windows else { return }
        let needed = !blobAlignment
        let thisRun = spec.fourKiBPages == true
        guard needed != (neededFourKiBPages ?? thisRun) else { return }
        neededFourKiBPages = needed
        log(
            needed
                ? "The guest's 3D driver took no blob alignment: the machine maps its addresses in 4 KiB pages from its "
                    + "next start, and Venus has them."
                : "The guest's 3D driver took blob alignment: the machine maps its addresses in the Mac's 16 KiB pages "
                    + "from its next start.")
        // Only a library machine starts again with what osmatesd records; a creation's next start is the person's.
        if installation == nil, assignment?.lock != nil {
            publish { $0.vulkanOffUntilRestart = needed && !thisRun }
        }
        await record(.gpuPages(fourKiB: needed))
    }
}
