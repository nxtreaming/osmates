import Foundation
import OSMatesDomain

// osmatesd's record of the macOS on which a machine's guest network last connected (ADR-0104).
public protocol HostSystemHistory: Sendable {
    func current() -> HostSystem
    func lastNetworked() -> HostSystem?
    func recordNetworked(_ system: HostSystem)
}
