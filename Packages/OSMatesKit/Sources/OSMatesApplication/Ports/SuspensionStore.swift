import Foundation
import OSMatesDomain

// A machine's suspension folder in its bundle, which its worker writes and deletes and osmatesd reads (ADR-0014,
// ADR-0064).
public protocol SuspensionStore: Sendable {
    // Nil when the place holds no suspension.
    func suspension(at place: SuspensionFiles) throws -> Suspension?
    // An empty staged folder that only the user reads, for a save.
    func stage(_ place: SuspensionFiles) throws
    // The record goes into the staged folder, which then takes the place, each on permanent storage.
    func commit(_ suspension: Suspension, to place: SuspensionFiles) throws
    func discardStaged(_ place: SuspensionFiles)
    // The suspension is gone, on permanent storage, once this returns; its files may take longer.
    func discard(_ place: SuspensionFiles) throws
}

extension SuspensionStore {
    public func held(at place: SuspensionFiles) -> HeldSuspension? {
        do {
            return try suspension(at: place).map(HeldSuspension.saved)
        } catch {
            return .unreadable(String(describing: error))
        }
    }
}
