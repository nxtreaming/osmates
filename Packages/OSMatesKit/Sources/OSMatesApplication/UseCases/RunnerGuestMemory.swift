import Foundation
import OSMatesDomain

// A macOS guest that can use less than half of the machine's memory, as its agent's session/state says, and the
// connection whose event said so (ADR-0177).
struct RunnerGuestMemory {
    var shortfall: MacOSMemoryShortfall?
    var toldOn: Int?
}

extension VirtualMachineRunner {
    // An event once a connection, as each boot of a guest the update left so says it again, and the window while it
    // runs. The guest's number only names an amount; nothing else follows from it.
    func noteGuestMemory(_ session: GuestSessionState, connection: Int) async {
        guard let spec = assignment?.spec, spec.guestSystem == .macOS else { return }
        let shortfall = MacOSMemoryShortfall(usable: session.usableMemory, configured: spec.memorySize)
        if shortfall != guestMemory.shortfall {
            guestMemory.shortfall = shortfall
            publish { $0.memoryShortfall = shortfall }
        }
        guard let shortfall, guestMemory.toldOn != connection else { return }
        guestMemory.toldOn = connection
        log("The guest agent says macOS can use \(shortfall.usable) of the machine's \(shortfall.configured) bytes.")
        await record(.macOSMemoryShort(shortfall))
    }
}
