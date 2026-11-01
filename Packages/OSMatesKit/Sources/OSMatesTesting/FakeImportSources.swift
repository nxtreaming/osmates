import Foundation
import OSMatesApplication
import OSMatesDomain

// The app's kept import sources: what was kept for which creation, and the sources a test lets open again.
@MainActor
public final class FakeImportSources: ImportSources {
    public private(set) var kept: [VirtualMachineID: URL] = [:]
    // Every location kept, in order, including those a gone creation forgot since.
    public private(set) var keeps: [URL] = []
    public private(set) var reopened: [VirtualMachineID] = []
    private var opening: [URL: HandedSource] = [:]

    public init() {}

    // The source a kept location opens as, while it still does.
    public func opens(_ location: URL, as source: HandedSource?) {
        opening[location] = source
    }

    public func keep(_ location: URL, for creation: VirtualMachineID) {
        kept[creation] = location
        keeps.append(location)
    }

    public func reopen(_ creation: VirtualMachineID) -> HandedSource? {
        reopened.append(creation)
        return kept[creation].flatMap { opening[$0] }
    }

    public func forget(besides creations: Set<VirtualMachineID>) {
        kept = kept.filter { creations.contains($0.key) }
    }
}
