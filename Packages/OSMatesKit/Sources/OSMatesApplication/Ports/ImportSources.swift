import Foundation
import OSMatesDomain

// Where the person chose an import's source, kept by its creation in the app: Resume hands it again without a panel
// while it still opens, and a creation that is gone forgets it. osmatesd never sees it (ADR-0117).
@MainActor
public protocol ImportSources: AnyObject {
    func keep(_ location: URL, for creation: VirtualMachineID)
    // The source opened again as the person's choice was, nil when none is kept or it no longer opens.
    func reopen(_ creation: VirtualMachineID) -> HandedSource?
    func forget(besides creations: Set<VirtualMachineID>)
}
