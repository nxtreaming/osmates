import Foundation

// A VM Generation ID: 128 random bits that change whenever the machine may run from a state it ran from before, and
// the volume they were given on (Microsoft's "Virtual Machine Generation ID", ADR-0064).
public struct MachineGeneration: Codable, Hashable, Sendable {
    public var value: UUID
    // The bundle's volume, by its persistent UUID; nil where the volume has none.
    public var volume: String?

    public init(value: UUID, volume: String?) {
        self.value = value
        self.volume = volume
    }

    public static func random(onVolume volume: String?) -> MachineGeneration {
        MachineGeneration(value: UUID(), volume: volume)
    }

    // Whether it still holds for a bundle on `volume`: a copy or a move to another volume may run again what ran here.
    // A volume without a persistent UUID cannot tell, and keeps it.
    public func holds(onVolume volume: String?) -> Bool {
        self.volume == volume
    }
}
