import Foundation

// The library's settings that osmatesd keeps (ADR-0124).
public protocol LibrarySettings: Sendable {
    // Off until the person turns it on: machine bundles stay out of Time Machine.
    var backsUpMachines: Bool { get }
    func setBacksUpMachines(_ on: Bool)
}
