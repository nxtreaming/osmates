import Foundation
import OSMatesDomain

// The Mac for versions.json, and the names hiding personal details takes out.
public protocol HostFacts: Sendable {
    func facts() -> HostDescription
    func personalTerms() -> HostTerms
}
