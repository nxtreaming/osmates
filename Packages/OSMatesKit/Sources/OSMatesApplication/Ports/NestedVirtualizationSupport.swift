import Foundation

// Whether a machine on this Mac may run its own hypervisor: Apple allows it from the M3 chip on, and a policy can turn
// it off, so each engine's adapter asks its framework at every start.
public protocol NestedVirtualizationSupport: Sendable {
    var isSupported: Bool { get }
}
